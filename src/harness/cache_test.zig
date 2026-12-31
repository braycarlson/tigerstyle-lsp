const std = @import("std");
const assert = std.debug.assert;
const cli = @import("cli.zig");
const Workspace = @import("workspace.zig");
const cache_bytes_max = 1 << 22;
const clean_body = "fn helper() {\n    let value = 1;\n}\n";
const dirty_body = "fn helper() {\n    let maxVal= 1;\n}\n";
const signature = "Signature: 8a477f597d28d172789f06886806bc55";

comptime {
    assert(clean_body.len == dirty_body.len);
}

fn workspace_new(gpa: std.mem.Allocator, io: std.Io, name: []const u8) !Workspace {
    assert(name.len > 0);

    var workspace: Workspace = try .init(gpa, io, &.{ .name = name, .suite = "cache" });
    errdefer workspace.deinit();

    _ = try workspace.write(&.{
        .body = "extend_select = [\"TS032\"]\n",
        .name = "tigerstyle.toml",
    });

    _ = try workspace.write(&.{ .body = clean_body, .name = "a.rs" });

    return workspace;
}

fn command_bare(gpa: std.mem.Allocator, io: std.Io, workspace: *const Workspace) !cli.Command {
    var command: cli.Command = try .init(gpa, io);
    errdefer command.deinit(gpa);

    try command.arguments_add(gpa, &.{ "lint", "--format", "concise", workspace.root });

    assert(command.arguments.items.len == 5);

    return command;
}

test "clean reads the configuration the check read" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace: Workspace = try .init(gpa, io, &.{ .name = "clean-named", .suite = "cache" });
    defer workspace.deinit();

    _ = try workspace.write(&.{ .body = "cache_dir = \"held\"\n", .name = "tigerstyle.toml" });
    _ = try workspace.write(&.{ .body = "cache_dir = \"named\"\n", .name = "conf/ci.toml" });
    _ = try workspace.write(&.{ .body = clean_body, .name = "sub/a.rs" });

    const cases = [_]struct { arguments: []const []const u8, cache: []const u8 }{
        .{ .arguments = &.{ "--config", "conf/ci.toml" }, .cache = "conf/named" },
        .{ .arguments = &.{"--isolated"}, .cache = ".tigerstyle_cache" },
    };

    for (cases) |case| {
        var checked = try run_inside(gpa, io, &workspace, "check", case.arguments);
        defer checked.deinit(gpa);

        try std.testing.expect(try workspace.exists(case.cache));

        var cleaned = try run_inside(gpa, io, &workspace, "clean", case.arguments);
        defer cleaned.deinit(gpa);

        try std.testing.expectEqualStrings("removed 1 cache directories\n", cleaned.stdout);
        try std.testing.expect(!try workspace.exists(case.cache));
    }
}

test "clean removes the default cache an isolated check wrote beside a configuration" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace: Workspace = try .init(gpa, io, &.{ .name = "clean-beside", .suite = "cache" });
    defer workspace.deinit();

    _ = try workspace.write(&.{ .body = "cache_dir = \"held\"\n", .name = "tigerstyle.toml" });
    _ = try workspace.write(&.{ .body = clean_body, .name = "sub/a.rs" });

    var isolated = try run_inside(gpa, io, &workspace, "check", &.{"--isolated"});
    defer isolated.deinit(gpa);

    var configured = try run_inside(gpa, io, &workspace, "check", &.{"--no-cache"});
    defer configured.deinit(gpa);

    try std.testing.expect(try workspace.exists(".tigerstyle_cache"));
    try std.testing.expect(!try workspace.exists("held"));

    var cleaned = try run_inside(gpa, io, &workspace, "clean", &.{});
    defer cleaned.deinit(gpa);

    try std.testing.expectEqualStrings("removed 1 cache directories\n", cleaned.stdout);
    try std.testing.expect(!try workspace.exists(".tigerstyle_cache"));
}

