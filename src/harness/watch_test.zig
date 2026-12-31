const std = @import("std");
const assert = std.debug.assert;
const cli = @import("cli.zig");
const Workspace = @import("workspace.zig");

const Edit = struct {
    awaited: []const u8,
    body: []const u8,
    name: []const u8,
};

const camel_body = "fn helper() {\n    let maxValue = 1;\n}\n";
const deadline_milliseconds = 30_000;
const edit_delay_milliseconds = 50;
const oversized_bytes = 2 << 20;
const settle_milliseconds = 600;

fn watched(
    gpa: std.mem.Allocator,
    io: std.Io,
    workspace: *Workspace,
    edit: *const Edit,
) !cli.Output {
    assert(edit.name.len > 0);

    return watched_as(gpa, io, workspace, "concise", edit);
}

fn watched_as(
    gpa: std.mem.Allocator,
    io: std.Io,
    workspace: *Workspace,
    format: []const u8,
    edit: *const Edit,
) !cli.Output {
    assert(format.len > 0);
    assert(edit.name.len > 0);

    var command: cli.Command = try .init(gpa, io);
    defer command.deinit(gpa);

    try command.arguments_add(gpa, &.{ "lint", "--watch", "--format", format, workspace.root });
    command.environment_remove("FORCE_COLOR");
    command.environment_remove("NO_COLOR");

    var running = try command.spawn(io);
    errdefer running.kill(io);

    try io.sleep(.fromMilliseconds(settle_milliseconds), .awake);
    try io.sleep(.fromMilliseconds(edit_delay_milliseconds), .awake);
    _ = try workspace.write(&.{ .body = edit.body, .name = edit.name });

    return running.stop_after(gpa, io, &.{
        .deadline_milliseconds = deadline_milliseconds,
        .part = edit.awaited,
        .settle_milliseconds = settle_milliseconds,
    });
}

fn contains(options: *const struct { part: []const u8, text: []const u8 }) bool {
    assert(options.part.len > 0);

    return std.mem.find(u8, options.text, options.part) != null;
}

fn expect_guarded(output: *const cli.Output) !void {
    const tripped = contains(&.{ .part = "allocation guard tripped", .text = output.stderr });

    if (tripped) std.debug.print("{s}\n", .{output.stderr});

    try std.testing.expect(!tripped);
}

fn expect_found(output: *const cli.Output, part: []const u8) !void {
    assert(part.len > 0);

    const found = contains(&.{ .part = part, .text = output.stdout });

    if (!found) std.debug.print("{s}\n", .{output.stdout});

    try std.testing.expect(found);
}

test "a file the sweep cannot read is counted in the tally" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace: Workspace = try .init(gpa, io, &.{ .name = "failed", .suite = "watch" });
    defer workspace.deinit();

    const oversized = try gpa.alloc(u8, oversized_bytes);
    defer gpa.free(oversized);

    const head = "fn a() {}\n";

    @memcpy(oversized[0..head.len], head);
    @memset(oversized[head.len..], 'x');

    _ = try workspace.write(&.{ .body = camel_body, .name = "a.rs" });
    _ = try workspace.write(&.{ .body = oversized, .name = "big.rs" });

    var output = try watched_as(gpa, io, &workspace, "json", &.{
        .awaited = "[]",
        .body = camel_body,
        .name = "a.rs",
    });

    defer output.deinit(gpa);

    const named = contains(&.{ .part = "error: cannot read ", .text = output.stderr });

    if (!named) std.debug.print("{s}\n", .{output.stderr});

    try expect_guarded(&output);
    try std.testing.expect(named);
    try expect_found(&output, "[]");
}

test "an edited configuration reaches the next sweep" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace: Workspace = try .init(gpa, io, &.{ .name = "reconfigure", .suite = "watch" });
    defer workspace.deinit();

    _ = try workspace.write(&.{ .body = camel_body, .name = "a.rs" });
    _ = try workspace.write(&.{ .body = "ignore = [\"TS032\"]\n", .name = "tigerstyle.toml" });

    var output = try watched(gpa, io, &workspace, &.{
        .awaited = "TS032",
        .body = "extend_select = [\"TS032\"]\n",
        .name = "tigerstyle.toml",
    });

    defer output.deinit(gpa);

    try expect_guarded(&output);
    try expect_found(&output, "TS032");
}

