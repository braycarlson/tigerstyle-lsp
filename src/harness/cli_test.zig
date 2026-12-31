const builtin = @import("builtin");
const std = @import("std");
const assert = std.debug.assert;
const cli = @import("cli.zig");
const Workspace = @import("workspace.zig");
const camel = "fn helper() {\n    let valueMax = 1;\n}\n";
const guard_tripped = "allocation guard tripped";
const huge_bytes_min = 1 << 20;
const huge_unit = "fn helper() {\n    let value = 1;\n}\n";
const listing_bytes_min = 1 << 18;
const listing_file_count = 1_400;
const listing_stem_bytes = 192;
const note = "// this is a note\nfn main() {\n}\n";
const note_fixed = "// This is a note.\nfn main() {\n}\n";
const parallel_file_count = 9;
const suite = "cli";

const nested = "fn helper(a: bool, b: bool, c: bool) {\n    if a {\n        if b {\n" ++
    "            if c {\n                let _ = 1;\n            }\n        }\n    }\n}\n";

fn binary(gpa: std.mem.Allocator, io: std.Io) !cli.Command {
    var command: cli.Command = try .init(gpa, io);
    errdefer command.deinit(gpa);

    try command.environment_set(&.{ .key = "TIGERSTYLE_NO_CACHE", .value = "1" });

    assert(command.arguments.items.len == 1);

    return command;
}

fn finished(gpa: std.mem.Allocator, output: cli.Output) !cli.Output {
    assert(output.stderr.len <= std.math.maxInt(u32));

    var held = output;

    if (contains(&.{ .part = guard_tripped, .text = held.stderr })) {
        std.debug.print("{s}\n", .{held.stderr});
        held.deinit(gpa);

        return error.TestUnexpectedResult;
    }

    return held;
}

fn tigerstyle_lsp(gpa: std.mem.Allocator, io: std.Io, arguments: []const []const u8) !cli.Output {
    assert(arguments.len > 0);

    var command = try binary(gpa, io);
    defer command.deinit(gpa);

    try command.arguments_add(gpa, arguments);

    return finished(gpa, try command.output(gpa, io));
}

fn check(gpa: std.mem.Allocator, io: std.Io, arguments: []const []const u8) !cli.Output {
    assert(arguments.len > 0);

    var command = try binary(gpa, io);
    defer command.deinit(gpa);

    try command.arguments_add(gpa, &.{ "check", "--isolated" });
    try command.arguments_add(gpa, arguments);

    return finished(gpa, try command.output(gpa, io));
}

fn piped(
    gpa: std.mem.Allocator,
    io: std.Io,
    arguments: []const []const u8,
    source: []const u8,
) !cli.Output {
    assert(arguments.len > 0);
    assert(source.len > 0);

    var command = try binary(gpa, io);
    defer command.deinit(gpa);

    try command.arguments_add(gpa, arguments);

    return finished(gpa, try command.output_piped(gpa, io, source));
}

fn contains(options: *const struct { part: []const u8, text: []const u8 }) bool {
    assert(options.part.len > 0);

    return std.mem.find(u8, options.text, options.part) != null;
}

fn line_count(text: []const u8) u32 {
    assert(text.len <= std.math.maxInt(u32));

    var lines: cli.Lines = .init(text);
    var count: u32 = 0;

    for (0..text.len + 1) |_| {
        _ = lines.next() orelse break;

        count += 1;
    }

    assert(count <= text.len);

    return count;
}

fn expect_code(output: *const cli.Output, code: u8) !void {
    if (output.code != code) std.debug.print("{s}\n", .{output.stderr});

    try std.testing.expectEqual(@as(?u8, code), output.code);
}

fn expect_contains(options: *const struct { part: []const u8, text: []const u8 }) !void {
    assert(options.part.len > 0);

    if (!contains(&.{
        .part = options.part,
        .text = options.text,
    })) std.debug.print("{s}\n", .{options.text});

    try std.testing.expect(contains(&.{ .part = options.part, .text = options.text }));
}

fn expect_lacks(options: *const struct { part: []const u8, text: []const u8 }) !void {
    assert(options.part.len > 0);

    if (contains(&.{
        .part = options.part,
        .text = options.text,
    })) std.debug.print("{s}\n", .{options.text});

    try std.testing.expect(!contains(&.{ .part = options.part, .text = options.text }));
}

fn expect_run_code(
    gpa: std.mem.Allocator,
    io: std.Io,
    arguments: []const []const u8,
    code: u8,
) !void {
    assert(arguments.len > 0);

    var output = try tigerstyle_lsp(gpa, io, arguments);
    defer output.deinit(gpa);

    try expect_code(&output, code);
}

test "the tokens mode demands one path of a known language" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace: Workspace = try .init(gpa, io, &.{ .name = "tokens", .suite = suite });
    defer workspace.deinit();

    const source = try workspace.write(&.{ .body = camel, .name = "sample.rs" });
    const other = try workspace.write(&.{ .body = camel, .name = "other.rs" });
    const text = try workspace.write(&.{ .body = "plain\n", .name = "notes.txt" });

    try expect_run_code(gpa, io, &.{"tokens"}, 2);
    try expect_run_code(gpa, io, &.{ "tokens", source, other }, 2);
    try expect_run_code(gpa, io, &.{ "tokens", text }, 2);
    try expect_run_code(gpa, io, &.{ "tokens", source }, 0);
}

test "the tokens mode refuses a file past the limit" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace: Workspace = try .init(gpa, io, &.{ .name = "tokens-oversized", .suite = suite });
    defer workspace.deinit();

    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(gpa);

    for (0..huge_bytes_min + 1) |_| {
        if (body.items.len > huge_bytes_min) break;

        try body.appendSlice(gpa, huge_unit);
    } else unreachable;

    const source = try workspace.write(&.{ .body = body.items, .name = "huge.rs" });
    var output = try tigerstyle_lsp(gpa, io, &.{ "tokens", source });
    defer output.deinit(gpa);

    try expect_code(&output, 1);
    try expect_contains(&.{ .part = "rejected", .text = output.stderr });
}

test "check and lint name the same mode" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace: Workspace = try .init(gpa, io, &.{ .name = "names", .suite = suite });
    defer workspace.deinit();

    const path = try workspace.write(&.{ .body = camel, .name = "a.rs" });
    var checked = try tigerstyle_lsp(gpa, io, &.{ "check", "--isolated", path });
    defer checked.deinit(gpa);

    var linted = try tigerstyle_lsp(gpa, io, &.{ "lint", "--isolated", path });
    defer linted.deinit(gpa);

    try std.testing.expectEqualStrings(checked.stdout, linted.stdout);
}

test "version prints the crate version" {
    const gpa = std.testing.allocator;
    var output = try tigerstyle_lsp(gpa, std.testing.io, &.{"version"});
    defer output.deinit(gpa);

    try std.testing.expect(std.mem.startsWith(u8, output.stdout, "tigerstyle-lsp "));
}

test "rule explains one rule" {
    const gpa = std.testing.allocator;
    var output = try tigerstyle_lsp(gpa, std.testing.io, &.{ "rule", "TS001" });
    defer output.deinit(gpa);

    try expect_contains(&.{ .part = "no-recursion", .text = output.stdout });
    try expect_contains(&.{ .part = "severity: error", .text = output.stdout });
}

test "rule lists every rule without an argument" {
    const gpa = std.testing.allocator;
    var output = try tigerstyle_lsp(gpa, std.testing.io, &.{"rule"});
    defer output.deinit(gpa);

    try std.testing.expectEqual(@as(u32, 63), line_count(output.stdout));
}

test "config prints the resolved settings" {
    const gpa = std.testing.allocator;
    var output = try tigerstyle_lsp(gpa, std.testing.io, &.{ "config", "--isolated" });
    defer output.deinit(gpa);

    try expect_contains(&.{ .part = "line_length_max = 100", .text = output.stdout });
    try expect_contains(&.{ .part = "parameters_max = 7", .text = output.stdout });
}

test "show settings matches the config subcommand" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var one = try tigerstyle_lsp(gpa, io, &.{ "config", "--isolated", "--show-settings" });
    defer one.deinit(gpa);

    var two = try tigerstyle_lsp(gpa, io, &.{ "check", "--isolated", "--show-settings", "." });
    defer two.deinit(gpa);

    try std.testing.expectEqualStrings(one.stdout, two.stdout);
}

test "config explains one option" {
    const gpa = std.testing.allocator;
    var output = try tigerstyle_lsp(gpa, std.testing.io, &.{ "config", "line_length_max" });
    defer output.deinit(gpa);

    try std.testing.expect(std.mem.startsWith(u8, output.stdout, "line_length_max"));
    try expect_contains(&.{ .part = "Default: 100", .text = output.stdout });
    try expect_contains(&.{ .part = "line_length_max = 100", .text = output.stdout });
}

test "config refuses an unknown option" {
    const gpa = std.testing.allocator;
    var output = try tigerstyle_lsp(gpa, std.testing.io, &.{ "config", "not_a_real_key" });
    defer output.deinit(gpa);

    try expect_code(&output, 2);
    try expect_contains(&.{ .part = "names no option", .text = output.stderr });
}

test "rule refuses an unknown name" {
    const gpa = std.testing.allocator;
    var output = try tigerstyle_lsp(gpa, std.testing.io, &.{ "rule", "not_a_real_rule" });
    defer output.deinit(gpa);

    try expect_code(&output, 2);
    try expect_contains(&.{ .part = "no rule named", .text = output.stderr });
}

test "config lists every option under all" {
    const gpa = std.testing.allocator;
    var output = try tigerstyle_lsp(gpa, std.testing.io, &.{ "config", "--all" });
    defer output.deinit(gpa);

    try expect_contains(&.{ .part = "assertions_per_function_min", .text = output.stdout });
    try expect_contains(&.{ .part = "line_length_max", .text = output.stdout });
}

test "rule names the languages it reaches" {
    const gpa = std.testing.allocator;
    var output = try tigerstyle_lsp(gpa, std.testing.io, &.{ "rule", "TS001" });
    defer output.deinit(gpa);

    try expect_contains(&.{
        .part = "languages: go javascript odin python rust typescript zig",
        .text = output.stdout,
    });
}

test "a clean run writes nothing to standard error" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace: Workspace = try .init(gpa, io, &.{ .name = "quiet-run", .suite = suite });
    defer workspace.deinit();

    const source = try workspace.write(&.{
        .body = "fn helper(value: u32) -> u32 {\n    assert!(value > 0);\n\n    value\n}\n",
        .name = "a.rs",
    });

    var output = try check(gpa, io, &.{source});
    defer output.deinit(gpa);

    try std.testing.expectEqualStrings("", output.stderr);
}

test "the verbose flag prints the freeze report" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace: Workspace = try .init(gpa, io, &.{ .name = "verbose", .suite = suite });
    defer workspace.deinit();

    const source = try workspace.write(&.{ .body = camel, .name = "a.rs" });
    var output = try check(gpa, io, &.{ "--verbose", source });
    defer output.deinit(gpa);

    try expect_contains(&.{ .part = "limit path_bytes_max", .text = output.stderr });
    try expect_contains(&.{ .part = "frozen:", .text = output.stderr });
}

test "the silent flag prints nothing" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace: Workspace = try .init(gpa, io, &.{ .name = "silent", .suite = suite });
    defer workspace.deinit();

    const source = try workspace.write(&.{ .body = camel, .name = "a.rs" });
    var output = try check(gpa, io, &.{ "--silent", source });
    defer output.deinit(gpa);

    try std.testing.expectEqualStrings("", output.stdout);
    try std.testing.expectEqualStrings("", output.stderr);
}

test "a refused required version exits two" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace: Workspace = try .init(gpa, io, &.{ .name = "required-version", .suite = suite });
    defer workspace.deinit();

    _ = try workspace.write(&.{
        .body = "required_version = \">=99.0.0\"\n",
        .name = "tigerstyle.toml",
    });

    const source = try workspace.write(&.{ .body = camel, .name = "a.rs" });
    var command = try binary(gpa, io);
    defer command.deinit(gpa);

    try command.arguments_add(gpa, &.{ "check", "--no-cache", source });
    command.directory_set(workspace.root);

    var output = try finished(gpa, try command.output(gpa, io));
    defer output.deinit(gpa);

    try expect_code(&output, 2);
}

test "show files lists the walk" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace: Workspace = try .init(gpa, io, &.{ .name = "files", .suite = suite });
    defer workspace.deinit();

    _ = try workspace.write(&.{ .body = camel, .name = "a.rs" });
    _ = try workspace.write(&.{ .body = "value = 1\n", .name = "b.py" });

    var output = try tigerstyle_lsp(gpa, io, &.{ "check", "--show-files", workspace.root });
    defer output.deinit(gpa);

    try std.testing.expectEqual(@as(u32, 2), line_count(output.stdout));
}

test "show files lists a walk longer than the artifact buffer" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace: Workspace = try .init(gpa, io, &.{ .name = "files_long", .suite = suite });
    defer workspace.deinit();

    const stem: [listing_stem_bytes]u8 = @splat('a');
    var name_buffer: [listing_stem_bytes + 16]u8 = undefined;

    for (0..listing_file_count) |index| {
        const name = try std.mem.print(&name_buffer, "{s}_{d}.py", .{ &stem, index });

        _ = try workspace.write(&.{ .body = "value = 1\n", .name = name });
    }

    var output = try tigerstyle_lsp(gpa, io, &.{ "check", "--show-files", workspace.root });
    defer output.deinit(gpa);

    try expect_code(&output, 0);
    try std.testing.expect(output.stdout.len > listing_bytes_min);
    try std.testing.expectEqual(@as(u32, listing_file_count), line_count(output.stdout));
}

test "statistics counts a rule once per finding" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace: Workspace = try .init(gpa, io, &.{ .name = "statistics", .suite = suite });
    defer workspace.deinit();

    const source = try workspace.write(&.{
        .body = "fn helper() {\n    let maxValue = 1;\n    let minValue = 2;\n}\n",
        .name = "a.rs",
    });

    var output = try check(gpa, io, &.{ "--extend-select", "TS032", "--statistics", source });
    defer output.deinit(gpa);

    try expect_contains(&.{ .part = "2  TS032", .text = output.stdout });
}

test "statistics in json are one object a rule" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace: Workspace = try .init(gpa, io, &.{ .name = "statistics-json", .suite = suite });
    defer workspace.deinit();

    const source = try workspace.write(&.{
        .body = "fn helper() {\n    let maxValue = 1;\n    let minValue = 2;\n}\n",
        .name = "a.rs",
    });

    const clean = try workspace.write(&.{ .body = "fn helper() {\n}\n", .name = "b.rs" });

    var output = try check(gpa, io, &.{
        "--select",
        "TS032",
        "--format",
        "json",
        "--statistics",
        source,
    });

    defer output.deinit(gpa);

    try std.testing.expectEqualStrings(
        \\[
        \\  {
        \\    "code": "TS032",
        \\    "count": 2,
        \\    "fixable": false,
        \\    "fixable_count": 0,
        \\    "name": "snake-case-names",
        \\    "url": "https://github.com/braycarlson/tigerstyle-lsp/blob/main/docs/rules/TS032.md"
        \\  }
        \\]
        \\
    ,
        output.stdout,
    );

    var empty = try check(gpa, io, &.{
        "--select",
        "TS032",
        "--format",
        "json",
        "--statistics",
        clean,
    });

    defer empty.deinit(gpa);

    try std.testing.expectEqualStrings("[]\n", empty.stdout);
}

test "statistics refuses machine formats other than json" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var workspace: Workspace = try .init(gpa, io, &.{
        .name = "statistics-wrapper",
        .suite = suite,
    });

    defer workspace.deinit();

    const source = try workspace.write(&.{ .body = camel, .name = "a.rs" });

    const refused = [_][]const u8{
        "azure",
        "github",
        "gitlab",
        "json-lines",
        "junit",
        "pylint",
        "rdjson",
        "sarif",
    };

    for (refused) |format| {
        var output = try check(gpa, io, &.{
            "--select",
            "TS032",
            "--format",
            format,
            "--statistics",
            source,
        });

        defer output.deinit(gpa);

        try expect_code(&output, 2);
        try std.testing.expectEqualStrings("", output.stdout);
        try expect_contains(&.{ .part = "--statistics", .text = output.stderr });
        try expect_contains(&.{ .part = format, .text = output.stderr });
    }
}

test "a selector whose digits overrun a code names no rule" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace: Workspace = try .init(gpa, io, &.{ .name = "selector-overrun", .suite = suite });
    defer workspace.deinit();

    const source = try workspace.write(&.{ .body = camel, .name = "a.rs" });
    var output = try check(gpa, io, &.{ "--select", "TS9999999999", source });
    defer output.deinit(gpa);

    try expect_contains(&.{
        .part = "a selector on the command line names no rule",
        .text = output.stderr,
    });

    try expect_code(&output, 0);
}