test "clean leaves the files the cache did not write" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace: Workspace = try .init(gpa, io, &.{ .name = "clean-shared", .suite = "cache" });
    defer workspace.deinit();

    const other_tag = "Signature: 8a477f597d28d172789f06886806bc55\n# created by cargo.\n";
    const kept = [_][]const u8{ "build/output.bin", "build/1/user.bin", "sub/a.rs" };

    _ = try workspace.write(&.{ .body = "cache_dir = \"build\"\n", .name = "tigerstyle.toml" });
    _ = try workspace.write(&.{ .body = "artifact\n", .name = "build/output.bin" });
    _ = try workspace.write(&.{ .body = "artifact\n", .name = "build/1/user.bin" });
    _ = try workspace.write(&.{ .body = "partial\n", .name = "build/1/clean.bin.tmp77" });
    _ = try workspace.write(&.{ .body = clean_body, .name = "sub/a.rs" });

    var checked = try run_inside(gpa, io, &workspace, "check", &.{});
    defer checked.deinit(gpa);

    try std.testing.expect(try workspace.exists("build/1/clean.bin"));

    var cleaned = try run_inside(gpa, io, &workspace, "clean", &.{});
    defer cleaned.deinit(gpa);

    try std.testing.expectEqualStrings("removed 1 cache directories\n", cleaned.stdout);
    for (kept) |name| try std.testing.expect(try workspace.exists(name));
    try std.testing.expect(!try workspace.exists("build/CACHEDIR.TAG"));
    try std.testing.expect(!try workspace.exists("build/1/clean.bin"));
    try std.testing.expect(!try workspace.exists("build/1/clean.bin.tmp77"));

    _ = try workspace.write(&.{ .body = other_tag, .name = "build/CACHEDIR.TAG" });

    var again = try run_inside(gpa, io, &workspace, "clean", &.{});
    defer again.deinit(gpa);

    try std.testing.expectEqualStrings("removed 0 cache directories\n", again.stdout);
    try std.testing.expect(try workspace.exists("build/CACHEDIR.TAG"));
}

test "clean leaves a project whose cache directory is its root" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace: Workspace = try .init(gpa, io, &.{ .name = "clean-root", .suite = "cache" });
    defer workspace.deinit();

    _ = try workspace.write(&.{ .body = "cache_dir = \".\"\n", .name = "tigerstyle.toml" });
    _ = try workspace.write(&.{ .body = clean_body, .name = "sub/a.rs" });

    var checked = try run_inside(gpa, io, &workspace, "check", &.{});
    defer checked.deinit(gpa);

    try std.testing.expect(try workspace.exists("1/clean.bin"));

    var cleaned = try run_inside(gpa, io, &workspace, "clean", &.{});
    defer cleaned.deinit(gpa);

    try std.testing.expectEqualStrings("removed 1 cache directories\n", cleaned.stdout);
    try std.testing.expect(try workspace.exists("sub/a.rs"));
    try std.testing.expect(try workspace.exists("tigerstyle.toml"));
    try std.testing.expect(!try workspace.exists("1"));
}

fn run(
    gpa: std.mem.Allocator,
    io: std.Io,
    workspace: *const Workspace,
    arguments: []const []const u8,
) !cli.Output {
    assert(arguments.len <= cli.argument_count_max - 5);

    var command: cli.Command = try .init(gpa, io);
    defer command.deinit(gpa);

    try command.arguments_add(gpa, &.{ "lint", "--format", "concise" });
    try command.arguments_add(gpa, arguments);
    try command.argument(gpa, workspace.root);
    command.environment_remove("FORCE_COLOR");
    command.environment_remove("NO_COLOR");
    command.environment_remove("TIGERSTYLE_CACHE_DIR");
    command.environment_remove("TIGERSTYLE_NO_CACHE");

    return command.output(gpa, io);
}

fn run_discarded(
    gpa: std.mem.Allocator,
    io: std.Io,
    workspace: *const Workspace,
    arguments: []const []const u8,
) !void {
    assert(arguments.len <= cli.argument_count_max - 5);

    var output = try run(gpa, io, workspace, arguments);
    defer output.deinit(gpa);

    assert(output.stdout.len <= std.math.maxInt(u32));
}

fn shadow(
    io: std.Io,
    workspace: *Workspace,
    options: *const struct { body: []const u8, name: []const u8 },
) !void {
    assert(options.name.len > 0);

    const path = try workspace.path(options.name);
    const cwd = std.Io.Dir.cwd();
    const stamp = try cwd.statFile(io, path, .{ .follow_symlinks = true });

    try cwd.writeFile(io, .{ .sub_path = path, .data = options.body });

    const file = try cwd.openFile(io, path, .{ .mode = .write_only });
    defer file.close(io);

    try file.setTimestamps(io, .{
        .access_timestamp = .unchanged,
        .modify_timestamp = .{ .new = stamp.mtime },
    });
}