test "an edited configuration that stops reading is reported" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace: Workspace = try .init(gpa, io, &.{ .name = "unreadable", .suite = "watch" });
    defer workspace.deinit();

    _ = try workspace.write(&.{ .body = camel_body, .name = "a.rs" });

    _ = try workspace.write(&.{
        .body = "extend_select = [\"TS032\"]\n",
        .name = "tigerstyle.toml",
    });

    const complaint = "tigerstyle.toml:1: the key is not a tigerstyle-lsp option";

    var output = try watched(gpa, io, &workspace, &.{
        .awaited = complaint,
        .body = "nonsense = 1\n",
        .name = "tigerstyle.toml",
    });

    defer output.deinit(gpa);

    const reported = contains(&.{ .part = complaint, .text = output.stderr });

    if (!reported) std.debug.print("{s}\n", .{output.stderr});

    try expect_guarded(&output);
    try std.testing.expect(reported);
}

test "a nested configuration that stops the next scan is reported" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace: Workspace = try .init(gpa, io, &.{ .name = "stopped", .suite = "watch" });
    defer workspace.deinit();

    _ = try workspace.write(&.{ .body = camel_body, .name = "a.rs" });
    _ = try workspace.write(&.{ .body = camel_body, .name = "sub/b.rs" });
    _ = try workspace.write(&.{ .body = "line_length_max = 100\n", .name = "sub/tigerstyle.toml" });

    const complaint = "the scan stopped at a configuration that could not be loaded";

    var output = try watched(gpa, io, &workspace, &.{
        .awaited = complaint,
        .body = "required_version = \">=99.0.0\"\n",
        .name = "sub/tigerstyle.toml",
    });

    defer output.deinit(gpa);

    const reported = contains(&.{ .part = complaint, .text = output.stderr });

    if (!reported) std.debug.print("{s}\n", .{output.stderr});

    try expect_guarded(&output);
    try std.testing.expect(reported);
}

test "an edited source file reaches the next sweep" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace: Workspace = try .init(gpa, io, &.{ .name = "resweep", .suite = "watch" });
    defer workspace.deinit();

    _ = try workspace.write(&.{ .body = "fn helper() {\n    let value = 1;\n}\n", .name = "a.rs" });

    _ = try workspace.write(&.{
        .body = "extend_select = [\"TS032\"]\n",
        .name = "tigerstyle.toml",
    });

    var output = try watched(gpa, io, &workspace, &.{
        .awaited = "TS032",
        .body = camel_body,
        .name = "a.rs",
    });

    defer output.deinit(gpa);

    try expect_guarded(&output);
    try expect_found(&output, "TS032");
}

test "an extended configuration is watched too" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace: Workspace = try .init(gpa, io, &.{ .name = "extended", .suite = "watch" });
    defer workspace.deinit();

    _ = try workspace.write(&.{ .body = camel_body, .name = "a.rs" });
    _ = try workspace.write(&.{ .body = "ignore = [\"TS032\"]\n", .name = "base.toml" });

    _ = try workspace.write(&.{
        .body = "extend = \"base.toml\"\nextend_select = [\"TS032\"]\n",
        .name = "tigerstyle.toml",
    });

    var output = try watched(gpa, io, &workspace, &.{
        .awaited = "TS032",
        .body = "line_length_max = 100\n",
        .name = "base.toml",
    });

    defer output.deinit(gpa);

    try expect_guarded(&output);
    try expect_found(&output, "TS032");
}

test "a baseline resets between watch sweeps so baselined findings stay suppressed" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace: Workspace = try .init(gpa, io, &.{ .name = "watch-base", .suite = "watch" });
    defer workspace.deinit();

    const baseline = try workspace.path("base.txt");

    _ = try workspace.write(&.{ .body = camel_body, .name = "a.rs" });

    var write_command: cli.Command = try .init(gpa, io);
    defer write_command.deinit(gpa);

    try write_command.arguments_add(gpa, &.{
        "check",
        "--isolated",
        "--select",
        "TS032",
        "--write-baseline",
        baseline,
        workspace.root,
    });

    var written = try write_command.output(gpa, io);
    defer written.deinit(gpa);

    try std.testing.expectEqual(@as(?u8, 0), written.code);

    var command: cli.Command = try .init(gpa, io);
    defer command.deinit(gpa);

    try command.arguments_add(gpa, &.{
        "check",
        "--isolated",
        "--watch",
        "--format",
        "concise",
        "--select",
        "TS032",
        "--baseline",
        baseline,
        workspace.root,
    });

    command.environment_remove("FORCE_COLOR");
    command.environment_remove("NO_COLOR");

    var running = try command.spawn(io);
    errdefer running.kill(io);

    try io.sleep(.fromMilliseconds(settle_milliseconds), .awake);
    try io.sleep(.fromMilliseconds(edit_delay_milliseconds), .awake);
    _ = try workspace.write(&.{ .body = camel_body, .name = "a.rs" });
    try io.sleep(.fromMilliseconds(settle_milliseconds), .awake);

    var output = try running.stop(gpa, io);
    defer output.deinit(gpa);

    try expect_guarded(&output);
    try std.testing.expect(!contains(&.{ .part = "TS032", .text = output.stdout }));
}