test "a report that cannot be written fails the run" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace: Workspace = try .init(gpa, io, &.{ .name = "output-file-full", .suite = suite });
    defer workspace.deinit();

    const source = try workspace.write(&.{
        .body = "fn helper() {\n    let value = 1;\n}\n",
        .name = "a.rs",
    });

    const device_full = "/dev/full";

    const device_held = if (std.Io.Dir.cwd().access(io, device_full, .{ .write = true })) |_|
        true
    else |err| switch (err) {
        error.AccessDenied,
        error.BadPathName,
        error.FileNotFound,
        error.PermissionDenied,
        error.ReadOnlyFileSystem,
        => false,
        error.Canceled,
        error.FileBusy,
        error.InputOutput,
        error.NameTooLong,
        error.SymLinkLoop,
        error.SystemResources,
        error.Unexpected,
        => return err,
    };

    const target = if (device_held) device_full else try workspace.write(&.{
        .body = "",
        .name = "report.json",
    });

    var locked: ?std.Io.File = null;
    defer if (locked) |file| file.close(io);

    if (!device_held) {
        locked = try std.Io.Dir.cwd().openFile(io, target, .{
            .lock = .exclusive,
            .mode = .read_write,
        });
    }

    var output = try check(gpa, io, &.{
        "--format",
        "json",
        "--output-file",
        target,
        source,
    });

    defer output.deinit(gpa);

    try expect_contains(&.{
        .part = "the report could not be written in full",
        .text = output.stderr,
    });

    try expect_code(&output, 1);
}

test "a gitignored directory is skipped" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace: Workspace = try .init(gpa, io, &.{ .name = "gitignore", .suite = suite });
    defer workspace.deinit();

    _ = try workspace.write(&.{ .body = camel, .name = "a.rs" });
    _ = try workspace.write(&.{ .body = camel, .name = "vendor/b.rs" });
    _ = try workspace.write(&.{ .body = "vendor/\n", .name = ".gitignore" });

    var output = try check(gpa, io, &.{ "--extend-select", "TS032", workspace.root });
    defer output.deinit(gpa);

    try expect_contains(&.{ .part = "a.rs", .text = output.stdout });
    try expect_lacks(&.{ .part = "b.rs", .text = output.stdout });
}

test "stdin reads under its given name" {
    const gpa = std.testing.allocator;

    var output = try piped(
        gpa,
        std.testing.io,
        &.{ "check", "--isolated", "--extend-select", "TS032", "--stdin-filename", "a.rs", "-" },
        camel,
    );

    defer output.deinit(gpa);

    const named = std.mem.startsWith(u8, output.stdout, "a.rs:2:9:");

    if (!named) std.debug.print("{s}\n", .{output.stdout});

    try std.testing.expect(named);
    try expect_code(&output, 1);
}

test "a fixed standard input is written to standard output" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace: Workspace = try .init(gpa, io, &.{ .name = "stdin-fix", .suite = suite });
    defer workspace.deinit();

    var output = try piped(
        gpa,
        io,
        &.{
            "check",
            "--isolated",
            "--extend-select",
            "TS031",
            "--stdin-filename",
            "a.rs",
            "--fix-only",
            "-",
        },
        note,
    );

    defer output.deinit(gpa);

    try std.testing.expectEqualStrings(note_fixed, output.stdout);
    try expect_code(&output, 0);
    try std.testing.expect(!try workspace.exists("-"));
    try std.testing.expectError(
        error.FileNotFound,
        std.Io.Dir.cwd().access(io, "-", .{
            .execute = false,
            .follow_symlinks = true,
            .read = false,
            .write = false,
        }),
    );
}

test "a suppressed standard input is written to standard output" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var output = try piped(
        gpa,
        io,
        &.{
            "check",
            "--isolated",
            "--extend-select",
            "TS031",
            "--stdin-filename",
            "a.rs",
            "--add-suppressions",
            "-",
        },
        note,
    );

    defer output.deinit(gpa);

    try expect_contains(&.{ .part = "tigerstyle-ignore: TS031", .text = output.stdout });
    try expect_code(&output, 0);
    try std.testing.expectError(
        error.FileNotFound,
        std.Io.Dir.cwd().access(io, "-", .{
            .execute = false,
            .follow_symlinks = true,
            .read = false,
            .write = false,
        }),
    );
}

test "a fix run on standard input writes the source back whole and reports on standard error" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const short = "// this is a note\nfn main() {\n    let v = 1;\n}\n";
    const short_fixed = "// This is a note.\nfn main() {\n    let v = 1;\n}\n";
    const reported = "a.rs:3:9: info TS037";

    const arguments = [_][]const u8{
        "check",
        "--isolated",
        "--extend-select",
        "TS031,TS037",
        "--format",
        "concise",
        "--stdin-filename",
        "a.rs",
    };

    var fixed = try piped(gpa, io, &(arguments ++ [_][]const u8{ "--fix", "-" }), short);
    defer fixed.deinit(gpa);

    try std.testing.expectEqualStrings(short_fixed, fixed.stdout);
    try expect_contains(&.{ .part = reported, .text = fixed.stderr });
    try expect_code(&fixed, 1);

    var untouched = try piped(gpa, io, &(arguments ++ [_][]const u8{"--fix"}), short_fixed);
    defer untouched.deinit(gpa);

    try std.testing.expectEqualStrings(short_fixed, untouched.stdout);
    try expect_contains(&.{ .part = reported, .text = untouched.stderr });
    try expect_code(&untouched, 1);

    var silent = try piped(gpa, io, &(arguments ++ [_][]const u8{"--fix-only"}), short_fixed);
    defer silent.deinit(gpa);

    try std.testing.expectEqualStrings(short_fixed, silent.stdout);
    try expect_code(&silent, 0);

    var unknown = try piped(
        gpa,
        io,
        &.{ "check", "--isolated", "--fix", "--stdin-filename", "notes.txt", "-" },
        "plain words\n",
    );

    defer unknown.deinit(gpa);

    try std.testing.expectEqualStrings("plain words\n", unknown.stdout);
}

test "standard input is judged by the configuration and exclusions of its given name" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace: Workspace = try .init(gpa, io, &.{ .name = "stdin-config", .suite = suite });
    defer workspace.deinit();

    const selected = "extend_select = [\"TS032\"]\n";
    const ignored_body = selected ++ "ignore = [\"TS032\"]\n";
    const excluded_body = selected ++ "exclude = [\"**/migrations/**\"]\nforce_exclude = true\n";

    _ = try workspace.write(&.{ .body = selected, .name = "tigerstyle.toml" });
    _ = try workspace.write(&.{ .body = ignored_body, .name = "deep/tigerstyle.toml" });
    _ = try workspace.write(&.{ .body = excluded_body, .name = "orders/tigerstyle.toml" });

    const outer = try workspace.path("a.rs");
    var reported = try piped(gpa, io, &.{ "check", "--stdin-filename", outer, "-" }, camel);
    defer reported.deinit(gpa);

    try expect_contains(&.{ .part = "TS032", .text = reported.stdout });
    try expect_code(&reported, 1);

    const inner = try workspace.path("deep/b.rs");
    var ignored = try piped(gpa, io, &.{ "check", "--stdin-filename", inner, "-" }, camel);
    defer ignored.deinit(gpa);

    try expect_lacks(&.{ .part = "TS032", .text = ignored.stdout });
    try expect_code(&ignored, 0);

    const migration = try workspace.path("orders/migrations/m.rs");
    var excluded = try piped(gpa, io, &.{ "check", "--stdin-filename", migration, "-" }, camel);
    defer excluded.deinit(gpa);

    try std.testing.expectEqualStrings("", excluded.stdout);
    try expect_code(&excluded, 0);

    var echoed = try piped(
        gpa,
        io,
        &.{ "check", "--fix", "--stdin-filename", migration, "-" },
        camel,
    );

    defer echoed.deinit(gpa);

    try std.testing.expectEqualStrings(camel, echoed.stdout);
    try expect_code(&echoed, 0);
}

test "a standard input name with no path reads standard input" {
    const gpa = std.testing.allocator;

    var output = try piped(
        gpa,
        std.testing.io,
        &.{ "check", "--isolated", "--extend-select", "TS032", "--stdin-filename", "a.rs" },
        camel,
    );

    defer output.deinit(gpa);

    try std.testing.expect(std.mem.startsWith(u8, output.stdout, "a.rs:2:9:"));
    try expect_code(&output, 1);
}

test "format reads standard input under its given name and leaves the directory alone" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace: Workspace = try .init(gpa, io, &.{ .name = "stdin-format", .suite = suite });
    defer workspace.deinit();

    const unformatted = "fn main(){let value=1;}\n";
    const formatted = "fn main() {\n    let value = 1;\n}\n";

    _ = try workspace.write(&.{ .body = unformatted, .name = "other.rs" });

    const forms = [_][]const []const u8{
        &.{ "format", "--isolated", "--stdin-filename", "a.rs" },
        &.{ "format", "--isolated", "--stdin-filename", "a.rs", "-" },
    };

    for (forms) |arguments| {
        var command = try binary(gpa, io);
        defer command.deinit(gpa);

        command.directory_set(workspace.root);
        try command.arguments_add(gpa, arguments);

        var output = try finished(gpa, try command.output_piped(gpa, io, unformatted));
        defer output.deinit(gpa);

        try std.testing.expectEqualStrings(formatted, output.stdout);
        try expect_contains(&.{ .part = "formatted 1 file", .text = output.stderr });
        try expect_code(&output, 0);
        try std.testing.expectEqualStrings(unformatted, try workspace.read("other.rs"));
    }

    var differed = try piped(
        gpa,
        io,
        &.{ "format", "--isolated", "--diff", "--stdin-filename", "a.rs", "-" },
        unformatted,
    );

    defer differed.deinit(gpa);

    try expect_contains(&.{ .part = "+    let value = 1;", .text = differed.stdout });
    try expect_code(&differed, 1);
}

test "format parses a rust file at the edition its manifest names" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace: Workspace = try .init(gpa, io, &.{ .name = "edition-format", .suite = suite });
    defer workspace.deinit();

    const unformatted = "fn gen(){let gen=1;}\n";
    const formatted = "fn gen() {\n    let gen = 1;\n}\n";

    const rows = [_]struct { code: u8, edition: []const u8, expected: []const u8 }{
        .{ .code = 0, .edition = "2015", .expected = formatted },
        .{ .code = 0, .edition = "2018", .expected = formatted },
        .{ .code = 0, .edition = "2021", .expected = formatted },
        .{ .code = 1, .edition = "2024", .expected = unformatted },
    };

    for (rows) |row| {
        errdefer std.debug.print("case failed: {s}\n", .{row.edition});

        const manifest = try gpa.print(
            "[package]\nname = \"held\"\nversion = \"0.1.0\"\nedition = \"{s}\"\n",
            .{row.edition},
        );

        defer gpa.free(manifest);

        const manifest_name = try gpa.print("{s}/Cargo.toml", .{row.edition});
        defer gpa.free(manifest_name);

        const source_name = try gpa.print("{s}/src/lib.rs", .{row.edition});
        defer gpa.free(source_name);

        _ = try workspace.write(&.{ .body = manifest, .name = manifest_name });

        const source = try workspace.write(&.{ .body = unformatted, .name = source_name });

        var named = try piped(
            gpa,
            io,
            &.{ "format", "--isolated", "--stdin-filename", source, "-" },
            unformatted,
        );

        defer named.deinit(gpa);

        try expect_code(&named, row.code);
        try std.testing.expectEqualStrings(row.expected, named.stdout);

        var output = try tigerstyle_lsp(gpa, io, &.{ "format", "--isolated", source });
        defer output.deinit(gpa);

        try expect_code(&output, row.code);
        try std.testing.expectEqualStrings(row.expected, try workspace.read(source_name));
    }
}

test "an include glob narrows the scan" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace: Workspace = try .init(gpa, io, &.{ .name = "include", .suite = suite });
    defer workspace.deinit();

    _ = try workspace.write(&.{ .body = camel, .name = "a.rs" });
    _ = try workspace.write(&.{ .body = "def f():\n    maxValue = 1\n", .name = "b.py" });

    var every = try check(gpa, io, &.{ "--extend-select", "TS032", workspace.root });
    defer every.deinit(gpa);

    try expect_contains(&.{ .part = "a.rs", .text = every.stdout });
    try expect_contains(&.{ .part = "b.py", .text = every.stdout });

    var narrowed = try check(gpa, io, &.{
        "--extend-select",
        "TS032",
        "--include",
        "*.rs",
        workspace.root,
    });

    defer narrowed.deinit(gpa);

    try expect_contains(&.{ .part = "a.rs", .text = narrowed.stdout });
    try expect_lacks(&.{ .part = "b.py", .text = narrowed.stdout });
}

test "an include glob and an exclude glob compose" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace: Workspace = try .init(gpa, io, &.{ .name = "include-exclude", .suite = suite });
    defer workspace.deinit();

    _ = try workspace.write(&.{ .body = camel, .name = "a.rs" });
    _ = try workspace.write(&.{ .body = camel, .name = "b.rs" });

    var output = try check(gpa, io, &.{
        "--extend-select",
        "TS032",
        "--include",
        "*.rs",
        "--exclude",
        "b.rs",
        workspace.root,
    });

    defer output.deinit(gpa);

    try expect_contains(&.{ .part = "a.rs", .text = output.stdout });
    try expect_lacks(&.{ .part = "b.rs", .text = output.stdout });
}

test "a malformed exclude glob is reported once with its reason" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace: Workspace = try .init(gpa, io, &.{ .name = "malformed-glob", .suite = suite });
    defer workspace.deinit();

    _ = try workspace.write(&.{ .body = camel, .name = "a.rs" });

    var output = try check(gpa, io, &.{
        "--extend-select",
        "TS032",
        "--exclude",
        "[abc",
        workspace.root,
    });

    defer output.deinit(gpa);

    try expect_contains(&.{
        .part = "a pattern is skipped: the character class opens with [",
        .text = output.stderr,
    });

    try expect_lacks(&.{
        .part = "more exclude patterns than tigerstyle-lsp reserves",
        .text = output.stderr,
    });

    try expect_contains(&.{ .part = "a.rs", .text = output.stdout });
}

test "brackets nested past the pairing bound are reported and the file still checked" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace: Workspace = try .init(gpa, io, &.{ .name = "deep-brackets", .suite = suite });
    defer workspace.deinit();

    const depth = 300;
    const opened: [depth]u8 = @splat('(');
    const closed: [depth]u8 = @splat(')');
    const head = "fn helper() {\n    let valueMax = 1;\n    held!(";
    const source = head ++ opened ++ closed ++ ");\n}\n";

    _ = try workspace.write(&.{ .body = source, .name = "a.rs" });

    var output = try check(gpa, io, &.{ "--extend-select", "TS032", workspace.root });
    defer output.deinit(gpa);

    try expect_contains(&.{
        .part = "a file nests brackets deeper than 256",
        .text = output.stderr,
    });

    try expect_contains(&.{ .part = "TS032", .text = output.stdout });
}

test "a configuration search past the path table is reported" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace: Workspace = try .init(gpa, io, &.{ .name = "long-start", .suite = suite });
    defer workspace.deinit();

    const outer: [200]u8 = @splat('d');
    const inner: [200]u8 = @splat('e');
    const long_name = outer ++ "/" ++ inner;
    const directory = try workspace.directory(long_name);

    _ = try workspace.write(&.{ .body = camel, .name = long_name ++ "/a.rs" });

    var output = try tigerstyle_lsp(gpa, io, &.{ "check", directory });
    defer output.deinit(gpa);

    try expect_contains(&.{
        .part = "the search for a configuration stopped",
        .text = output.stderr,
    });

    try expect_contains(&.{
        .part = "the start path is longer than the path table holds",
        .text = output.stderr,
    });
}

test "a baseline round trips" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace: Workspace = try .init(gpa, io, &.{ .name = "baseline", .suite = suite });
    defer workspace.deinit();

    const source = try workspace.write(&.{ .body = camel, .name = "a.rs" });
    const baseline = try workspace.path("base.txt");

    var written = try check(gpa, io, &.{
        "--extend-select",
        "TS032",
        "--write-baseline",
        baseline,
        source,
    });

    defer written.deinit(gpa);

    try expect_code(&written, 0);

    var filtered = try check(gpa, io, &.{
        "--extend-select",
        "TS032",
        "--baseline",
        baseline,
        source,
    });

    defer filtered.deinit(gpa);

    try std.testing.expectEqualStrings("", filtered.stdout);
    try expect_code(&filtered, 0);
}

test "a threshold flag reaches the rule" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace: Workspace = try .init(gpa, io, &.{ .name = "threshold-flag", .suite = suite });
    defer workspace.deinit();

    const source = try workspace.write(&.{ .body = nested, .name = "a.rs" });
    var standing = try check(gpa, io, &.{source});
    defer standing.deinit(gpa);

    try std.testing.expectEqualStrings("", standing.stdout);

    var lowered = try check(gpa, io, &.{
        "--nesting-depth-max",
        "2",
        "--format",
        "concise",
        source,
    });

    defer lowered.deinit(gpa);

    try expect_contains(&.{ .part = "TS008", .text = lowered.stdout });
    try expect_contains(&.{ .part = "over the 2 level limit", .text = lowered.stdout });
}