fn contains(options: *const struct { part: []const u8, text: []const u8 }) bool {
    assert(options.part.len > 0);

    return std.mem.find(u8, options.text, options.part) != null;
}

test "a clean file is recorded and skipped" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace = try workspace_new(gpa, io, "skip");
    defer workspace.deinit();

    try run_discarded(gpa, io, &workspace, &.{});
    try shadow(io, &workspace, &.{ .body = dirty_body, .name = "a.rs" });

    var cached = try run(gpa, io, &workspace, &.{});
    defer cached.deinit(gpa);

    try std.testing.expectEqualStrings("", cached.stdout);

    var uncached = try run(gpa, io, &workspace, &.{"--no-cache"});
    defer uncached.deinit(gpa);

    try std.testing.expect(contains(&.{ .part = "TS032", .text = uncached.stdout }));
}

test "the cache root carries a directory tag" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace = try workspace_new(gpa, io, "tag");
    defer workspace.deinit();

    try run_discarded(gpa, io, &workspace, &.{});

    const tag = try workspace.read(".tigerstyle_cache/CACHEDIR.TAG");

    if (!std.mem.startsWith(u8, tag, signature)) std.debug.print("{s}\n", .{tag});

    try std.testing.expect(std.mem.startsWith(u8, tag, signature));
    try std.testing.expect(try workspace.exists(".tigerstyle_cache/1/clean.bin"));
}

test "a settings change discards the cache" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace = try workspace_new(gpa, io, "settings");
    defer workspace.deinit();

    try run_discarded(gpa, io, &workspace, &.{});
    try shadow(io, &workspace, &.{ .body = dirty_body, .name = "a.rs" });

    var output = try run(gpa, io, &workspace, &.{ "--line-length-max", "88" });
    defer output.deinit(gpa);

    if (!contains(&.{
        .part = "TS032",
        .text = output.stdout,
    })) std.debug.print("{s}\n", .{output.stdout});

    try std.testing.expect(contains(&.{ .part = "TS032", .text = output.stdout }));
}

const late_cases = [_]struct {
    body: []const u8,
    late: []const u8,
    late_body: []const u8,
    name: []const u8,
    rule: []const u8,
}{
    .{
        .body = "from late import find\n\n\ndef use():\n    find(None)\n",
        .late = "late.py",
        .late_body = "def find(x):\n    return 1\n",
        .name = "case.py",
        .rule = "TS063",
    },
    .{
        .body = "const late = @import(\"late.zig\");\n\npub fn use() void {\n" ++
            "    late.find(null);\n}\n",
        .late = "late.zig",
        .late_body = "pub fn find(x: ?u32) void {\n    _ = x;\n}\n",
        .name = "case.zig",
        .rule = "TS063",
    },
    .{
        .body = "package p\n\nfunc first() {\n    second()\n}\n",
        .late = "late.go",
        .late_body = "package p\n\nfunc second() {\n    first()\n}\n",
        .name = "case.go",
        .rule = "TS001",
    },
    .{
        .body = "from late import second\n\n\ndef first():\n    second()\n",
        .late = "late.py",
        .late_body = "from case import first\n\n\ndef second():\n    first()\n",
        .name = "case.py",
        .rule = "TS001",
    },
    .{
        .body = "from late import queue\n\n\ndef use():\n    assert queue.append(1)\n",
        .late = "late.py",
        .late_body = "queue = []\n",
        .name = "case.py",
        .rule = "TS036",
    },
    .{
        .body = "def value():\n    return 1\n\n\ndef use():\n    value()\n",
        .late = "tests/data/__init__.py",
        .late_body = "",
        .name = "tests/data/case.py",
        .rule = "TS017",
    },
};

test "a file is linted again once the file it looked for appears" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    for (late_cases) |case| {
        var workspace: Workspace = try .init(gpa, io, &.{ .name = "late", .suite = "cache" });
        defer workspace.deinit();

        const arguments = [_][]const u8{ "--isolated", "--preview", "--select", case.rule };

        _ = try workspace.write(&.{ .body = case.body, .name = case.name });

        var missing = try run(gpa, io, &workspace, &arguments);
        defer missing.deinit(gpa);

        try std.testing.expect(!contains(&.{ .part = case.name, .text = missing.stdout }));

        _ = try workspace.write(&.{ .body = case.late_body, .name = case.late });

        var present = try run(gpa, io, &workspace, &arguments);
        defer present.deinit(gpa);

        try std.testing.expect(contains(&.{ .part = case.name, .text = present.stdout }));
    }
}