test "watch picks up newly created source files without allocating" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace: Workspace = try .init(gpa, io, &.{ .name = "watch-created", .suite = "watch" });
    defer workspace.deinit();

    _ = try workspace.write(&.{ .body = "x = 1\n", .name = "a.py" });

    var command: cli.Command = try .init(gpa, io);
    defer command.deinit(gpa);

    try command.arguments_add(gpa, &.{
        "check",
        "--isolated",
        "--watch",
        "--format",
        "concise",
        workspace.root,
    });

    command.environment_remove("FORCE_COLOR");
    command.environment_remove("NO_COLOR");

    var running = try command.spawn(io);
    errdefer running.kill(io);

    try io.sleep(.fromMilliseconds(settle_milliseconds), .awake);
    try io.sleep(.fromMilliseconds(edit_delay_milliseconds), .awake);
    _ = try workspace.write(&.{ .body = "h = lambda v: v\n", .name = "b.py" });

    var output = try running.stop_after(gpa, io, &.{
        .deadline_milliseconds = deadline_milliseconds,
        .part = "b.py",
        .settle_milliseconds = settle_milliseconds,
    });

    defer output.deinit(gpa);

    try expect_guarded(&output);
    try expect_found(&output, "b.py");
    try expect_found(&output, "TS015");
}

test "watch discovers a newly created nested config and handles file deletions" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace: Workspace = try .init(gpa, io, &.{ .name = "watch-nested", .suite = "watch" });
    defer workspace.deinit();

    _ = try workspace.write(&.{ .body = "line_length_max = 100\n", .name = "tigerstyle.toml" });
    _ = try workspace.write(&.{ .body = camel_body, .name = "sub/b.rs" });

    const deleted = try workspace.write(&.{ .body = "x = 1\n", .name = "temp.py" });
    var command: cli.Command = try .init(gpa, io);
    defer command.deinit(gpa);

    try command.arguments_add(gpa, &.{
        "check",
        "--watch",
        "--format",
        "concise",
        workspace.root,
    });

    command.environment_remove("FORCE_COLOR");
    command.environment_remove("NO_COLOR");

    var running = try command.spawn(io);
    errdefer running.kill(io);

    try io.sleep(.fromMilliseconds(settle_milliseconds), .awake);
    try io.sleep(.fromMilliseconds(edit_delay_milliseconds), .awake);

    _ = try workspace.write(&.{
        .body = "extend_select = [\"TS032\"]\n",
        .name = "sub/tigerstyle.toml",
    });

    try std.Io.Dir.cwd().deleteFile(io, deleted);

    var output = try running.stop_after(gpa, io, &.{
        .deadline_milliseconds = deadline_milliseconds,
        .part = "TS032",
        .settle_milliseconds = settle_milliseconds,
    });

    defer output.deinit(gpa);

    try expect_guarded(&output);
    try expect_found(&output, "TS032");
    try std.testing.expect(!contains(&.{ .part = "cannot read", .text = output.stderr }));
}

test "watch writes no screen-clear escape when stdout is piped" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace: Workspace = try .init(gpa, io, &.{ .name = "watch-no-tty", .suite = "watch" });
    defer workspace.deinit();

    _ = try workspace.write(&.{ .body = "x = 1\n", .name = "a.py" });

    var command: cli.Command = try .init(gpa, io);
    defer command.deinit(gpa);

    try command.arguments_add(gpa, &.{
        "check",
        "--isolated",
        "--watch",
        "--color",
        "never",
        "--format",
        "json",
        workspace.root,
    });

    try command.environment_set(&.{ .key = "NO_COLOR", .value = "1" });
    command.environment_remove("FORCE_COLOR");

    var running = try command.spawn(io);
    errdefer running.kill(io);

    try io.sleep(.fromMilliseconds(settle_milliseconds), .awake);
    try io.sleep(.fromMilliseconds(edit_delay_milliseconds), .awake);
    _ = try workspace.write(&.{ .body = "g = lambda v: v\n", .name = "a.py" });

    var output = try running.stop_after(gpa, io, &.{
        .deadline_milliseconds = deadline_milliseconds,
        .part = "[",
        .settle_milliseconds = settle_milliseconds,
    });

    defer output.deinit(gpa);

    try expect_guarded(&output);
    try std.testing.expect(std.mem.find(u8, output.stdout, "\x1b[2J") == null);
    try std.testing.expect(std.mem.find(u8, output.stdout, "\x1b[H") == null);
    try std.testing.expect(std.mem.startsWith(u8, output.stdout, "["));
}