test "completions print for every shell" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    for ([_][]const u8{ "bash", "fish", "zsh" }) |shell| {
        var output = try tigerstyle_lsp(gpa, io, &.{ "completions", shell });
        defer output.deinit(gpa);

        try expect_contains(&.{ .part = "tigerstyle-lsp", .text = output.stdout });
    }

    try expect_run_code(gpa, io, &.{ "completions", "nonsense" }, 2);
}

test "force color wins over no color" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace: Workspace = try .init(gpa, io, &.{ .name = "color", .suite = suite });
    defer workspace.deinit();

    const source = try workspace.write(&.{ .body = camel, .name = "a.rs" });
    const arguments = [_][]const u8{ "check", "--isolated", "--extend-select", "TS032", source };
    var forced = try binary(gpa, io);
    defer forced.deinit(gpa);

    try forced.arguments_add(gpa, &arguments);
    try forced.environment_set(&.{ .key = "FORCE_COLOR", .value = "1" });
    try forced.environment_set(&.{ .key = "NO_COLOR", .value = "1" });

    var output = try finished(gpa, try forced.output(gpa, io));
    defer output.deinit(gpa);

    try expect_contains(&.{ .part = "\x1b", .text = output.stdout });

    var plain = try binary(gpa, io);
    defer plain.deinit(gpa);

    try plain.arguments_add(gpa, &arguments);
    plain.environment_remove("FORCE_COLOR");
    try plain.environment_set(&.{ .key = "NO_COLOR", .value = "1" });

    var held = try finished(gpa, try plain.output(gpa, io));
    defer held.deinit(gpa);

    try expect_lacks(&.{ .part = "\x1b", .text = held.stdout });
}

test "an unreadable path is an error rather than a finding" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace: Workspace = try .init(gpa, io, &.{ .name = "errors", .suite = suite });
    defer workspace.deinit();

    const source = try workspace.write(&.{ .body = "\xff\xfe not text\n", .name = "bad.rs" });
    var output = try check(gpa, io, &.{ "--format", "json", source });
    defer output.deinit(gpa);

    try expect_code(&output, 1);
    try std.testing.expectEqualStrings("[]", output.stdout);
    try expect_contains(&.{ .part = "error: cannot read ", .text = output.stderr });
    try expect_contains(&.{ .part = "the file is not valid UTF-8", .text = output.stderr });
}

test "an unreadable path writes an error line to standard error" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace: Workspace = try .init(gpa, io, &.{ .name = "errors-human", .suite = suite });
    defer workspace.deinit();

    const source = try workspace.write(&.{ .body = "\xff\xfe not text\n", .name = "bad.rs" });
    var output = try check(gpa, io, &.{ "--format", "concise", source });
    defer output.deinit(gpa);

    try expect_code(&output, 1);
    try std.testing.expectEqualStrings("", output.stdout);
    try expect_contains(&.{ .part = "error: cannot read ", .text = output.stderr });
}

fn expect_reported(
    workspace: *Workspace,
    options: *const struct {
        body: []const u8,
        directory: []const u8,
        name: []const u8,
        reported: []const u8,
        rules: []const u8,
    },
) !void {
    assert(options.body.len > 0);
    assert(options.directory.len > 0);
    assert(options.name.len > 0);
    assert(options.reported.len > 0);
    assert(options.rules.len > 0);

    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const concise = [_][]const u8{ "--format", "concise", "--select", options.rules };
    const source = try workspace.write(&.{ .body = options.body, .name = options.name });
    var named = try check(gpa, io, &concise ++ .{source});
    defer named.deinit(gpa);

    const arguments = [_][]const u8{ "check", "--isolated" } ++ concise;

    var input = try piped(
        gpa,
        io,
        &arguments ++ .{ "--stdin-filename", options.name, "-" },
        options.body,
    );

    defer input.deinit(gpa);

    for (0..parallel_file_count) |index| {
        const name = try gpa.print("{s}/clean_{d}.py", .{ options.directory, index });
        defer gpa.free(name);

        _ = try workspace.write(&.{ .body = "value = 1\n", .name = name });
    }

    const walked = try gpa.print("{s}/{s}", .{ options.directory, options.name });
    defer gpa.free(walked);

    _ = try workspace.write(&.{ .body = options.body, .name = walked });

    const many = try workspace.path(options.directory);
    var parallel = try check(gpa, io, &concise ++ .{many});
    defer parallel.deinit(gpa);

    for ([_]*const cli.Output{ &named, &input, &parallel }) |output| {
        try expect_code(output, 1);
        try expect_contains(&.{ .part = options.reported, .text = output.stdout });
        try std.testing.expectEqual(1, std.mem.count(u8, output.stdout, "\n"));
        try expect_lacks(&.{ .part = "cannot read", .text = output.stderr });
    }
}

test "a python file in a single byte encoding is checked as the text it declares" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace: Workspace = try .init(gpa, io, &.{ .name = "declared", .suite = suite });
    defer workspace.deinit();

    try expect_reported(&workspace, &.{
        .body = "# -*- coding: latin-1 -*-\n\n\ndef read():\n" ++
            "    caf\xe9 = '\xe9\xe9'; otherName = caf\xe9\n\n    return otherName\n",
        .directory = "latin",
        .name = "latin.py",
        .reported = "latin.py:5:18: warning TS032 the name carries uppercase letters",
        .rules = "TS032",
    });

    const undeclared = try workspace.write(&.{
        .body = "name = \"caf\xe9\"\n",
        .name = "plain.py",
    });

    var output = try check(gpa, io, &.{ "--format", "concise", undeclared });
    defer output.deinit(gpa);

    try expect_code(&output, 1);
    try expect_contains(&.{ .part = "the file is not valid UTF-8", .text = output.stderr });
}

test "a python file in shift_jis is decoded and an invalid encoding is reported once" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace: Workspace = try .init(gpa, io, &.{ .name = "refused", .suite = suite });
    defer workspace.deinit();

    try expect_reported(&workspace, &.{
        .body = "# \x82\xa0\n# coding: shift_jis\n\n\ndef read():\n    otherName = '\x82\xa0'\n",
        .directory = "raw",
        .name = "raw.py",
        .reported = "raw.py:6:5: warning TS032 the name carries uppercase letters",
        .rules = "TS032",
    });

    try expect_reported(&workspace, &.{
        .body = "# coding: shift_jis\n\n\ndef read():\n    otherName = 1\n",
        .directory = "plain",
        .name = "plain.py",
        .reported = "plain.py:5:5: warning TS032 the name carries uppercase letters",
        .rules = "TS032",
    });

    const unparsed = "warning tigerstyle-lsp the file does not parse, so no rule checked it: " ++
        "Invalid source encoding declaration";

    try expect_reported(&workspace, &.{
        .body = "# coding: nonsense\n\n\ndef read():\n    otherName = '\xe9'\n",
        .directory = "invalid",
        .name = "invalid.py",
        .reported = "invalid.py:1:11: " ++ unparsed,
        .rules = "ALL",
    });
}

test "a byte the declared encoding does not define is reported where it sits" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace: Workspace = try .init(gpa, io, &.{ .name = "undefined", .suite = suite });
    defer workspace.deinit();

    const cp1252 = "the byte 0x81 is not defined in the cp1252 encoding the file declares";
    const ascii = "the byte 0xc3 is not defined in the ascii encoding the file declares";
    const string = "# coding: cp1252\n\n\ndef read():\n    otherName = \"caf\x81\"\n";

    try expect_reported(&workspace, &.{
        .body = string,
        .directory = "string",
        .name = "string.py",
        .reported = "string.py:5:21: warning tigerstyle-lsp " ++ cp1252,
        .rules = "ALL",
    });

    try expect_reported(&workspace, &.{
        .body = "# \x81\n# coding: cp1252\n\n\ndef read():\n    otherName = 1\n",
        .directory = "comment",
        .name = "comment.py",
        .reported = "comment.py:1:3: warning tigerstyle-lsp " ++ cp1252,
        .rules = "ALL",
    });

    try expect_reported(&workspace, &.{
        .body = "# coding: ascii\n\n\ndef read():\n    otherName = \"caf\xc3\xa9\"\n",
        .directory = "ascii",
        .name = "ascii.py",
        .reported = "ascii.py:5:21: warning tigerstyle-lsp " ++ ascii,
        .rules = "ALL",
    });

    const source = try workspace.path("string/string.py");

    for ([_][]const u8{ "--diff", "--fix-only" }) |mode| {
        var output = try check(gpa, io, &.{ "--select", "ALL", mode, source });
        defer output.deinit(gpa);

        try expect_lacks(&.{ .part = "0x81", .text = output.stdout });
        try expect_lacks(&.{ .part = "cannot read", .text = output.stderr });
    }
}

test "a null byte is reported where it sits ahead of every other refusal" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace: Workspace = try .init(gpa, io, &.{ .name = "nulled", .suite = suite });
    defer workspace.deinit();

    const refused = "warning tigerstyle-lsp the file does not parse, so no rule checked it: " ++
        "Source code cannot contain null bytes";

    const latin = "# coding: latin-1\nname = \"\xe9t\xe9\"\nvalue = (\n# \x00 here\n";

    const samples = [_]struct { body: []const u8, name: []const u8, reported: []const u8 }{
        .{
            .body = latin,
            .name = "latin.py",
            .reported = "latin.py:4:3: " ++ refused,
        },
        .{
            .body = "name = \"\xc3\xa9t\xc3\xa9\"; value = 1 # \x00\n",
            .name = "wide.py",
            .reported = "wide.py:1:27: " ++ refused,
        },
        .{
            .body = "# coding: shift_jis\nx = 1\x00\n",
            .name = "shift.py",
            .reported = "shift.py:2:6: " ++ refused,
        },
        .{
            .body = "# coding: cp1252\nx = \"\x81\"\n\x00\n",
            .name = "undefined.py",
            .reported = "undefined.py:3:1: " ++ refused,
        },
    };

    for (samples) |sample| {
        try expect_reported(&workspace, &.{
            .body = sample.body,
            .directory = sample.name[0 .. sample.name.len - ".py".len],
            .name = sample.name,
            .reported = sample.reported,
            .rules = "ALL",
        });
    }

    const source = try workspace.path("latin/latin.py");
    var formatted = try tigerstyle_lsp(gpa, io, &.{ "format", "--isolated", source });
    defer formatted.deinit(gpa);

    try expect_contains(&.{
        .part = "is left alone; the file holds a null byte, which Python source cannot contain",
        .text = formatted.stderr,
    });

    try std.testing.expectEqualStrings(latin, try workspace.read("latin/latin.py"));
}

test "a python file is written back in the encoding it declares" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace: Workspace = try .init(gpa, io, &.{ .name = "rewritten", .suite = suite });
    defer workspace.deinit();

    const head = "# coding: latin-1\n\n\ndef read(caf\xe9):\n";
    const tail = "\n\n    return caf\xe9\n";

    const samples = [_]struct { arguments: []const []const u8, after: []const u8 }{
        .{
            .arguments = &.{
                "check",
                "--isolated",
                "--fix",
                "--unsafe-fixes",
                "--select",
                "TS032",
            },
            .after = head ++ "    other_name = '\xe9\xe9'" ++ tail,
        },
        .{
            .arguments = &.{ "format", "--isolated" },
            .after = head ++ "    otherName = \"\xe9\xe9\"" ++ tail,
        },
    };

    for (samples, 0..) |sample, index| {
        const body = head ++ "    otherName = '\xe9\xe9'" ++ tail;
        const name = try gpa.print("latin_{d}.py", .{index});
        defer gpa.free(name);

        const path = try workspace.write(&.{ .body = body, .name = name });
        const listed = try std.mem.concat(gpa, []const u8, &.{ sample.arguments, &.{path} });
        defer gpa.free(listed);

        try expect_run_code(gpa, io, listed, 0);
        try std.testing.expectEqualStrings(sample.after, try workspace.read(name));

        const named = [_][]const u8{ "--stdin-filename", name, "-" };
        const streamed = try std.mem.concat(gpa, []const u8, &.{ sample.arguments, &named });
        defer gpa.free(streamed);

        var output = try piped(gpa, io, streamed, body);
        defer output.deinit(gpa);

        try expect_code(&output, 0);
        try std.testing.expectEqualStrings(sample.after, output.stdout);
    }
}

test "piped input that nothing changes is echoed byte for byte beside other files" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace: Workspace = try .init(gpa, io, &.{ .name = "echoed", .suite = suite });
    defer workspace.deinit();

    const bodies = [_][]const u8{
        "# coding: latin-1\nname = \"caf\xe9\"\n",
        "# coding: cp1252\nname = \"caf\x81\"\n",
        "# coding: shift_jis\nname = \"\x82\xa0\"\n",
        "name = \"caf\xc3\xa9\"\n",
        "name = \"caf\xe9\"\n",
    };

    const first = try workspace.write(&.{ .body = "first = 1\n", .name = "first.py" });
    const last = try workspace.write(&.{ .body = "last = 1\n", .name = "last.py" });

    const commands = [_][]const []const u8{
        &.{ "check", "--isolated", "--fix", "--stdin-filename", "name.py", first, "-", last },
        &.{ "format", "--isolated", "--stdin-filename", "name.py", first, "-", last },
        &.{ "format", "--isolated", "--stdin-filename", "name.py", "-" },
    };

    for (bodies) |body| {
        for (commands) |arguments| {
            var output = try piped(gpa, io, arguments, body);
            defer output.deinit(gpa);

            try std.testing.expectEqualStrings(body, output.stdout);
        }
    }
}

test "the tokens mode prints offsets into the bytes of the file" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace: Workspace = try .init(gpa, io, &.{ .name = "tokens-declared", .suite = suite });
    defer workspace.deinit();

    const declared = "# coding: latin-1\ncaf\xe9 = '\xe9'\n";
    const refused = "# coding: nonsense\nname = 1\n";
    const latin = try workspace.write(&.{ .body = declared, .name = "latin.py" });
    const other = try workspace.write(&.{ .body = refused, .name = "other.py" });
    var output = try tigerstyle_lsp(gpa, io, &.{ "tokens", latin });
    defer output.deinit(gpa);

    try expect_code(&output, 0);

    try std.testing.expectEqualStrings(
        "0:17 comment\n18:4 identifier\n23:1 punctuation:assign\n25:3 string\n28:1 newline\n",
        output.stdout,
    );

    var rejected = try tigerstyle_lsp(gpa, io, &.{ "tokens", other });
    defer rejected.deinit(gpa);

    try expect_code(&rejected, 1);
    try expect_contains(&.{ .part = "the file declares an encoding", .text = rejected.stderr });
}

test "an inline value splits at the equals sign" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace: Workspace = try .init(gpa, io, &.{ .name = "inline-value", .suite = suite });
    defer workspace.deinit();

    const source = try workspace.write(&.{ .body = camel, .name = "sample.rs" });
    var joined = try tigerstyle_lsp(gpa, io, &.{ "check", "--isolated", "--format=json", source });
    defer joined.deinit(gpa);

    var spaced = try tigerstyle_lsp(gpa, io, &.{
        "check",
        "--isolated",
        "--format",
        "json",
        source,
    });

    defer spaced.deinit(gpa);

    try std.testing.expectEqual(joined.code, spaced.code);
    try std.testing.expectEqualStrings(joined.stdout, spaced.stdout);
    try std.testing.expectEqualStrings("[]", joined.stdout);
}

test "an argfile expands to the lines it holds" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace: Workspace = try .init(gpa, io, &.{ .name = "argfile", .suite = suite });
    defer workspace.deinit();

    const source = try workspace.write(&.{ .body = camel, .name = "sample.rs" });
    const listing = try gpa.print("--isolated\n--format\nconcise\n{s}\n", .{source});
    defer gpa.free(listing);

    const argfile = try workspace.write(&.{ .body = listing, .name = "arguments.txt" });
    const spelled = try gpa.print("@{s}", .{argfile});
    defer gpa.free(spelled);

    var expanded = try tigerstyle_lsp(gpa, io, &.{ "check", spelled });
    defer expanded.deinit(gpa);

    var direct = try tigerstyle_lsp(gpa, io, &.{
        "check",
        "--isolated",
        "--format",
        "concise",
        source,
    });

    defer direct.deinit(gpa);

    try std.testing.expectEqual(expanded.code, direct.code);
    try std.testing.expectEqualStrings(direct.stdout, expanded.stdout);
}

fn permissions_restore(io: std.Io, path: []const u8) void {
    assert(path.len > 0);

    const writable = std.Io.File.Permissions.fromMode(0o644);

    std.Io.Dir.cwd().setFilePermissions(io, path, writable, .{
        .follow_symlinks = true,
    }) catch |err| {
        std.debug.print("failed to restore permissions on {s}: {t}\n", .{ path, err });
    };
}