test "a corrupt cache is deleted and treated as empty" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace = try workspace_new(gpa, io, "corrupt");
    defer workspace.deinit();

    try run_discarded(gpa, io, &workspace, &.{});

    _ = try workspace.write(&.{
        .body = "not a cache at all",
        .name = ".tigerstyle_cache/1/clean.bin",
    });

    try shadow(io, &workspace, &.{ .body = dirty_body, .name = "a.rs" });

    var output = try run(gpa, io, &workspace, &.{});
    defer output.deinit(gpa);

    if (!contains(&.{
        .part = "TS032",
        .text = output.stdout,
    })) std.debug.print("{s}\n", .{output.stdout});

    try std.testing.expect(contains(&.{ .part = "TS032", .text = output.stdout }));
    try std.testing.expect(try workspace.exists(".tigerstyle_cache/1/clean.bin"));
}

test "every truncation of the cache is refused" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace = try workspace_new(gpa, io, "truncated");
    defer workspace.deinit();

    _ = try workspace.write(&.{ .body = dirty_body, .name = "b.rs" });

    var expected = try run(gpa, io, &workspace, &.{"--no-cache"});
    defer expected.deinit(gpa);

    if (!contains(&.{
        .part = "TS032",
        .text = expected.stdout,
    })) std.debug.print("{s}\n", .{expected.stdout});

    try std.testing.expect(contains(&.{ .part = "TS032", .text = expected.stdout }));
    try run_discarded(gpa, io, &workspace, &.{});

    const whole = try workspace.read(".tigerstyle_cache/1/clean.bin");

    if (whole.len <= 8) std.debug.print("the cache is {d} bytes\n", .{whole.len});

    try std.testing.expect(whole.len > 8);

    const lengths = [_]usize{
        0,                       1,                       4,             7,
        @divFloor(whole.len, 3), @divFloor(whole.len, 2), whole.len - 1,
    };

    for (lengths) |length| {
        try truncation_check(gpa, io, &workspace, &.{
            .expected = expected.stdout,
            .truncated = whole[0..length],
        });
    }
}

fn truncation_check(
    gpa: std.mem.Allocator,
    io: std.Io,
    workspace: *Workspace,
    options: *const struct { expected: []const u8, truncated: []const u8 },
) !void {
    assert(options.expected.len > 0);

    _ = try workspace.write(&.{
        .body = options.truncated,
        .name = ".tigerstyle_cache/1/clean.bin",
    });

    var output = try run(gpa, io, workspace, &.{});
    defer output.deinit(gpa);

    const broken = contains(&.{ .part = "panicked", .text = output.stderr });
    const tripped = contains(&.{ .part = "allocation guard tripped", .text = output.stderr });

    if (!std.mem.eql(u8, output.stdout, options.expected)) {
        std.debug.print("a cache truncated to {d} bytes changed the report\n", .{
            options.truncated.len,
        });
    }

    if (broken) {
        std.debug.print("a cache truncated to {d} bytes broke the run: {s}\n", .{
            options.truncated.len,
            output.stderr,
        });
    }

    if (tripped) {
        std.debug.print("a cache truncated to {d} bytes broke the run: {s}\n", .{
            options.truncated.len,
            output.stderr,
        });
    }

    if (output.code != 1) {
        std.debug.print("a cache truncated to {d} bytes exited oddly: {s}\n", .{
            options.truncated.len,
            output.stderr,
        });
    }

    try std.testing.expectEqualStrings(options.expected, output.stdout);
    try std.testing.expect(!broken);
    try std.testing.expect(!tripped);
    try std.testing.expectEqual(@as(?u8, 1), output.code);
    try std.testing.expect(try workspace.exists(".tigerstyle_cache/1/clean.bin"));
}

test "the cache directory relocates" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace = try workspace_new(gpa, io, "relocate");
    defer workspace.deinit();

    try run_discarded(gpa, io, &workspace, &.{ "--cache-dir", "elsewhere" });

    try std.testing.expect(try workspace.exists("elsewhere/1/clean.bin"));
    try std.testing.expect(!try workspace.exists(".tigerstyle_cache"));
}