test "format refuses unreadable and read-only files without counting them as written" {
    if (builtin.target.os.tag == .windows) return;

    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace: Workspace = try .init(gpa, io, &.{ .name = "format-errors", .suite = suite });
    defer workspace.deinit();

    const cwd = std.Io.Dir.cwd();
    const unreadable = try workspace.write(&.{ .body = "x=1\n", .name = "unreadable.py" });

    try cwd.setFilePermissions(io, unreadable, .fromMode(0o000), .{ .follow_symlinks = true });
    defer permissions_restore(io, unreadable);

    var unreadable_out = try tigerstyle_lsp(gpa, io, &.{ "format", "--isolated", unreadable });
    defer unreadable_out.deinit(gpa);

    try expect_code(&unreadable_out, 1);

    try expect_contains(&.{
        .part = "formatted 0 files, 0 already formatted, 1 refused",
        .text = unreadable_out.stdout,
    });

    const readonly = try workspace.write(&.{ .body = "x=1\n", .name = "readonly.py" });

    try cwd.setFilePermissions(io, readonly, .fromMode(0o444), .{ .follow_symlinks = true });
    defer permissions_restore(io, readonly);

    var readonly_out = try tigerstyle_lsp(gpa, io, &.{ "format", "--isolated", readonly });
    defer readonly_out.deinit(gpa);

    try expect_code(&readonly_out, 1);
    try expect_contains(&.{
        .part = "formatted 0 files, 0 already formatted, 1 refused",
        .text = readonly_out.stdout,
    });
}

test "check reports python and zig compile checks" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace: Workspace = try .init(gpa, io, &.{ .name = "compile-checks", .suite = suite });
    defer workspace.deinit();

    const python = try workspace.write(&.{
        .body = "def duplicate(x, x):\n    return x\n",
        .name = "dup.py",
    });

    const zig = try workspace.write(&.{
        .body = "pub fn run() u32 {\n    return missing;\n}\n",
        .name = "undeclared.zig",
    });

    var py_out = try tigerstyle_lsp(gpa, io, &.{
        "check",
        "--isolated",
        "--select",
        "TS001",
        python,
    });

    defer py_out.deinit(gpa);

    try expect_code(&py_out, 1);
    try expect_contains(&.{ .part = "Duplicate parameter", .text = py_out.stdout });

    var zig_out = try tigerstyle_lsp(gpa, io, &.{
        "check",
        "--isolated",
        "--select",
        "TS001",
        zig,
    });

    defer zig_out.deinit(gpa);

    try expect_code(&zig_out, 1);
    try expect_contains(&.{ .part = "undeclared identifier", .text = zig_out.stdout });
}

test "check names paths that could not be opened in serial and parallel runs" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace: Workspace = try .init(gpa, io, &.{ .name = "unopenable", .suite = suite });
    defer workspace.deinit();

    const clean = try workspace.write(&.{ .body = "x = 1\n", .name = "clean.py" });
    const missing = try gpa.print("{s}/nothere.py", .{workspace.root});
    defer gpa.free(missing);

    var serial = try tigerstyle_lsp(gpa, io, &.{ "check", "--isolated", missing, clean });
    defer serial.deinit(gpa);

    try expect_code(&serial, 1);
    try expect_contains(&.{ .part = "nothere.py", .text = serial.stderr });
    try expect_contains(&.{ .part = "the file could not be opened", .text = serial.stderr });

    var names: [8][]u8 = undefined;
    var written: usize = 0;
    defer for (names[0..written]) |name| gpa.free(name);

    for (0..7) |index| {
        const sub = try gpa.print("f{d}.py", .{index});
        defer gpa.free(sub);

        const created = try workspace.write(&.{ .body = "x = 1\n", .name = sub });

        names[written] = try gpa.dupe(u8, created);
        written += 1;
    }

    names[written] = try gpa.dupe(u8, missing);
    written += 1;

    const parallel_arguments = [_][]const u8{
        "check",
        "--isolated",
        names[0],
        names[1],
        names[2],
        names[3],
        names[4],
        names[5],
        names[6],
        names[7],
    };

    var parallel = try tigerstyle_lsp(gpa, io, &parallel_arguments);
    defer parallel.deinit(gpa);

    try expect_code(&parallel, 1);
    try expect_contains(&.{ .part = "nothere.py", .text = parallel.stderr });
    try expect_contains(&.{ .part = "the file could not be opened", .text = parallel.stderr });
}

test "argfile recursion exits 2, expansion stops at --, and usage documents @<path>" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace: Workspace = try .init(gpa, io, &.{ .name = "argfile-depth", .suite = suite });
    defer workspace.deinit();

    const loop_path = try workspace.path("self.args");
    const loop_body = try gpa.print("@{s}\n", .{loop_path});
    defer gpa.free(loop_body);

    _ = try workspace.write(&.{ .body = loop_body, .name = "self.args" });

    const loop_argument = try gpa.print("@{s}", .{loop_path});
    defer gpa.free(loop_argument);

    var looped = try tigerstyle_lsp(gpa, io, &.{ "check", "--isolated", loop_argument });
    defer looped.deinit(gpa);

    try expect_code(&looped, 2);
    try expect_contains(&.{ .part = "depth", .text = looped.stderr });

    const literal_path = try workspace.write(&.{ .body = camel, .name = "@literal.rs" });

    var after_dash = try tigerstyle_lsp(gpa, io, &.{
        "check",
        "--isolated",
        "--select",
        "TS032",
        "--format",
        "concise",
        "--",
        literal_path,
    });

    defer after_dash.deinit(gpa);

    try expect_code(&after_dash, 1);
    try expect_contains(&.{ .part = "TS032", .text = after_dash.stdout });

    var help = try tigerstyle_lsp(gpa, io, &.{"--help"});
    defer help.deinit(gpa);

    try expect_code(&help, 0);
    try expect_contains(&.{ .part = "@<path>", .text = help.stdout });
    try expect_contains(&.{ .part = "expansion stops at --", .text = help.stdout });
}

test "a baseline warns on malformed lines, refuses unreadable files, and counts duplicates" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace: Workspace = try .init(gpa, io, &.{ .name = "baseline-errors", .suite = suite });
    defer workspace.deinit();

    const clean = try workspace.write(&.{
        .body = "fn helper() {\n    let value = 1;\n}\n",
        .name = "clean.rs",
    });

    const duplicate_source = try workspace.write(&.{
        .body = "fn helper() {\n    let badName = 1;\n    let badName = 1;\n}\n",
        .name = "dup.rs",
    });

    const single_source = try workspace.write(&.{ .body = camel, .name = "single.rs" });
    const base_path = try workspace.path("single.base");

    var recorded = try check(gpa, io, &.{
        "--select",
        "TS032",
        "--write-baseline",
        base_path,
        single_source,
    });

    defer recorded.deinit(gpa);

    try expect_code(&recorded, 0);

    const valid_key = try workspace.read("single.base");

    const conflict_body = try gpa.print("<<<<<<< HEAD\n{s}=======\nnot_a_key\n>>>>>>>\n", .{
        valid_key,
    });

    defer gpa.free(conflict_body);

    const conflict_path = try workspace.write(&.{ .body = conflict_body, .name = "conflict.txt" });

    var partial = try check(gpa, io, &.{
        "--select",
        "TS032",
        "--baseline",
        conflict_path,
        single_source,
    });

    defer partial.deinit(gpa);

    try expect_code(&partial, 0);
    try std.testing.expectEqualStrings("", partial.stdout);
    try expect_contains(&.{ .part = "conflict.txt:1: not a baseline key", .text = partial.stderr });

    const garbage = try workspace.write(&.{
        .body = "not a baseline\nstill garbage\n",
        .name = "garbage.bin",
    });

    var unreadable = try check(gpa, io, &.{ "--select", "TS032", "--baseline", garbage, clean });
    defer unreadable.deinit(gpa);

    try expect_code(&unreadable, 1);
    try expect_contains(&.{
        .part = "garbage.bin:1: not a baseline key; the baseline file could not be read",
        .text = unreadable.stderr,
    });

    const empty_base = try workspace.write(&.{ .body = "", .name = "empty.base" });
    var empty_run = try check(gpa, io, &.{ "--select", "TS032", "--baseline", empty_base, clean });
    defer empty_run.deinit(gpa);

    try expect_code(&empty_run, 0);
    try expect_lacks(&.{ .part = "not a baseline key", .text = empty_run.stderr });

    const duplicate_base = try workspace.path("dup.base");

    var duplicate_recorded = try check(gpa, io, &.{
        "--select",
        "TS032",
        "--write-baseline",
        duplicate_base,
        duplicate_source,
    });

    defer duplicate_recorded.deinit(gpa);

    const duplicate_text = try workspace.read("dup.base");
    const break_first = std.mem.findScalar(u8, duplicate_text, '\n').?;
    const one_key = try workspace.write(&.{
        .body = duplicate_text[0 .. break_first + 1],
        .name = "one.base",
    });

    var duplicate_filtered = try check(gpa, io, &.{
        "--select",
        "TS032",
        "--format",
        "concise",
        "--baseline",
        one_key,
        duplicate_source,
    });

    defer duplicate_filtered.deinit(gpa);

    try expect_code(&duplicate_filtered, 1);

    try std.testing.expectEqual(
        @as(usize, 1),
        std.mem.count(u8, duplicate_filtered.stdout, "TS032"),
    );
}

test "format applies python target version from flags, tigerstyle.toml, and pyproject.toml" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace: Workspace = try .init(gpa, io, &.{ .name = "fmt-py-ver", .suite = suite });
    defer workspace.deinit();

    const t_source = "x=t'hello {name}'\n";

    var py314 = try piped(
        gpa,
        io,
        &.{ "format", "--isolated", "--target-version", "py314", "--stdin-filename", "a.py", "-" },
        t_source,
    );

    defer py314.deinit(gpa);

    try expect_code(&py314, 0);
    try std.testing.expectEqualStrings("x = t\"hello {name}\"\n", py314.stdout);

    const long_with = "with open_first_context_manager_here() as first_resource, " ++
        "open_second_context_manager_here() as second_resource:\n    pass\n";

    var py38 = try piped(
        gpa,
        io,
        &.{ "format", "--isolated", "--target-version", "py38", "--stdin-filename", "a.py", "-" },
        long_with,
    );

    defer py38.deinit(gpa);

    try expect_code(&py38, 0);
    try expect_lacks(&.{ .part = "with (", .text = py38.stdout });

    var py310 = try piped(
        gpa,
        io,
        &.{ "format", "--isolated", "--target-version", "py310", "--stdin-filename", "a.py", "-" },
        long_with,
    );

    defer py310.deinit(gpa);

    try expect_code(&py310, 0);
    try expect_contains(&.{ .part = "with (", .text = py310.stdout });

    const with_file = try workspace.write(&.{ .body = long_with, .name = "with_py.py" });

    _ = try workspace.write(&.{
        .body = "[project]\nname = \"demo\"\nrequires-python = \">=3.8\"\n",
        .name = "pyproject.toml",
    });

    var from_pyproject = try tigerstyle_lsp(gpa, io, &.{ "format", "--check", with_file });
    defer from_pyproject.deinit(gpa);

    try expect_code(&from_pyproject, 0);

    _ = try workspace.write(&.{
        .body = "target_version = \"py314\"\n",
        .name = "tigerstyle.toml",
    });

    const t_file = try workspace.write(&.{ .body = t_source, .name = "t_str.py" });
    var from_config = try tigerstyle_lsp(gpa, io, &.{ "format", t_file });
    defer from_config.deinit(gpa);

    try expect_code(&from_config, 0);
    try std.testing.expectEqualStrings("x = t\"hello {name}\"\n", try workspace.read("t_str.py"));
}

test "the fix marker appears on unsafe fixes only when --unsafe-fixes is passed" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace: Workspace = try .init(gpa, io, &.{ .name = "fix-marker", .suite = suite });
    defer workspace.deinit();

    const source = try workspace.write(&.{
        .body = "# missing stop\ndef read():\n    badName = 1\n    return badName\n",
        .name = "sample.py",
    });

    var safe_run = try check(gpa, io, &.{
        "--format",
        "concise",
        "--select",
        "TS031,TS032",
        source,
    });

    defer safe_run.deinit(gpa);

    try expect_code(&safe_run, 1);
    try expect_contains(&.{ .part = "TS031 [*]", .text = safe_run.stdout });
    try expect_lacks(&.{ .part = "TS032 [*]", .text = safe_run.stdout });

    var unsafe_run = try check(gpa, io, &.{
        "--format",
        "concise",
        "--select",
        "TS031,TS032",
        "--unsafe-fixes",
        source,
    });

    defer unsafe_run.deinit(gpa);

    try expect_code(&unsafe_run, 1);
    try expect_contains(&.{ .part = "TS031 [*]", .text = unsafe_run.stdout });
    try expect_contains(&.{ .part = "TS032 [*]", .text = unsafe_run.stdout });
}

test "fix summary counts safe fixes beside hidden unsafe fixes and sums under --unsafe-fixes" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace: Workspace = try .init(gpa, io, &.{ .name = "fix-summary", .suite = suite });
    defer workspace.deinit();

    const mix = try workspace.write(&.{
        .body = "def f(x):\n    try:\n        return x\n    except:\n" ++
            "        return [\n            1,\n            2\n        ]\n",
        .name = "mix.py",
    });

    var default_run = try check(gpa, io, &.{
        "--select",
        "TS009,TS055",
        "--format",
        "concise",
        mix,
    });

    defer default_run.deinit(gpa);

    try expect_code(&default_run, 1);

    try expect_contains(&.{
        .part = "[*] 1 fixable with the `--fix` option (1 hidden fix can be enabled with the " ++
            "`--unsafe-fixes` option).",
        .text = default_run.stderr,
    });

    var unsafe_run = try check(gpa, io, &.{
        "--select",
        "TS009,TS055",
        "--format",
        "concise",
        "--unsafe-fixes",
        mix,
    });

    defer unsafe_run.deinit(gpa);

    try expect_code(&unsafe_run, 1);

    try expect_contains(&.{
        .part = "[*] 2 fixable with the `--fix` option.",
        .text = unsafe_run.stderr,
    });

    try expect_lacks(&.{ .part = "hidden", .text = unsafe_run.stderr });

    const guarded = "def f(x):\n    try:\n        return x\n    except:\n        return 1\n";
    const one = try workspace.write(&.{ .body = guarded, .name = "one.py" });

    const two = try workspace.write(&.{
        .body = guarded ++ "\n\n" ++ "def g(x):\n    try:\n        return x\n" ++
            "    except:\n        return 1\n",
        .name = "two.py",
    });

    const held_back = [_]struct { path: []const u8, text: []const u8 }{
        .{ .path = one, .text = "1 unsafe fix available with `--fix --unsafe-fixes`.\n" },
        .{ .path = two, .text = "2 unsafe fixes available with `--fix --unsafe-fixes`.\n" },
    };

    for (held_back) |case| {
        var held = try check(gpa, io, &.{ "--select", "TS009", "--format", "concise", case.path });
        defer held.deinit(gpa);

        try expect_code(&held, 1);
        try std.testing.expectEqualStrings(case.text, held.stderr);
        try expect_lacks(&.{ .part = "[*]", .text = held.stdout });
    }
}

test "output-file creates parent directories and fails with exit 2 when uncreatable" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace: Workspace = try .init(gpa, io, &.{ .name = "output-file", .suite = suite });
    defer workspace.deinit();

    const source = try workspace.write(&.{ .body = "use std::fmt::*;\n", .name = "b.rs" });
    const nested_out = try workspace.path("out/sub/report.txt");

    var created = try check(gpa, io, &.{
        "--exit-zero",
        "--format",
        "concise",
        "--output-file",
        nested_out,
        source,
    });

    defer created.deinit(gpa);

    try expect_code(&created, 0);
    try std.testing.expectEqualStrings("", created.stdout);
    try expect_contains(&.{ .part = "TS011", .text = try workspace.read("out/sub/report.txt") });

    const directory_target = try workspace.directory("existing_dir");

    var failed = try check(gpa, io, &.{
        "--exit-zero",
        "--format",
        "concise",
        "--output-file",
        directory_target,
        source,
    });

    defer failed.deinit(gpa);

    try expect_code(&failed, 2);
    try std.testing.expectEqualStrings("", failed.stdout);
    try expect_contains(&.{ .part = "cannot create output file", .text = failed.stderr });

    if (builtin.target.os.tag == .linux) {
        var process = try check(gpa, io, &.{
            "--exit-zero",
            "--format",
            "concise",
            "--output-file",
            "/proc/version",
            source,
        });

        defer process.deinit(gpa);

        try expect_code(&process, 2);
        try std.testing.expectEqualStrings("", process.stdout);
        try expect_contains(&.{ .part = "/proc/version", .text = process.stderr });
    }
}

test "an unknown --select or --fixable selector warns without emptying the set it replaces" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace: Workspace = try .init(gpa, io, &.{ .name = "unknown-sel", .suite = suite });
    defer workspace.deinit();

    const star = try workspace.write(&.{ .body = "use std::fmt::*;\n", .name = "a.rs" });
    var selected = try check(gpa, io, &.{ "--select", "TS999", "--format", "concise", star });
    defer selected.deinit(gpa);

    try expect_code(&selected, 1);
    try expect_contains(&.{ .part = "TS011", .text = selected.stdout });
    try expect_contains(&.{ .part = "TS999", .text = selected.stderr });

    const comment_file = try workspace.write(&.{ .body = note, .name = "note.rs" });

    var fixed = try check(gpa, io, &.{
        "--extend-select",
        "TS031",
        "--fixable",
        "TS999",
        "--fix",
        comment_file,
    });

    defer fixed.deinit(gpa);

    try expect_code(&fixed, 0);
    try expect_contains(&.{ .part = "TS999", .text = fixed.stderr });
    try std.testing.expectEqualStrings(note_fixed, try workspace.read("note.rs"));
}

test "invalid flag values, missing values, and subcommand scoping report specific errors" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace: Workspace = try .init(gpa, io, &.{ .name = "cli-errors", .suite = suite });
    defer workspace.deinit();

    const source = try workspace.write(&.{ .body = camel, .name = "a.rs" });
    const directory = try workspace.directory("sub");
    const notes = try workspace.write(&.{ .body = "hello\n", .name = "notes.txt" });
    const missing_py = try workspace.path("missing.py");

    const cases = [_]struct {
        argv: []const []const u8,
        code: u8,
        expected: []const u8,
    }{
        .{ .argv = &.{ "check", "--color", "bogus", source }, .code = 2, .expected = "--color" },
        .{ .argv = &.{ "check", "--color", "ALWAYS", source }, .code = 2, .expected = "ALWAYS" },
        .{
            .argv = &.{ "format", "--color", "bogus", "--check", source },
            .code = 2,
            .expected = "--color",
        },
        .{ .argv = &.{ "check", "--language", "bogus", "-" }, .code = 2, .expected = "--language" },
        .{ .argv = &.{ "check", "--select" }, .code = 2, .expected = "--select" },
        .{ .argv = &.{ "check", "--format", "bogus", source }, .code = 2, .expected = "--format" },
        .{
            .argv = &.{ "check", "--line-length-max", "abc", source },
            .code = 2,
            .expected = "--line-length-max",
        },
        .{
            .argv = &.{ "check", "--line-length-max", "0", source },
            .code = 2,
            .expected = "--line-length-max",
        },
        .{
            .argv = &.{ "check", "--respect-gitignore", "maybe", source },
            .code = 2,
            .expected = "--respect-gitignore",
        },
        .{
            .argv = &.{ "check", "--per-file-ignores", "nocolon", source },
            .code = 2,
            .expected = "--per-file-ignores",
        },
        .{ .argv = &.{ "format", "--fix", source }, .code = 2, .expected = "--fix" },
        .{ .argv = &.{ "check", "--check", source }, .code = 2, .expected = "--check" },
        .{ .argv = &.{ "rule", "TS015", "TS001" }, .code = 2, .expected = "TS001" },
        .{ .argv = &.{ "version", "extra" }, .code = 2, .expected = "extra" },
        .{ .argv = &.{ "tokens", directory }, .code = 1, .expected = "directory" },
        .{ .argv = &.{ "tokens", notes }, .code = 2, .expected = "no language lexes" },
        .{ .argv = &.{ "tokens", missing_py }, .code = 1, .expected = "missing.py" },
        .{
            .argv = &.{ "tokens", "--stdin-filename", "a.py", "-" },
            .code = 2,
            .expected = "--stdin-filename",
        },
    };

    for (cases) |case| {
        var out = try tigerstyle_lsp(gpa, io, case.argv);
        defer out.deinit(gpa);

        try expect_code(&out, case.code);
        try expect_contains(&.{ .part = case.expected, .text = out.stderr });
    }

    var warn_language = try check(gpa, io, &.{ "--language", "python", source });
    defer warn_language.deinit(gpa);

    try expect_contains(&.{ .part = "standard input", .text = warn_language.stderr });
}

test "missing extensionless paths, unsupported files, and bare stdin report distinct errors" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace: Workspace = try .init(gpa, io, &.{ .name = "missing-ext", .suite = suite });
    defer workspace.deinit();

    const missing = try workspace.path("missing_no_ext");
    const notes = try workspace.write(&.{ .body = "hello\n", .name = "notes.txt" });
    var missing_out = try check(gpa, io, &.{missing});
    defer missing_out.deinit(gpa);

    try expect_code(&missing_out, 1);
    try expect_contains(&.{ .part = "missing_no_ext", .text = missing_out.stderr });
    try expect_contains(&.{ .part = "no such file", .text = missing_out.stderr });
    try expect_lacks(&.{ .part = "no language checks", .text = missing_out.stderr });

    var notes_out = try check(gpa, io, &.{notes});
    defer notes_out.deinit(gpa);

    try expect_code(&notes_out, 1);
    try expect_contains(&.{ .part = "no language checks", .text = notes_out.stderr });
    try expect_contains(&.{ .part = "notes.txt", .text = notes_out.stderr });

    var bare_stdin = try piped(
        gpa,
        io,
        &.{ "check", "--isolated", "--select", "TS015", "-" },
        "g = lambda v: v\n",
    );

    defer bare_stdin.deinit(gpa);

    try expect_code(&bare_stdin, 1);
    try expect_contains(&.{ .part = "--stdin-filename or --language", .text = bare_stdin.stderr });
}

test "baseline matches across path spellings and rewriting drops fixed findings" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace: Workspace = try .init(gpa, io, &.{ .name = "baseline-norm", .suite = suite });
    defer workspace.deinit();

    _ = try workspace.write(&.{ .body = "g = lambda v: v\nh = lambda w: w\n", .name = "src/a.py" });

    var write_command = try binary(gpa, io);
    defer write_command.deinit(gpa);

    write_command.directory_set(workspace.root);

    try write_command.arguments_add(gpa, &.{
        "check",
        "--isolated",
        "--write-baseline",
        "base.txt",
        ".",
    });

    var written = try finished(gpa, try write_command.output(gpa, io));
    defer written.deinit(gpa);

    try expect_code(&written, 0);
    try std.testing.expectEqual(@as(u32, 2), line_count(try workspace.read("base.txt")));

    const file_absolute = try workspace.path("src/a.py");
    const source_directory = try workspace.path("src");

    const spellings = [_]struct { argument: []const u8, base: []const u8, cwd: []const u8 }{
        .{ .argument = ".", .base = "base.txt", .cwd = workspace.root },
        .{ .argument = "./src/a.py", .base = "base.txt", .cwd = workspace.root },
        .{ .argument = "src", .base = "base.txt", .cwd = workspace.root },
        .{ .argument = "src/a.py", .base = "base.txt", .cwd = workspace.root },
        .{ .argument = file_absolute, .base = "base.txt", .cwd = workspace.root },
        .{ .argument = "a.py", .base = "../base.txt", .cwd = source_directory },
    };

    for (spellings) |spelled| {
        var command = try binary(gpa, io);
        defer command.deinit(gpa);

        command.directory_set(spelled.cwd);

        try command.arguments_add(gpa, &.{
            "check",
            "--isolated",
            "--baseline",
            spelled.base,
            spelled.argument,
        });

        var out = try finished(gpa, try command.output(gpa, io));
        defer out.deinit(gpa);

        try expect_code(&out, 0);
        try std.testing.expectEqualStrings("", out.stdout);
    }

    _ = try workspace.write(&.{ .body = "h = lambda w: w\n", .name = "src/a.py" });

    var rewrite_command = try binary(gpa, io);
    defer rewrite_command.deinit(gpa);

    rewrite_command.directory_set(workspace.root);

    try rewrite_command.arguments_add(gpa, &.{
        "check",
        "--isolated",
        "--baseline",
        "base.txt",
        "--write-baseline",
        "base2.txt",
        "src/a.py",
    });

    var rewritten = try finished(gpa, try rewrite_command.output(gpa, io));
    defer rewritten.deinit(gpa);

    try expect_code(&rewritten, 0);
    try std.testing.expectEqual(@as(u32, 1), line_count(try workspace.read("base2.txt")));

    _ = try workspace.write(&.{
        .body = "g = lambda v: v\nh = lambda w: w\n",
        .name = "src/a.py",
    });

    var check_command = try binary(gpa, io);
    defer check_command.deinit(gpa);

    check_command.directory_set(workspace.root);

    try check_command.arguments_add(gpa, &.{
        "check",
        "--isolated",
        "--format",
        "concise",
        "--baseline",
        "base2.txt",
        "src/a.py",
    });

    var reintroduced = try finished(gpa, try check_command.output(gpa, io));
    defer reintroduced.deinit(gpa);

    try expect_code(&reintroduced, 1);
    try std.testing.expectEqual(@as(u32, 1), line_count(reintroduced.stdout));
}

test "statistics text table sorts by count without timings and --timings prints timings" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace: Workspace = try .init(gpa, io, &.{ .name = "stats-order", .suite = suite });
    defer workspace.deinit();

    const source = try workspace.write(&.{
        .body = "from os import *\ng = lambda v: v\nh = lambda w: w\n",
        .name = "s.py",
    });

    var first = try check(gpa, io, &.{ "--statistics", source });
    defer first.deinit(gpa);

    var second = try check(gpa, io, &.{ "--statistics", source });
    defer second.deinit(gpa);

    try expect_code(&first, 1);
    try std.testing.expectEqualStrings(first.stdout, second.stdout);

    try std.testing.expectEqualStrings(
        "      2  TS015 no-lambda\n      1  TS011 no-star-import\n      3  total\n",
        first.stdout,
    );

    var timed = try check(gpa, io, &.{ "--statistics", "--timings", source });
    defer timed.deinit(gpa);

    try expect_code(&timed, 1);
    try expect_contains(&.{ .part = "documents in", .text = timed.stdout });
}

test "jsx --add-suppressions writes jsx comments inside children and suppresses cleanly" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace: Workspace = try .init(gpa, io, &.{ .name = "jsx-suppress", .suite = suite });
    defer workspace.deinit();

    const jsx_body =
        "function Page(props) {\n" ++
        "    return (\n" ++
        "        <section>\n" ++
        "            <div onClick={() => props.go()}>hi</div>\n" ++
        "        </section>\n" ++
        "    );\n" ++
        "}\n";

    const jsx_path = try workspace.write(&.{ .body = jsx_body, .name = "e.jsx" });
    var suppressed = try check(gpa, io, &.{ "--add-suppressions", jsx_path });
    defer suppressed.deinit(gpa);

    try expect_code(&suppressed, 0);

    const after = try workspace.read("e.jsx");

    try expect_contains(&.{ .part = "{/* tigerstyle-ignore: TS015 */}", .text = after });
    try expect_lacks(&.{ .part = "// tigerstyle-", .text = after });

    var recheck = try check(gpa, io, &.{ "--preview", jsx_path });
    defer recheck.deinit(gpa);

    try expect_code(&recheck, 0);
    try std.testing.expectEqualStrings("", recheck.stdout);

    const wrapped_body =
        "function Card(props) {\n" ++
        "    return (\n" ++
        "        <>\n" ++
        "            <div title={`hello\nworld`} onClick={() => props.go()}>hi</div>\n" ++
        "        </>\n" ++
        "    );\n" ++
        "}\n";

    const wrapped_path = try workspace.write(&.{ .body = wrapped_body, .name = "wrap.tsx" });
    var wrapped_out = try check(gpa, io, &.{ "--add-suppressions", wrapped_path });
    defer wrapped_out.deinit(gpa);

    try expect_code(&wrapped_out, 0);

    const wrapped_after = try workspace.read("wrap.tsx");

    try expect_contains(&.{ .part = "{/* tigerstyle-disable: TS015 */}", .text = wrapped_after });
    try expect_contains(&.{ .part = "{/* tigerstyle-enable: TS015 */}", .text = wrapped_after });
    try expect_lacks(&.{ .part = "// tigerstyle-", .text = wrapped_after });

    var wrapped_recheck = try check(gpa, io, &.{ "--preview", wrapped_path });
    defer wrapped_recheck.deinit(gpa);

    try expect_code(&wrapped_recheck, 0);
    try std.testing.expectEqualStrings("", wrapped_recheck.stdout);
}

test "jsx --add-suppressions wraps a text run whole instead of splitting it" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace: Workspace = try .init(gpa, io, &.{ .name = "jsx-text", .suite = suite });
    defer workspace.deinit();

    const head = "function Page(props) {\n    return (\n        <p>\n";
    const tail = "        </p>\n    );\n}\n";
    const link = "<a onClick={() => props.go()}>here</a>";
    const disable = "            {/* tigerstyle-disable: TS015 */}\n";
    const enable = "            {/* tigerstyle-enable: TS015 */}\n";
    const ignore = "            {/* tigerstyle-ignore: TS015 */}\n";
    const run = "            one\n            two&nbsp;\n            three " ++ link ++ " four\n" ++
        "            five\n";
    const lone = "            <b>one</b>\n            two " ++ link ++ "\n";

    const cases = [_]struct { body: []const u8, expected: []const u8 }{
        .{ .body = head ++ run ++ tail, .expected = head ++ disable ++ run ++ enable ++ tail },
        .{
            .body = head ++ lone ++ tail,
            .expected = head ++ "            <b>one</b>\n" ++ ignore ++ "            two " ++
                link ++ "\n" ++ tail,
        },
    };

    for (cases) |case| {
        const path = try workspace.write(&.{ .body = case.body, .name = "run.jsx" });

        var suppressed = try check(gpa, io, &.{
            "--select",
            "TS015",
            "--add-suppressions",
            path,
        });

        defer suppressed.deinit(gpa);

        try expect_code(&suppressed, 0);
        try std.testing.expectEqualStrings(case.expected, try workspace.read("run.jsx"));
    }
}

test "a baseline key is the same for each spelling of an absolute path" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace: Workspace = try .init(gpa, io, &.{ .name = "baseline-abs", .suite = suite });
    defer workspace.deinit();

    _ = try workspace.directory("src/deep");
    _ = try workspace.write(&.{ .body = "h = lambda v: v\n", .name = "src/a.py" });

    const plain = try workspace.path("src/a.py");
    const root = plain[0 .. plain.len - "src/a.py".len];
    const baseline = try workspace.path("base.txt");
    const select = [_][]const u8{ "--select", "TS015" };
    var recorded = try check(gpa, io, &(select ++ .{ "--write-baseline", baseline, plain }));
    defer recorded.deinit(gpa);

    try expect_code(&recorded, 0);

    const spellings = [_][]const u8{ "src/a.py", "./src/a.py", "src/./a.py", "src/deep/../a.py" };

    for (spellings) |spelling| {
        const path = try gpa.print("{s}{s}", .{ root, spelling });
        defer gpa.free(path);

        var filtered = try check(gpa, io, &(select ++ .{ "--baseline", baseline, path }));
        defer filtered.deinit(gpa);

        try expect_code(&filtered, 0);
        try std.testing.expectEqualStrings("", filtered.stdout);
    }
}

test "show-files honors git global excludesFile the same as check" {
    if (builtin.target.os.tag == .windows) return;

    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace: Workspace = try .init(gpa, io, &.{ .name = "global-excl", .suite = suite });
    defer workspace.deinit();

    const home = try workspace.directory("home");
    const xdg = try workspace.directory("home/xdg");
    const excludes = try workspace.write(&.{
        .body = ".plans/\n",
        .name = "home/.gitignore_global",
    });

    const gitconfig = try gpa.print("[core]\n\texcludesFile = {s}\n", .{excludes});
    defer gpa.free(gitconfig);

    _ = try workspace.write(&.{ .body = gitconfig, .name = "home/.gitconfig" });
    _ = try workspace.directory("repo/.git");
    _ = try workspace.write(&.{ .body = "g = lambda v: v\n", .name = "repo/keep.py" });
    _ = try workspace.write(&.{ .body = "g = lambda v: v\n", .name = "repo/.plans/p.py" });

    const repo = try workspace.path("repo");
    var command = try binary(gpa, io);
    defer command.deinit(gpa);

    try command.environment_set(&.{ .key = "HOME", .value = home });
    try command.environment_set(&.{ .key = "XDG_CONFIG_HOME", .value = xdg });
    try command.arguments_add(gpa, &.{ "check", "--isolated", "--show-files", repo });

    var out = try finished(gpa, try command.output(gpa, io));
    defer out.deinit(gpa);

    try expect_code(&out, 0);
    try expect_contains(&.{ .part = "keep.py", .text = out.stdout });
    try expect_lacks(&.{ .part = ".plans/p.py", .text = out.stdout });
}