test "an empty cache directory is the default" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace = try workspace_new(gpa, io, "empty");
    defer workspace.deinit();

    try run_discarded(gpa, io, &workspace, &.{ "--cache-dir", "" });

    try std.testing.expect(try workspace.exists(".tigerstyle_cache/1/clean.bin"));
}

test "an empty environment cache directory is the default" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace = try workspace_new(gpa, io, "empty-environment");
    defer workspace.deinit();

    var command = try command_bare(gpa, io, &workspace);
    defer command.deinit(gpa);

    try command.environment_set(&.{ .key = "TIGERSTYLE_CACHE_DIR", .value = "" });
    command.environment_remove("TIGERSTYLE_NO_CACHE");

    var output = try command.output(gpa, io);
    defer output.deinit(gpa);

    try std.testing.expect(try workspace.exists(".tigerstyle_cache/1/clean.bin"));
}

test "the environment relocates the cache" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace = try workspace_new(gpa, io, "environment");
    defer workspace.deinit();

    var command = try command_bare(gpa, io, &workspace);
    defer command.deinit(gpa);

    try command.environment_set(&.{
        .key = "TIGERSTYLE_CACHE_DIR",
        .value = "from-the-environment",
    });

    var output = try command.output(gpa, io);
    defer output.deinit(gpa);

    try std.testing.expect(try workspace.exists("from-the-environment/1/clean.bin"));
}

test "the environment turns the cache off" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace = try workspace_new(gpa, io, "off");
    defer workspace.deinit();

    var command = try command_bare(gpa, io, &workspace);
    defer command.deinit(gpa);

    try command.environment_set(&.{ .key = "TIGERSTYLE_NO_CACHE", .value = "1" });

    var output = try command.output(gpa, io);
    defer output.deinit(gpa);

    try std.testing.expect(!try workspace.exists(".tigerstyle_cache"));
}

test "a fixing run writes no cache" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace = try workspace_new(gpa, io, "fixing");
    defer workspace.deinit();

    try run_discarded(gpa, io, &workspace, &.{"--fix"});

    try std.testing.expect(!try workspace.exists(".tigerstyle_cache"));
}

test "a diff run writes no cache" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace = try workspace_new(gpa, io, "diffing");
    defer workspace.deinit();

    try run_discarded(gpa, io, &workspace, &.{"--diff"});

    try std.testing.expect(!try workspace.exists(".tigerstyle_cache"));
}

test "the clean command removes the directory" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace = try workspace_new(gpa, io, "clean");
    defer workspace.deinit();

    try run_discarded(gpa, io, &workspace, &.{});

    try std.testing.expect(try workspace.exists(".tigerstyle_cache"));

    var command: cli.Command = try .init(gpa, io);
    defer command.deinit(gpa);

    try command.arguments_add(gpa, &.{ "clean", workspace.root });

    var output = try command.output(gpa, io);
    defer output.deinit(gpa);

    if (!contains(&.{ .part = "removed 1", .text = output.stdout })) {
        std.debug.print("{s}{s}\n", .{ output.stdout, output.stderr });
    }

    try std.testing.expect(contains(&.{ .part = "removed 1", .text = output.stdout }));
    try std.testing.expect(!try workspace.exists(".tigerstyle_cache"));
}

test "a cached run holds the frozen heap" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace = try workspace_new(gpa, io, "frozen");
    defer workspace.deinit();

    try run_discarded(gpa, io, &workspace, &.{});

    var output = try run(gpa, io, &workspace, &.{"--verbose"});
    defer output.deinit(gpa);

    const tripped = contains(&.{ .part = "allocation guard tripped", .text = output.stderr });
    const frozen = contains(&.{ .part = "frozen: ", .text = output.stderr });

    if (tripped) std.debug.print("{s}\n", .{output.stderr});
    if (!frozen) std.debug.print("{s}\n", .{output.stderr});

    try std.testing.expect(!tripped);
    try std.testing.expect(frozen);
}

test "a stdin run writes no cache" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace = try workspace_new(gpa, io, "stdin");
    defer workspace.deinit();

    var command: cli.Command = try .init(gpa, io);
    defer command.deinit(gpa);

    try command.arguments_add(gpa, &.{ "lint", "--language", "rust", "-" });
    command.directory_set(workspace.root);

    var output = try command.output(gpa, io);
    defer output.deinit(gpa);

    try std.testing.expect(!try workspace.exists(".tigerstyle_cache"));
}