test "completions include format and flags from parse tables and usage lists completions" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    for ([_][]const u8{ "bash", "fish", "zsh" }) |shell| {
        var out = try tigerstyle_lsp(gpa, io, &.{ "completions", shell });
        defer out.deinit(gpa);

        try expect_code(&out, 0);
        try expect_contains(&.{ .part = "format", .text = out.stdout });
        try expect_contains(&.{ .part = "target-version", .text = out.stdout });
        try expect_contains(&.{ .part = "add-suppressions", .text = out.stdout });
        try expect_contains(&.{ .part = "timings", .text = out.stdout });
    }

    var help = try tigerstyle_lsp(gpa, io, &.{"--help"});
    defer help.deinit(gpa);

    try expect_code(&help, 0);
    try expect_contains(&.{ .part = "completions <bash|fish|zsh>", .text = help.stdout });
}

fn directory_permissions_restore(io: std.Io, path: []const u8) void {
    assert(path.len > 0);

    std.Io.Dir.cwd().setFilePermissions(io, path, .fromMode(0o755), .{
        .follow_symlinks = true,
    }) catch |err| {
        std.debug.print("failed to restore directory permissions on {s}: {t}\n", .{ path, err });
    };
}

test "config accepts kebab-case keys and prints populated defaults" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var snake = try tigerstyle_lsp(gpa, io, &.{ "config", "line_length_max" });
    defer snake.deinit(gpa);

    var kebab = try tigerstyle_lsp(gpa, io, &.{ "config", "line-length-max" });
    defer kebab.deinit(gpa);

    try expect_code(&snake, 0);
    try expect_code(&kebab, 0);
    try std.testing.expectEqualStrings(snake.stdout, kebab.stdout);

    var cache_directory = try tigerstyle_lsp(gpa, io, &.{ "config", "cache-dir" });
    defer cache_directory.deinit(gpa);

    try expect_code(&cache_directory, 0);

    try expect_contains(&.{
        .part = "Default: .tigerstyle_cache\n",
        .text = cache_directory.stdout,
    });

    var select_option = try tigerstyle_lsp(gpa, io, &.{ "config", "select" });
    defer select_option.deinit(gpa);

    try expect_code(&select_option, 0);
    try expect_contains(&.{
        .part = "Default: the default rule set\n",
        .text = select_option.stdout,
    });

    var exclude_option = try tigerstyle_lsp(gpa, io, &.{ "config", "exclude" });
    defer exclude_option.deinit(gpa);

    try expect_code(&exclude_option, 0);
    try expect_contains(&.{
        .part = "Default: the built-in skip list\n",
        .text = exclude_option.stdout,
    });

    var all = try tigerstyle_lsp(gpa, io, &.{ "config", "--all" });
    defer all.deinit(gpa);

    try expect_code(&all, 0);
    try expect_lacks(&.{ .part = "Default: \n", .text = all.stdout });
}

test "write-baseline exits 1 and names the path when it cannot be written" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace: Workspace = try .init(gpa, io, &.{ .name = "baseline-fail", .suite = suite });
    defer workspace.deinit();

    const source = try workspace.write(&.{ .body = camel, .name = "a.rs" });
    const bad_baseline = try workspace.path("nodir/b.txt");
    var output = try check(gpa, io, &.{ "--write-baseline", bad_baseline, source });
    defer output.deinit(gpa);

    try expect_code(&output, 1);
    try expect_contains(&.{ .part = "nodir/b.txt", .text = output.stderr });
    try expect_contains(&.{ .part = cli.file_missing_text, .text = output.stderr });
}

test "check and format name the file and cause on read, write, and syntax failures" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace: Workspace = try .init(gpa, io, &.{ .name = "io-causes", .suite = suite });
    defer workspace.deinit();

    const source = try workspace.write(&.{ .body = "x = 1\n", .name = "ok.py" });
    const missing_base = try workspace.path("missing-base.txt");
    var base_miss = try check(gpa, io, &.{ "--baseline", missing_base, source });
    defer base_miss.deinit(gpa);

    try expect_code(&base_miss, 1);
    try expect_contains(&.{ .part = "missing-base.txt", .text = base_miss.stderr });
    try expect_contains(&.{ .part = cli.file_missing_text, .text = base_miss.stderr });

    const directory_base = try workspace.directory("dir-base");
    var base_directory = try check(gpa, io, &.{ "--baseline", directory_base, source });
    defer base_directory.deinit(gpa);

    try expect_code(&base_directory, 1);
    try expect_contains(&.{ .part = "dir-base", .text = base_directory.stderr });
    try expect_contains(&.{ .part = cli.directory_read_text, .text = base_directory.stderr });

    const missing_format = try workspace.path("absent.py");
    var format_miss = try tigerstyle_lsp(gpa, io, &.{ "format", "--isolated", missing_format });
    defer format_miss.deinit(gpa);

    try expect_code(&format_miss, 1);
    try expect_contains(&.{ .part = "absent.py", .text = format_miss.stderr });
    try expect_contains(&.{ .part = cli.file_missing_text, .text = format_miss.stderr });

    const broken = try workspace.write(&.{ .body = "def f(:\n", .name = "broken.py" });
    var format_bad = try tigerstyle_lsp(gpa, io, &.{ "format", "--isolated", broken });
    defer format_bad.deinit(gpa);

    try expect_code(&format_bad, 1);
    try expect_contains(&.{ .part = "broken.py:1:", .text = format_bad.stderr });
    try expect_contains(&.{ .part = "left alone", .text = format_bad.stderr });
}

test "TIGER-1600 format names the nesting limit rather than a syntax error" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace: Workspace = try .init(gpa, io, &.{ .name = "format-depth", .suite = suite });
    defer workspace.deinit();

    const Case = struct { body: []const u8, name: []const u8, part: []const u8 };
    const deeper = "is left alone: the file nests deeper than tigerstyle-lsp formats";
    const python_open = "v = " ++ @as([65]u8, @splat('('));

    const cases = [_]Case{
        .{ .body = "v = " ++ grouped(64) ++ "\n", .name = "deep.py", .part = "" },
        .{ .body = "v = " ++ grouped(65) ++ "\n", .name = "deeper.py", .part = deeper },
        .{ .body = python_open, .name = "open.py", .part = "open.py:1:" },
        .{ .body = "const v = " ++ grouped(8_192) ++ ";\n", .name = "deep.zig", .part = "" },
        .{ .body = "const v = " ++ grouped(8_193) ++ ";\n", .name = "far.zig", .part = deeper },
        .{ .body = "const v = " ++ grouped(4_096) ++ ";\n", .name = "far.js", .part = deeper },
    };

    for (cases) |case| {
        const path = try workspace.write(&.{ .body = case.body, .name = case.name });
        var output = try tigerstyle_lsp(gpa, io, &.{ "format", "--isolated", path });
        defer output.deinit(gpa);

        try expect_code(&output, @intFromBool(case.part.len > 0));

        if (case.part.len > 0) {
            try expect_contains(&.{ .part = case.part, .text = output.stderr });
        }
    }
}

fn grouped(comptime depth: u32) [2 * depth + 1]u8 {
    comptime assert(depth > 0);
    comptime assert(depth <= 8_193);

    const open: [depth]u8 = @splat('(');
    const close: [depth]u8 = @splat(')');

    return (open ++ "1" ++ close).*;
}

test "check reports and exits 1 when a tree exceeds the 64 directory depth bound" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace: Workspace = try .init(gpa, io, &.{ .name = "depth-bound", .suite = suite });
    defer workspace.deinit();

    var relative: [256]u8 = undefined;
    var length: usize = 0;

    for (0..66) |_| {
        @memcpy(relative[length .. length + 2], "d/");
        length += 2;
    }

    @memcpy(relative[length .. length + 4], "a.py");
    length += 4;

    _ = try workspace.write(&.{ .body = "g = lambda v: v\n", .name = relative[0..length] });

    var output = try check(gpa, io, &.{workspace.root});
    defer output.deinit(gpa);

    try expect_code(&output, 1);
    try expect_contains(&.{ .part = "64", .text = output.stderr });
}

test "unreadable directories and overly long named paths fail with exit 1" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace: Workspace = try .init(gpa, io, &.{ .name = "unreadable-dirs", .suite = suite });
    defer workspace.deinit();

    var long_path: [400]u8 = @splat('a');
    @memcpy(long_path[397..400], ".py");

    var long_out = try check(gpa, io, &.{&long_path});
    defer long_out.deinit(gpa);

    try expect_code(&long_out, 1);
    try expect_contains(&.{ .part = "skipping a path longer than", .text = long_out.stderr });

    if (builtin.target.os.tag == .windows) return;

    const cwd = std.Io.Dir.cwd();
    const locked_root = try workspace.directory("locked-root");
    _ = try workspace.write(&.{ .body = "x = 1\n", .name = "locked-root/a.py" });

    try cwd.setFilePermissions(io, locked_root, .fromMode(0o000), .{ .follow_symlinks = true });
    defer directory_permissions_restore(io, locked_root);

    var root_out = try check(gpa, io, &.{locked_root});
    defer root_out.deinit(gpa);

    try expect_code(&root_out, 1);
    try expect_contains(&.{ .part = "locked-root", .text = root_out.stderr });

    const tree = try workspace.directory("tree");
    _ = try workspace.write(&.{ .body = "x = 1\n", .name = "tree/ok.py" });
    const locked_sub = try workspace.directory("tree/locked-sub");
    _ = try workspace.write(&.{ .body = "x = 1\n", .name = "tree/locked-sub/b.py" });

    try cwd.setFilePermissions(io, locked_sub, .fromMode(0o000), .{ .follow_symlinks = true });
    defer directory_permissions_restore(io, locked_sub);

    var tree_out = try check(gpa, io, &.{tree});
    defer tree_out.deinit(gpa);

    try expect_code(&tree_out, 1);
    try expect_contains(&.{ .part = "locked-sub", .text = tree_out.stderr });
}

test "silent suppresses findings while keeping configuration warnings and documenting it" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace: Workspace = try .init(gpa, io, &.{ .name = "silent-warn", .suite = suite });
    defer workspace.deinit();

    _ = try workspace.write(&.{ .body = "unknown_key = 1\n", .name = "tigerstyle.toml" });

    const source = try workspace.write(&.{ .body = "g = lambda v: v\n", .name = "a.py" });
    var output = try tigerstyle_lsp(gpa, io, &.{ "check", "--silent", source });
    defer output.deinit(gpa);

    try expect_code(&output, 1);
    try std.testing.expectEqualStrings("", output.stdout);
    try expect_contains(&.{ .part = "not a tigerstyle-lsp option", .text = output.stderr });

    var help = try tigerstyle_lsp(gpa, io, &.{"--help"});
    defer help.deinit(gpa);

    try expect_code(&help, 0);
    try expect_contains(&.{ .part = "keep configuration warnings", .text = help.stdout });
}

test "an extended configuration resolves its patterns against its own directory" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace: Workspace = try .init(gpa, io, &.{ .name = "extend-globs", .suite = suite });
    defer workspace.deinit();

    const configurations = [_]struct { body: []const u8, name: []const u8 }{
        .{
            .body = "select = [\"TS015\"]\nextend_exclude = [\"sub/**\", \"venv\"]\n",
            .name = "base/tigerstyle.toml",
        },
        .{
            .body = "extend = \"../base/tigerstyle.toml\"\n",
            .name = "apart/tigerstyle.toml",
        },
        .{
            .body = "select = [\"TS015\"]\n" ++
                "extend_exclude = [\"below/gen/**\", \"{below,other}/{a,b}.py\"]\n" ++
                "[per_file_ignores]\n\"**/below/quiet.py\" = [\"TS015\"]\n",
            .name = "tigerstyle.toml",
        },
        .{ .body = "extend = \"../tigerstyle.toml\"\n", .name = "below/tigerstyle.toml" },
    };

    for (configurations) |held| {
        _ = try workspace.write(&.{ .body = held.body, .name = held.name });
    }

    for ([_][]const u8{
        "apart/sub/kept.py",
        "apart/venv/skipped.py",
        "below/gen/skipped.py",
        "below/a.py",
        "below/deep/a.py",
        "below/quiet.py",
    }) |name| {
        _ = try workspace.write(&.{ .body = "held = lambda v: v\n", .name = name });
    }

    const cases = [_]struct { directory: []const u8, reported: []const []const u8 }{
        .{ .directory = "apart", .reported = &.{"kept.py"} },
        .{ .directory = "below", .reported = &.{"deep/a.py"} },
    };

    for (cases) |case| {
        const directory = try workspace.path(case.directory);
        const arguments = [_][]const u8{ "check", "--no-cache", "--format", "concise" };
        var outside = try tigerstyle_lsp(gpa, io, &(arguments ++ [_][]const u8{directory}));
        defer outside.deinit(gpa);

        var command: cli.Command = try .init(gpa, io);
        defer command.deinit(gpa);

        try command.arguments_add(gpa, &arguments);
        command.directory_set(directory);

        var inside = try command.output(gpa, io);
        defer inside.deinit(gpa);

        for ([_]*const cli.Output{ &outside, &inside }) |output| {
            try std.testing.expectEqualStrings("", output.stderr);
            try std.testing.expectEqual(1, std.mem.countScalar(u8, output.stdout, '\n'));
            for (case.reported) |name| {
                try expect_contains(&.{ .part = name, .text = output.stdout });
            }
        }
    }
}

test "silent holds back every message about a file" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace: Workspace = try .init(gpa, io, &.{ .name = "silent-files", .suite = suite });
    defer workspace.deinit();

    const broken = try workspace.write(&.{ .body = "def f(:\n", .name = "bad.py" });
    const missing = try workspace.path("missing.py");
    const unclaimed = try workspace.write(&.{ .body = "text\n", .name = "note.txt" });

    const cases = [_][]const []const u8{
        &.{ "check", "--isolated", "--no-cache", missing },
        &.{ "check", "--isolated", "--no-cache", unclaimed },
        &.{ "format", "--isolated", broken },
        &.{ "format", "--isolated", missing },
        &.{ "format", "--isolated", unclaimed },
    };

    for (cases) |arguments| {
        var spoken = try tigerstyle_lsp(gpa, io, arguments);
        defer spoken.deinit(gpa);

        try expect_code(&spoken, 1);
        try std.testing.expect(spoken.stderr.len > 0);

        var held: [5][]const u8 = undefined;

        @memcpy(held[0..arguments.len], arguments);
        held[arguments.len] = "--silent";

        var silent = try tigerstyle_lsp(gpa, io, held[0 .. arguments.len + 1]);
        defer silent.deinit(gpa);

        try expect_code(&silent, 1);
        try std.testing.expectEqualStrings("", silent.stderr);
        try std.testing.expectEqualStrings("", silent.stdout);
    }
}

test "per-file-ignores reports specific glob and empty-pattern errors instead of capacity" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace: Workspace = try .init(gpa, io, &.{ .name = "pfi-errors", .suite = suite });
    defer workspace.deinit();

    const source = try workspace.write(&.{ .body = "x = 1\n", .name = "a.py" });

    const cases = [_]struct { entry: []const u8, message: []const u8 }{
        .{ .entry = ":TS015", .message = "pattern is empty" },
        .{ .entry = "{pf,x.py:TS015", .message = "never closes" },
        .{ .entry = "[pf.py:TS015", .message = "never closes" },
        .{ .entry = "a/**b/c.py:TS015", .message = "**" },
    };

    for (cases) |case| {
        var output = try check(gpa, io, &.{ "--per-file-ignores", case.entry, source });
        defer output.deinit(gpa);

        try expect_code(&output, 0);
        try expect_contains(&.{ .part = case.entry, .text = output.stderr });
        try expect_contains(&.{ .part = case.message, .text = output.stderr });
        try expect_lacks(&.{
            .part = "more per-file exemptions than tigerstyle-lsp reserves",
            .text = output.stderr,
        });
    }
}

test "check --diff on standard input heads the diff with stdin-filename" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const source = "items = [\n    1,\n    2\n]\n";

    const arguments = [_][]const u8{
        "check",
        "--isolated",
        "--select",
        "TS055",
        "--diff",
        "--stdin-filename",
        "in.py",
        "-",
    };

    var output = try piped(gpa, io, &arguments, source);
    defer output.deinit(gpa);

    try expect_code(&output, 1);
    try expect_contains(&.{ .part = "--- in.py\n", .text = output.stdout });
    try expect_contains(&.{ .part = "+++ in.py\n", .text = output.stdout });
    try expect_lacks(&.{ .part = "--- -\n", .text = output.stdout });
}