test "clean removes caches from config root and cache_dir" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace: Workspace = try .init(gpa, io, &.{ .name = "clean-config", .suite = "cache" });
    defer workspace.deinit();

    _ = try workspace.write(&.{
        .body = "cache_dir = \"custom_cache\"\nextend_select = [\"TS032\"]\n",
        .name = "tigerstyle.toml",
    });

    _ = try workspace.write(&.{ .body = clean_body, .name = "sub/a.rs" });

    const sub = try workspace.path("sub");
    var check_command: cli.Command = try .init(gpa, io);
    defer check_command.deinit(gpa);

    check_command.environment_remove("TIGERSTYLE_CACHE_DIR");
    check_command.environment_remove("TIGERSTYLE_NO_CACHE");
    try check_command.arguments_add(gpa, &.{ "check", "a.rs" });
    check_command.directory_set(sub);

    var check_out = try check_command.output(gpa, io);
    defer check_out.deinit(gpa);

    try std.testing.expect(try workspace.exists("custom_cache/1/clean.bin"));

    var clean_sub: cli.Command = try .init(gpa, io);
    defer clean_sub.deinit(gpa);

    clean_sub.environment_remove("TIGERSTYLE_CACHE_DIR");
    try clean_sub.arguments_add(gpa, &.{"clean"});
    clean_sub.directory_set(sub);

    var sub_out = try clean_sub.output(gpa, io);
    defer sub_out.deinit(gpa);

    try std.testing.expect(contains(&.{ .part = "removed 1", .text = sub_out.stdout }));
    try std.testing.expect(!try workspace.exists("custom_cache"));
}

test "clean honours TIGERSTYLE_CACHE_DIR and deduplicates shared roots" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace: Workspace = try .init(gpa, io, &.{ .name = "clean-env", .suite = "cache" });
    defer workspace.deinit();

    _ = try workspace.write(&.{
        .body = "extend_select = [\"TS032\"]\n",
        .name = "tigerstyle.toml",
    });

    _ = try workspace.write(&.{ .body = clean_body, .name = "sub1/a.rs" });
    _ = try workspace.write(&.{ .body = clean_body, .name = "sub2/b.rs" });

    var environment_check: cli.Command = try .init(gpa, io);
    defer environment_check.deinit(gpa);

    try environment_check.environment_set(&.{
        .key = "TIGERSTYLE_CACHE_DIR",
        .value = "env_cache",
    });

    environment_check.environment_remove("TIGERSTYLE_NO_CACHE");
    try environment_check.arguments_add(gpa, &.{ "check", workspace.root });

    var environment_check_out = try environment_check.output(gpa, io);
    defer environment_check_out.deinit(gpa);

    try std.testing.expect(try workspace.exists("env_cache/1/clean.bin"));

    var environment_clean: cli.Command = try .init(gpa, io);
    defer environment_clean.deinit(gpa);

    try environment_clean.environment_set(&.{
        .key = "TIGERSTYLE_CACHE_DIR",
        .value = "env_cache",
    });

    const sub1 = try workspace.path("sub1");
    const sub2 = try workspace.path("sub2");

    try environment_clean.arguments_add(gpa, &.{ "clean", sub1, sub2 });

    var environment_clean_out = try environment_clean.output(gpa, io);
    defer environment_clean_out.deinit(gpa);

    try std.testing.expect(
        contains(&.{ .part = "removed 1", .text = environment_clean_out.stdout }),
    );

    try std.testing.expectEqualStrings("", environment_clean_out.stderr);
    try std.testing.expect(!try workspace.exists("env_cache"));
}

fn run_inside(
    gpa: std.mem.Allocator,
    io: std.Io,
    workspace: *const Workspace,
    subcommand: []const u8,
    arguments: []const []const u8,
) !cli.Output {
    assert(arguments.len <= cli.argument_count_max - 2);
    assert(subcommand.len > 0);

    var command: cli.Command = try .init(gpa, io);
    defer command.deinit(gpa);

    try command.argument(gpa, subcommand);
    try command.arguments_add(gpa, arguments);
    if (std.mem.eql(u8, subcommand, "check")) try command.argument(gpa, "sub/a.rs");

    command.environment_remove("TIGERSTYLE_CACHE_DIR");
    command.environment_remove("TIGERSTYLE_NO_CACHE");
    command.directory_set(workspace.root);

    return command.output(gpa, io);
}