test "conflicting cli flags exit 2 without modifying files" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace: Workspace = try .init(gpa, io, &.{ .name = "flag-conflicts", .suite = suite });
    defer workspace.deinit();

    const body = "g = lambda v: v\n";
    const source = try workspace.write(&.{ .body = body, .name = "a.py" });
    const config = try workspace.write(&.{ .body = "line_length_max = 100\n", .name = "c.toml" });
    const baseline = try workspace.path("b.txt");

    const conflicts = [_][]const []const u8{
        &.{ "check", "--isolated", "--add-suppressions", "--diff", source },
        &.{ "check", "--isolated", "--add-suppressions", "--fix", source },
        &.{ "check", "--isolated", "--add-suppressions", "--fix-only", source },
        &.{ "check", "--isolated", "--write-baseline", baseline, "--add-suppressions", source },
        &.{ "check", "--isolated", "--exit-zero", "--exit-non-zero-on-fix", "--fix", source },
        &.{ "check", "--isolated", "--config", config, source },
        &.{ "check", "--config", config, "--isolated", source },
    };

    for (conflicts) |arguments| {
        var output = try tigerstyle_lsp(gpa, io, arguments);
        defer output.deinit(gpa);

        try expect_code(&output, 2);
        try expect_contains(&.{ .part = "cannot be used with", .text = output.stderr });
    }

    const after = try workspace.read("a.py");

    try std.testing.expectEqualStrings(body, after);
}

test "artifacts exits 2 when subject is missing or unknown" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var missing = try tigerstyle_lsp(gpa, io, &.{"artifacts"});
    defer missing.deinit(gpa);

    try expect_code(&missing, 2);
    try std.testing.expectEqualStrings("", missing.stdout);

    try expect_contains(&.{
        .part = "artifacts takes coverage, rules, schema, or settings",
        .text = missing.stderr,
    });

    var unknown = try tigerstyle_lsp(gpa, io, &.{ "artifacts", "bogus" });
    defer unknown.deinit(gpa);

    try expect_code(&unknown, 2);
    try std.testing.expectEqualStrings("", unknown.stdout);
    try expect_contains(&.{ .part = "unknown artifacts subject 'bogus'", .text = unknown.stderr });
}

test "show-fixes prints applied fixes grouped by file and keeps json stdout valid" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace: Workspace = try .init(gpa, io, &.{ .name = "show-fixes", .suite = suite });
    defer workspace.deinit();

    const body =
        "items = [\n" ++
        "    1,\n" ++
        "    2\n" ++
        "]\n" ++
        "try:\n" ++
        "    x = 1\n" ++
        "except:\n" ++
        "    x = 2\n";

    const first = try workspace.write(&.{ .body = body, .name = "q.py" });

    var text_out = try check(gpa, io, &.{
        "--select",
        "TS055,TS009",
        "--fix",
        "--unsafe-fixes",
        "--show-fixes",
        first,
    });

    defer text_out.deinit(gpa);

    try expect_code(&text_out, 0);
    try expect_contains(&.{ .part = "Fixed 2 errors:\n", .text = text_out.stdout });
    try expect_contains(&.{ .part = "q.py:\n", .text = text_out.stdout });
    try expect_contains(&.{ .part = "1 x TS009 (no-bare-except)\n", .text = text_out.stdout });
    try expect_contains(&.{ .part = "1 x TS055 (trailing-comma)\n", .text = text_out.stdout });

    const second = try workspace.write(&.{ .body = body, .name = "j.py" });

    var json_out = try check(gpa, io, &.{
        "--select",
        "TS055",
        "--fix",
        "--show-fixes",
        "--format",
        "json",
        second,
    });

    defer json_out.deinit(gpa);

    try expect_code(&json_out, 0);
    try std.testing.expectEqualStrings("[]", json_out.stdout);
}

test "show-files and show-settings write their listing to the output file" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace: Workspace = try .init(gpa, io, &.{ .name = "show-output", .suite = suite });
    defer workspace.deinit();

    const source = try workspace.write(&.{ .body = camel, .name = "a.rs" });

    for ([_][]const u8{ "--show-files", "--show-settings" }) |flag| {
        const listing = try std.mem.concat(gpa, u8, &.{ "out/", flag, "/listing.txt" });
        defer gpa.free(listing);

        const target = try workspace.path(listing);
        var direct = try check(gpa, io, &.{ flag, source });
        defer direct.deinit(gpa);

        try expect_code(&direct, 0);
        try std.testing.expect(direct.stdout.len > 0);

        var output = try check(gpa, io, &.{ flag, "--output-file", target, source });
        defer output.deinit(gpa);

        try expect_code(&output, 0);
        try std.testing.expectEqualStrings("", output.stdout);
        try std.testing.expectEqualStrings(direct.stdout, try workspace.read(listing));

        var failed = try check(gpa, io, &.{ flag, "--output-file", workspace.root, source });
        defer failed.deinit(gpa);

        try expect_code(&failed, 2);
        try std.testing.expectEqualStrings("", failed.stdout);
        try expect_contains(&.{ .part = "cannot create output file", .text = failed.stderr });
    }
}

test "show-settings reports the config path and every resolved setting" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var workspace: Workspace = try .init(gpa, io, &.{
        .name = "show-settings-full",
        .suite = suite,
    });

    defer workspace.deinit();

    const config_body =
        "cache_dir = \".custom_cache\"\n" ++
        "extend_safe_fixes = [\"TS009\"]\n" ++
        "extend_unsafe_fixes = [\"TS055\"]\n" ++
        "force_exclude = true\n" ++
        "include = [\"sub/**\"]\n" ++
        "required_version = \">=0.1\"\n" ++
        "respect_gitignore = false\n" ++
        "unfixable = [\"TS031\"]\n\n" ++
        "[severity]\nTS015 = \"warning\"\n\n" ++
        "[per_file_ignores]\n\"sub/m.py\" = [\"TS015\"]\n\n" ++
        "[language.python]\nline_length_max = 88\n";

    _ = try workspace.write(&.{ .body = config_body, .name = "tigerstyle.toml" });

    const source = try workspace.write(&.{ .body = "x = 1\n", .name = "sub/m.py" });
    var output = try tigerstyle_lsp(gpa, io, &.{ "check", "--show-settings", source });
    defer output.deinit(gpa);

    try expect_code(&output, 0);
    try expect_contains(&.{ .part = "Resolved settings for: ", .text = output.stdout });
    try expect_contains(&.{ .part = "Settings path: ", .text = output.stdout });
    try expect_contains(&.{ .part = "tigerstyle.toml\n", .text = output.stdout });
    try expect_contains(&.{ .part = "cache_dir = ", .text = output.stdout });
    try expect_contains(&.{ .part = ".custom_cache\n", .text = output.stdout });
    try expect_contains(&.{ .part = "extend_safe_fixes = TS009", .text = output.stdout });
    try expect_contains(&.{ .part = "extend_unsafe_fixes = TS055", .text = output.stdout });
    try expect_contains(&.{ .part = "force_exclude = true\n", .text = output.stdout });
    try expect_contains(&.{ .part = "include = sub/**\n", .text = output.stdout });

    try expect_contains(&.{
        .part = "language.python.line_length_max = 88\n",
        .text = output.stdout,
    });

    try expect_contains(&.{
        .part = "per_file_ignores = sub/m.py: TS015\n",
        .text = output.stdout,
    });

    try expect_contains(&.{ .part = "required_version = >=0.1\n", .text = output.stdout });
    try expect_contains(&.{ .part = "respect_gitignore = false\n", .text = output.stdout });

    try expect_contains(&.{
        .part = "severity = TS015 (no-lambda) = warning\n",
        .text = output.stdout,
    });

    try expect_contains(&.{ .part = "unfixable = TS031", .text = output.stdout });
}

test "unwritable fix write reports the write error and keeps every finding of that file" {
    if (builtin.target.os.tag == .windows) return;

    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace: Workspace = try .init(gpa, io, &.{ .name = "unwritable-fix", .suite = suite });
    defer workspace.deinit();

    const body = "items = [\n    1,\n    2\n]\ng = lambda v: v\n";
    const readonly = try workspace.write(&.{ .body = body, .name = "readonly.py" });

    try std.Io.Dir.cwd().setFilePermissions(io, readonly, .fromMode(0o444), .{
        .follow_symlinks = true,
    });

    defer permissions_restore(io, readonly);

    var output = try check(gpa, io, &.{
        "--select",
        "TS055,TS015",
        "--fix",
        "--format",
        "concise",
        readonly,
    });

    defer output.deinit(gpa);

    try expect_code(&output, 1);
    try expect_contains(&.{ .part = "readonly.py", .text = output.stderr });
    try expect_contains(&.{ .part = "Permission denied", .text = output.stderr });
    try expect_contains(&.{ .part = "TS055", .text = output.stdout });
    try expect_contains(&.{ .part = "TS015", .text = output.stdout });
    try std.testing.expectEqualStrings(body, try workspace.read("readonly.py"));
}

test "atomic fix and format writes preserve permissions" {
    if (builtin.target.os.tag == .windows) return;

    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace: Workspace = try .init(gpa, io, &.{ .name = "atomic-perms", .suite = suite });
    defer workspace.deinit();

    const cwd = std.Io.Dir.cwd();
    const execute_py = try workspace.write(&.{
        .body = "items = [\n    1,\n    2\n]\n",
        .name = "run.py",
    });

    try cwd.setFilePermissions(io, execute_py, .fromMode(0o755), .{ .follow_symlinks = true });

    var fixed = try check(gpa, io, &.{ "--select", "TS055", "--fix", execute_py });
    defer fixed.deinit(gpa);

    try expect_code(&fixed, 0);

    const fix_stat = try cwd.statFile(io, execute_py, .{ .follow_symlinks = true });

    try std.testing.expectEqual(@as(u32, 0o755), fix_stat.permissions.toMode() & 0o777);

    const format_py = try workspace.write(&.{ .body = "x=1\n", .name = "fmt.py" });

    try cwd.setFilePermissions(io, format_py, .fromMode(0o755), .{ .follow_symlinks = true });

    var formatted = try tigerstyle_lsp(gpa, io, &.{ "format", "--isolated", format_py });
    defer formatted.deinit(gpa);

    try expect_code(&formatted, 0);

    const format_stat = try cwd.statFile(io, format_py, .{ .follow_symlinks = true });

    try std.testing.expectEqual(@as(u32, 0o755), format_stat.permissions.toMode() & 0o777);
}

test "fix and format write through links and in a directory without write permission" {
    if (builtin.target.os.tag == .windows) return;

    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace: Workspace = try .init(gpa, io, &.{ .name = "write-through", .suite = suite });
    defer workspace.deinit();

    const cwd = std.Io.Dir.cwd();
    const body = "items = [\n    1,\n    2\n]\n";
    const formatted = "items = [1, 2]\n";
    const closed = try workspace.directory("closed");
    const inner = try workspace.write(&.{ .body = body, .name = "closed/inner.py" });
    const target = try workspace.write(&.{ .body = body, .name = "real/target.py" });
    const first = try workspace.write(&.{ .body = body, .name = "first.py" });
    const second = try workspace.path("second.py");
    const link = try workspace.path("link.py");
    const chained = try workspace.path("chained.py");

    try cwd.symLink(io, "real/target.py", link, .{ .is_directory = false });
    try cwd.symLink(io, "link.py", chained, .{ .is_directory = false });
    try cwd.hardLink(first, cwd, second, io, .{ .follow_symlinks = false });
    try cwd.setFilePermissions(io, closed, .fromMode(0o555), .{ .follow_symlinks = true });
    defer cwd.setFilePermissions(io, closed, .fromMode(0o755), .{
        .follow_symlinks = true,
    }) catch |err| std.debug.print("{s} stays closed: {t}\n", .{ closed, err });

    const cases = [_]struct { name: []const u8, path: []const u8, read: []const u8 }{
        .{ .name = "closed/inner.py", .path = inner, .read = inner },
        .{ .name = "first.py", .path = second, .read = first },
        .{ .name = "real/target.py", .path = link, .read = target },
        .{ .name = "real/target.py", .path = chained, .read = target },
    };

    const commands = [_]struct { arguments: []const []const u8, settled: []const u8 }{
        .{
            .arguments = &.{ "check", "--isolated", "--select=TS055", "--fix" },
            .settled = "items = [\n    1,\n    2,\n]\n",
        },
        .{ .arguments = &.{ "format", "--isolated" }, .settled = formatted },
    };

    for (commands) |held| {
        for (cases) |case| {
            try cwd.writeFile(io, .{ .sub_path = case.read, .data = body });

            var command = try binary(gpa, io);
            defer command.deinit(gpa);

            try command.arguments_add(gpa, held.arguments);
            try command.arguments_add(gpa, &.{case.path});

            var output = try finished(gpa, try command.output(gpa, io));
            defer output.deinit(gpa);

            try expect_code(&output, 0);
            try std.testing.expectEqualStrings(held.settled, try workspace.read(case.name));
        }
    }

    for ([_][]const u8{ link, chained }) |path| {
        const stat = try cwd.statFile(io, path, .{ .follow_symlinks = false });

        try std.testing.expectEqual(std.Io.File.Kind.sym_link, stat.kind);
    }

    const shared = try cwd.statFile(io, first, .{ .follow_symlinks = true });

    try std.testing.expectEqual(2, shared.nlink);
    try std.testing.expectEqualStrings(formatted, try workspace.read("second.py"));
}

test "a baseline is written through a link to a file that does not exist yet" {
    if (builtin.target.os.tag == .windows) return;

    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace: Workspace = try .init(gpa, io, &.{ .name = "baseline-link", .suite = suite });
    defer workspace.deinit();

    const source = try workspace.write(&.{ .body = "g = lambda v: v\n", .name = "a.py" });
    const link = try workspace.path("link.txt");

    try std.Io.Dir.cwd().symLink(io, "absent.txt", link, .{ .is_directory = false });

    var reported = try check(gpa, io, &.{ "--select", "TS015", source });
    defer reported.deinit(gpa);

    try expect_code(&reported, 1);

    var output = try check(gpa, io, &.{ "--select", "TS015", "--write-baseline", link, source });
    defer output.deinit(gpa);

    try expect_code(&output, 0);

    const baseline = try workspace.read("absent.txt");

    try std.testing.expectEqual(1, std.mem.countScalar(u8, baseline, '\n'));

    var held = try check(gpa, io, &.{ "--select", "TS015", "--baseline", link, source });
    defer held.deinit(gpa);

    try expect_code(&held, 0);
}

fn ulimit_write_check(
    gpa: std.mem.Allocator,
    io: std.Io,
    probe: *const cli.Command,
    options: *const struct { script: []const u8, target_name: []const u8, target_path: []const u8 },
) !void {
    assert(options.script.len > 0);
    assert(options.target_path.len > 0);
    assert(options.target_name.len > 0);

    const result = try std.process.run(gpa, io, .{
        .argv = &.{ "/bin/sh", "-c", options.script, probe.binary, options.target_path },
        .environ_map = &probe.environment,
    });

    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    try std.testing.expectEqual(@as(u8, 1), switch (result.term) {
        .exited => |code| code,
        else => 255,
    });

    try expect_contains(&.{ .part = options.target_name, .text = result.stderr });
}

test "atomic fix and format writes leave files intact on write failure" {
    if (builtin.target.os.tag != .linux) return;

    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace: Workspace = try .init(gpa, io, &.{ .name = "atomic-ulimit", .suite = suite });
    defer workspace.deinit();

    var large: std.ArrayList(u8) = .empty;
    defer large.deinit(gpa);

    try large.appendSlice(gpa, "items=[\n");

    for (0..300) |_| try large.appendSlice(gpa, "  1234567890,\n");

    try large.appendSlice(gpa, "  1234567890\n]\n");

    const big_fix = try workspace.write(&.{ .body = large.items, .name = "big_fix.py" });
    const big_format = try workspace.write(&.{ .body = large.items, .name = "big_fmt.py" });
    var probe = try binary(gpa, io);
    defer probe.deinit(gpa);

    try ulimit_write_check(gpa, io, &probe, &.{
        .script = "ulimit -f 2 && exec \"$0\" check --isolated --select TS055 --fix \"$1\"",
        .target_name = "big_fix.py",
        .target_path = big_fix,
    });

    try std.testing.expectEqualStrings(large.items, try workspace.read("big_fix.py"));

    try ulimit_write_check(gpa, io, &probe, &.{
        .script = "ulimit -f 2 && exec \"$0\" format --isolated \"$1\"",
        .target_name = "big_fmt.py",
        .target_path = big_format,
    });

    try std.testing.expectEqualStrings(large.items, try workspace.read("big_fmt.py"));

    const ones: [200][2]u8 = @splat("1,".*);
    const growing = "items=[" ++ @as(*const [400]u8, @ptrCast(&ones)) ++ "]\n";
    const shared = try workspace.write(&.{ .body = growing, .name = "shared.py" });
    const other = try workspace.path("other.py");

    try std.Io.Dir.cwd().hardLink(
        shared,
        std.Io.Dir.cwd(),
        other,
        io,
        .{ .follow_symlinks = false },
    );

    try ulimit_write_check(gpa, io, &probe, &.{
        .script = "ulimit -f 1 && exec \"$0\" format --isolated \"$1\"",
        .target_name = "shared.py",
        .target_path = shared,
    });

    try std.testing.expectEqualStrings(growing, try workspace.read("shared.py"));

    var directory = try std.Io.Dir.cwd().openDir(io, workspace.root, .{ .iterate = true });
    defer directory.close(io);

    var entries = directory.iterate();

    for (0..32) |_| {
        const entry = (try entries.next(io)) orelse break;

        try std.testing.expect(!std.mem.startsWith(u8, entry.name, ".tigerstyle-"));
    }
}

test "do not modify opening header marks a file generated" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace: Workspace = try .init(gpa, io, &.{ .name = "do-not-modify", .suite = suite });
    defer workspace.deinit();

    const skipped_py = try workspace.write(&.{
        .body = "# DO NOT MODIFY\ng = lambda v: v\n",
        .name = "gen.py",
    });

    const skipped_zig = try workspace.write(&.{
        .body = "// DO NOT MODIFY\npub fn badName() void {}\n",
        .name = "gen.zig",
    });

    const kept_py = try workspace.write(&.{
        .body = "# note: DO NOT MODIFY\ng = lambda v: v\n",
        .name = "kept.py",
    });

    var skipped = try check(gpa, io, &.{ "--select", "TS015,TS032", skipped_py, skipped_zig });
    defer skipped.deinit(gpa);

    try expect_code(&skipped, 0);
    try std.testing.expectEqualStrings("", skipped.stdout);

    var kept = try check(gpa, io, &.{ "--select", "TS015", kept_py });
    defer kept.deinit(gpa);

    try expect_code(&kept, 1);
    try expect_contains(&.{ .part = "TS015", .text = kept.stdout });
}

test "format check, diff, and quiet report accurate counts without writing" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace: Workspace = try .init(gpa, io, &.{ .name = "format-summary", .suite = suite });
    defer workspace.deinit();

    const raw = "x=1\n";
    const dirty = try workspace.write(&.{ .body = raw, .name = "a.py" });
    const clean = try workspace.write(&.{ .body = "y = 2\n", .name = "b.py" });

    var checked = try tigerstyle_lsp(
        gpa,
        io,
        &.{ "format", "--isolated", "--check", dirty, clean },
    );

    defer checked.deinit(gpa);

    try expect_code(&checked, 1);

    try expect_contains(&.{
        .part = "1 file would be reformatted, 1 already formatted, 0 refused",
        .text = checked.stdout,
    });

    try std.testing.expect(std.mem.find(u8, checked.stdout, "formatted 1 file") == null);
    try std.testing.expectEqualStrings(raw, try workspace.read("a.py"));

    var diffed = try tigerstyle_lsp(gpa, io, &.{ "format", "--isolated", "--diff", dirty, clean });
    defer diffed.deinit(gpa);

    try expect_code(&diffed, 1);

    try expect_contains(&.{
        .part = "1 file would be reformatted, 1 already formatted, 0 refused",
        .text = diffed.stdout,
    });

    try std.testing.expectEqualStrings(raw, try workspace.read("a.py"));

    var quiet = try tigerstyle_lsp(gpa, io, &.{ "format", "--isolated", "--quiet", dirty });
    defer quiet.deinit(gpa);

    try expect_code(&quiet, 0);
    try std.testing.expectEqualStrings("", quiet.stdout);
    try std.testing.expectEqualStrings("x = 1\n", try workspace.read("a.py"));
}

test "format refuses missing paths, unclaimed extensions, and unnamed stdin" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace: Workspace = try .init(gpa, io, &.{ .name = "format-unclaimed", .suite = suite });
    defer workspace.deinit();

    const missing = try workspace.path("srcc");
    const css = try workspace.write(&.{ .body = "body { color: red; }\n", .name = "a.css" });
    var missing_out = try tigerstyle_lsp(gpa, io, &.{ "format", "--isolated", "--check", missing });
    defer missing_out.deinit(gpa);

    try expect_code(&missing_out, 1);
    try expect_contains(&.{ .part = "srcc", .text = missing_out.stderr });
    try expect_contains(&.{ .part = "1 refused", .text = missing_out.stdout });

    var css_out = try tigerstyle_lsp(gpa, io, &.{ "format", "--isolated", "--check", css });
    defer css_out.deinit(gpa);

    try expect_code(&css_out, 1);
    try expect_contains(&.{ .part = "no language formats", .text = css_out.stderr });
    try expect_contains(&.{ .part = "1 refused", .text = css_out.stdout });

    var bare_check = try piped(gpa, io, &.{ "format", "--isolated", "--check", "-" }, "x = 1\n");
    defer bare_check.deinit(gpa);

    try expect_code(&bare_check, 1);
    try expect_contains(&.{ .part = "--stdin-filename", .text = bare_check.stderr });

    var unknown_stdin = try piped(
        gpa,
        io,
        &.{ "format", "--isolated", "--stdin-filename", "notes.txt", "-" },
        "hello\n",
    );

    defer unknown_stdin.deinit(gpa);

    try expect_code(&unknown_stdin, 1);
    try std.testing.expectEqualStrings("hello\n", unknown_stdin.stdout);

    try expect_contains(&.{
        .part = "no language formats notes.txt",
        .text = unknown_stdin.stderr,
    });

    var bare_write = try piped(gpa, io, &.{ "format", "--isolated", "-" }, "hello\n");
    defer bare_write.deinit(gpa);

    try expect_code(&bare_write, 1);
    try std.testing.expectEqualStrings("hello\n", bare_write.stdout);
    try expect_contains(&.{ .part = "--stdin-filename", .text = bare_write.stderr });
}

test "check and format warn on empty walks unless silent is set" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace: Workspace = try .init(gpa, io, &.{ .name = "empty-walk", .suite = suite });
    defer workspace.deinit();

    const empty = try workspace.directory("empty");
    const css_directory = try workspace.directory("css_only");

    _ = try workspace.write(&.{ .body = "a {}\n", .name = "css_only/x.css" });

    var check_empty = try check(gpa, io, &.{empty});
    defer check_empty.deinit(gpa);

    try expect_code(&check_empty, 0);
    try expect_contains(&.{ .part = "no files found", .text = check_empty.stderr });

    var check_css = try check(gpa, io, &.{css_directory});
    defer check_css.deinit(gpa);

    try expect_code(&check_css, 0);
    try expect_contains(&.{ .part = "no files found", .text = check_css.stderr });

    var check_silent = try check(gpa, io, &.{ "--silent", empty });
    defer check_silent.deinit(gpa);

    try expect_code(&check_silent, 0);
    try std.testing.expect(std.mem.find(u8, check_silent.stderr, "no files found") == null);

    var format_empty = try tigerstyle_lsp(gpa, io, &.{ "format", "--isolated", empty });
    defer format_empty.deinit(gpa);

    try expect_code(&format_empty, 0);
    try expect_contains(&.{ .part = "no files found", .text = format_empty.stderr });

    var format_silent = try tigerstyle_lsp(gpa, io, &.{
        "format",
        "--isolated",
        "--silent",
        empty,
    });

    defer format_silent.deinit(gpa);

    try expect_code(&format_silent, 0);
    try std.testing.expect(std.mem.find(u8, format_silent.stderr, "no files found") == null);
    try std.testing.expectEqualStrings("", format_silent.stdout);
}

test "check walks a repository with a gitignore larger than 16 KiB" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace: Workspace = try .init(gpa, io, &.{ .name = "big-gitignore", .suite = suite });
    defer workspace.deinit();

    var rules: std.ArrayList(u8) = .empty;
    defer rules.deinit(gpa);

    for (0..700) |index| {
        try rules.print(gpa, "generated_entry_{d:0>4}.tmp\n", .{index});
    }

    try std.testing.expect(rules.items.len > 1 << 14);

    _ = try workspace.write(&.{ .body = rules.items, .name = ".gitignore" });
    _ = try workspace.write(&.{ .body = "g = lambda v: v\n", .name = "app.py" });

    var output = try check(gpa, io, &.{ "--select", "TS015", workspace.root });
    defer output.deinit(gpa);

    try expect_code(&output, 1);
    try expect_contains(&.{ .part = "TS015", .text = output.stdout });
}

test "check reports full zig compile errors past 1024 bytes and scylla syntax detail" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace: Workspace = try .init(gpa, io, &.{ .name = "long-error", .suite = suite });
    defer workspace.deinit();

    const long_name: [1_100]u8 = @splat('a');
    const zig_source = "export fn entry() void {\n    _ = " ++ long_name ++ ";\n}\n";
    const zig_file = try workspace.write(&.{ .body = zig_source, .name = "long.zig" });
    const js_file = try workspace.write(&.{ .body = "let s = \"abc\n", .name = "bad.js" });
    var zig_out = try check(gpa, io, &.{ "--select", "TS001", "--format", "json", zig_file });
    defer zig_out.deinit(gpa);

    try expect_code(&zig_out, 1);
    try expect_contains(&.{ .part = long_name ++ "'", .text = zig_out.stdout });

    var js_out = try check(gpa, io, &.{js_file});
    defer js_out.deinit(gpa);

    try expect_code(&js_out, 1);
    try expect_contains(&.{ .part = "Unterminated string literal", .text = js_out.stdout });
}

test "format indents odin and go with tabs so TS029 stays quiet" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace: Workspace = try .init(gpa, io, &.{ .name = "tab-indent", .suite = suite });
    defer workspace.deinit();

    const odin_tabs = "package p\n\nmain :: proc() {\n\tx := 1\n}\n";
    const odin_spaces = "package p\n\nmain :: proc() {\n    x := 1\n}\n";
    const go_spaces = "package p\n\nfunc main() {\n    x := 1\n    _ = x\n}\n";
    const clean_odin = try workspace.write(&.{ .body = odin_tabs, .name = "clean.odin" });
    const dirty_odin = try workspace.write(&.{ .body = odin_spaces, .name = "dirty.odin" });
    const dirty_go = try workspace.write(&.{ .body = go_spaces, .name = "dirty.go" });

    var clean_check = try tigerstyle_lsp(
        gpa,
        io,
        &.{ "format", "--isolated", "--check", clean_odin },
    );

    defer clean_check.deinit(gpa);

    try expect_code(&clean_check, 0);

    var formatted = try tigerstyle_lsp(gpa, io, &.{ "format", "--isolated", dirty_odin, dirty_go });
    defer formatted.deinit(gpa);

    try expect_code(&formatted, 0);
    try std.testing.expectEqualStrings(odin_tabs, try workspace.read("dirty.odin"));
    try expect_contains(&.{ .part = "\tx := 1\n", .text = try workspace.read("dirty.go") });

    var linted = try check(gpa, io, &.{ "--select", "TS029", dirty_odin, dirty_go });
    defer linted.deinit(gpa);

    try expect_code(&linted, 0);
    try std.testing.expectEqualStrings("", linted.stdout);
}

test "format diff prints hunks for crlf-only and missing final newline changes" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace: Workspace = try .init(gpa, io, &.{ .name = "diff-exact", .suite = suite });
    defer workspace.deinit();

    const crlf_js = try workspace.write(&.{
        .body = "let a = 1;\r\nlet b = 2;\r\n",
        .name = "crlf.js",
    });

    const crlf_odin = try workspace.write(&.{
        .body = "package p\r\n\r\nmain :: proc() {\r\n\tx := 1\r\n}\r\n",
        .name = "crlf.odin",
    });

    const crlf_rs = try workspace.write(&.{
        .body = "fn main() {\r\n    let x = 1;\r\n}\r\n",
        .name = "crlf.rs",
    });

    const no_eol_py = try workspace.write(&.{ .body = "y = 3", .name = "no_eol.py" });
    var crlf_diff = try tigerstyle_lsp(gpa, io, &.{ "format", "--isolated", "--diff", crlf_js });
    defer crlf_diff.deinit(gpa);

    try expect_code(&crlf_diff, 1);
    try expect_contains(&.{ .part = "@@ ", .text = crlf_diff.stdout });
    try expect_contains(&.{ .part = "-let a = 1;", .text = crlf_diff.stdout });

    for ([_][]const u8{ crlf_odin, crlf_rs }) |path| {
        var kept = try tigerstyle_lsp(gpa, io, &.{ "format", "--isolated", "--diff", path });
        defer kept.deinit(gpa);

        try expect_code(&kept, 0);
        try expect_lacks(&.{ .part = "@@ ", .text = kept.stdout });
    }

    var eol_diff = try tigerstyle_lsp(gpa, io, &.{ "format", "--isolated", "--diff", no_eol_py });
    defer eol_diff.deinit(gpa);

    try expect_code(&eol_diff, 1);
    try expect_contains(&.{ .part = "\\ No newline at end of file", .text = eol_diff.stdout });
}

test "format handles large element counts, many python pragmas, and configured line_length_max" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace: Workspace = try .init(gpa, io, &.{ .name = "format-bounds", .suite = suite });
    defer workspace.deinit();

    var big_list: std.ArrayList(u8) = .empty;
    defer big_list.deinit(gpa);

    try big_list.appendSlice(gpa, "values = [");

    for (0..22_000) |index| {
        if (index > 0) try big_list.appendSlice(gpa, ", ");

        try big_list.print(gpa, "{d}", .{index});
    }

    try big_list.appendSlice(gpa, "]\n");

    const big_py = try workspace.write(&.{ .body = big_list.items, .name = "big.py" });
    var pragmas: std.ArrayList(u8) = .empty;
    defer pragmas.deinit(gpa);

    for (0..1_050) |_| try pragmas.appendSlice(gpa, "x = 1  # type: ignore\n");

    const pragma_py = try workspace.write(&.{ .body = pragmas.items, .name = "pragmas.py" });
    var wide_out = try tigerstyle_lsp(gpa, io, &.{ "format", "--isolated", big_py, pragma_py });
    defer wide_out.deinit(gpa);

    try expect_code(&wide_out, 0);
    try expect_contains(&.{ .part = "0 refused", .text = wide_out.stdout });

    _ = try workspace.write(&.{
        .body = "[language.python]\nline_length_max = 79\n",
        .name = "tigerstyle.toml",
    });

    const long_call =
        "result = some_function(" ++
        "first_argument, second_argument, third_argument, fourth_arg)\n";

    const wrapped_py = try workspace.write(&.{ .body = long_call, .name = "wrapped.py" });
    var format_configuration = try tigerstyle_lsp(gpa, io, &.{ "format", wrapped_py });
    defer format_configuration.deinit(gpa);

    try expect_code(&format_configuration, 0);

    var lint_configuration = try tigerstyle_lsp(gpa, io, &.{
        "check",
        "--select",
        "TS012",
        wrapped_py,
    });

    defer lint_configuration.deinit(gpa);

    try expect_code(&lint_configuration, 0);
    try std.testing.expectEqualStrings("", lint_configuration.stdout);
}

test "format handles parseable zig files past the old 65536 element limit" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace: Workspace = try .init(gpa, io, &.{ .name = "big-zig", .suite = suite });
    defer workspace.deinit();

    var big_zig: std.ArrayList(u8) = .empty;
    defer big_zig.deinit(gpa);

    for (0..4_500) |index| {
        try big_zig.print(gpa, "pub const item_{d:0>4}: u32 = {d};\n", .{ index, index });
    }

    const zig_file = try workspace.write(&.{ .body = big_zig.items, .name = "big.zig" });
    var output = try tigerstyle_lsp(gpa, io, &.{ "format", "--isolated", "--check", zig_file });
    defer output.deinit(gpa);

    try expect_code(&output, 0);
    try expect_contains(&.{ .part = "0 refused", .text = output.stdout });
}

test "a command without the excludes of git lists what they hide" {
    if (builtin.target.os.tag == .windows) return;

    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace: Workspace = try .init(gpa, io, &.{ .name = "excludes-reset", .suite = suite });
    defer workspace.deinit();

    const home = try workspace.directory("home");
    const xdg = try workspace.directory("home/xdg");
    const excludes = try workspace.write(&.{ .body = ".plans/\n", .name = "home/.ignored" });
    const gitconfig = try gpa.print("[core]\n\texcludesFile = {s}\n", .{excludes});
    defer gpa.free(gitconfig);

    _ = try workspace.write(&.{ .body = gitconfig, .name = "home/.gitconfig" });
    _ = try workspace.directory("repo/.git");
    _ = try workspace.write(&.{ .body = "g = lambda v: v\n", .name = "repo/.plans/p.py" });

    const repo = try workspace.path("repo");
    var command = try binary(gpa, io);
    defer command.deinit(gpa);

    try command.excludes_reset();
    try command.environment_set(&.{ .key = "HOME", .value = home });
    try command.environment_set(&.{ .key = "XDG_CONFIG_HOME", .value = xdg });
    try command.arguments_add(gpa, &.{ "check", "--isolated", "--show-files", repo });

    var out = try finished(gpa, try command.output(gpa, io));
    defer out.deinit(gpa);

    try expect_code(&out, 0);
    try expect_contains(&.{ .part = ".plans/p.py", .text = out.stdout });
}
