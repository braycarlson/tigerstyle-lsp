const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const Diagnostic = scylla.Diagnostics.Diagnostic;
const Document = @import("../linter.zig").Document;
const FileID = scylla.FileID;
const Fixes = scylla.Fixes;
const Format = scylla.report.Format;
const Report = scylla.Report;
const Rules = @import("../rules.zig");
const Terminal = scylla.Terminal;
const log = scylla.log;

diff: scylla.Diff,
format: Format,
quiet: bool,
report: Report,
terminal: Terminal,

const Reporter = @This();
pub const Error = std.mem.Allocator.Error || error{OutputOpenFailed};

pub const Capacity = struct {
    line_count_max: u32,
    output_bytes_max: u32,
    report_bytes_max: u32,
};

pub const Options = struct {
    colored: bool,
    format: Format,
    output_file: ?[]const u8,
    quiet: bool,
    silent: bool,
    stderr: bool,
    unsafe_fixes: bool = false,
};

pub const FileRows = struct {
    document: Document.View,
    fixes: *const Fixes,
    rules: *const Rules,
    selected: []const u32,

    comptime {
        assert(@TypeOf(edit) == fn (*const FileRows, Report.ItemSlot) Report.Row.Edit);
        assert(@TypeOf(related) == fn (*const FileRows, Report.ItemSlot) Report.Row.Related);
    }

    fn diagnostic(rows: *const FileRows, index: u32) *const Diagnostic {
        assert(index < rows.selected.len);

        const at = rows.selected[index];
        const held = rows.document.state.diagnostics.slice();

        assert(at < held.len);

        return &held[at];
    }

    fn fix_of(rows: *const FileRows, index: u32) ?Fixes.Fix {
        assert(index < rows.selected.len);

        return rows.fixes.fix_of(rows.diagnostic(index));
    }

    pub fn count(rows: *const FileRows) u32 {
        assert(rows.selected.len <= rows.document.state.diagnostics.slice().len);

        return @intCast(rows.selected.len);
    }

    pub fn edit(rows: *const FileRows, slot: Report.ItemSlot) Report.Row.Edit {
        assert(slot.index < rows.selected.len);

        const held = rows.fix_of(slot.index).?;
        const edits = rows.fixes.edits_of(&held);

        assert(slot.at < edits.len);

        return .{
            .replacement = rows.fixes.replacement_of(&edits[slot.at]),
            .span = edits[slot.at].span,
        };
    }

    pub fn edit_count(rows: *const FileRows, index: u32) u32 {
        assert(index < rows.selected.len);

        const held = rows.fix_of(index) orelse return 0;

        return held.edit_count;
    }

    pub fn related(rows: *const FileRows, slot: Report.ItemSlot) Report.Row.Related {
        assert(slot.index < rows.selected.len);

        const diagnostics = &rows.document.state.diagnostics;
        const held = diagnostics.related_of(rows.diagnostic(slot.index));

        assert(slot.at < held.len);

        return .{
            .file = FileID.of(0),
            .message = diagnostics.related_message_of(&held[slot.at]),
            .span = held[slot.at].span,
        };
    }

    pub fn related_count(rows: *const FileRows, index: u32) u32 {
        assert(index < rows.selected.len);

        return rows.diagnostic(index).related_count;
    }

    pub fn row(rows: *const FileRows, index: u32) Report.Row {
        assert(index < rows.selected.len);

        const held = rows.diagnostic(index);
        const fix = rows.fix_of(index);
        const rule_found = rows.rules.of(held);

        return .{
            .code = held.code,
            .file = FileID.of(0),
            .fix = if (fix) |found| .{
                .applicability = found.applicability,
                .title = rows.fixes.title_of(&found),
            } else null,
            .message = rows.document.state.diagnostics.message_of(held),
            .rule = if (rule_found) |found| found.name else "",
            .severity = held.severity,
            .span = held.span,
        };
    }

    pub fn text(rows: *const FileRows, file_id: FileID) Report.Text {
        assert(file_id.index() == 0);

        return .{
            .lines = rows.document.file.lines_index(),
            .path = rows.document.file.uri(),
            .source = rows.document.file.text_bytes(),
        };
    }
};

const note_bytes_max: u32 = 1 << 10;

const tool: Report.Tool = .{
    .information_uri = "https://github.com/braycarlson/tigerstyle-lsp",
    .name = "tigerstyle-lsp",
    .rule_uri_prefix = "https://github.com/braycarlson/tigerstyle-lsp/blob/main/docs/rules/",
    .rule_uri_suffix = ".md",
    .version = @import("../config.zig").options.version,
};

pub fn init(
    gpa: std.mem.Allocator,
    io: std.Io,
    capacity: *const Capacity,
    options: *const Options,
) Error!Reporter {
    assert(capacity.output_bytes_max > 0);
    assert(capacity.report_bytes_max >= capacity.output_bytes_max);

    const target: Terminal.Target = if (options.stderr)
        .{ .stderr = io }
    else
        try target_of(io, options.output_file);

    var terminal: Terminal = try .init(gpa, &.{
        .buffer_bytes_max = capacity.output_bytes_max,
        .colored = options.colored,
        .target = target,
    });

    errdefer terminal.deinit(gpa);

    if (options.silent) terminal.silence();

    var diff: scylla.Diff = try .init(gpa, capacity.line_count_max);
    errdefer diff.deinit(gpa);

    const held: Report = try .init(
        gpa,
        .{
            .body_bytes_max = capacity.report_bytes_max,
            .line_count_max = capacity.line_count_max,
        },
        &.{
            .format = options.format,
            .tool = tool,
            .unsafe_fixes = options.unsafe_fixes,
        },
    );

    return .{
        .diff = diff,
        .format = options.format,
        .quiet = options.quiet,
        .report = held,
        .terminal = terminal,
    };
}

pub fn deinit(reporter: *Reporter, gpa: std.mem.Allocator) void {
    assert(reporter.terminal.capacity() > 0);

    reporter.diff.deinit(gpa);
    reporter.report.deinit(gpa);
    reporter.terminal.deinit(gpa);
    reporter.* = undefined;
}

pub fn begin(reporter: *Reporter) void {
    reporter.report.begin(&reporter.terminal);

    assert(reporter.report.streamed_count() == 0);
}

pub fn bytes(reporter: *Reporter, text: []const u8) void {
    assert(std.unicode.utf8ValidateSlice(text));

    reporter.terminal.push(text);
}

pub fn diff_write(
    reporter: *Reporter,
    options: *const struct { after: []const u8, before: []const u8, path: []const u8 },
) void {
    assert(options.path.len > 0);

    const texts: scylla.Diff.Texts = .{ .after = options.after, .before = options.before };
    const terminal = &reporter.terminal;

    reporter.diff.write_unified(terminal, options.path, &texts, .{
        .exact = true,
    }) catch |err| switch (err) {
        error.LinesExhausted => log.line("{s} has more lines than the diff reads", .{options.path}),
    };
}

pub fn end(reporter: *Reporter, rules: *const Rules) void {
    reporter.report.end(&reporter.terminal, &rules.registry);

    if (reporter.report.is_truncated()) {
        log.line("the report outgrew the report buffer; it is written short", .{});
    }

    reporter.flush();
}

pub fn error_note(
    reporter: *const Reporter,
    io: std.Io,
    options: *const struct { path: []const u8, reason: []const u8 },
) void {
    assert(options.reason.len > 0);

    if (reporter.terminal.is_silent()) return;

    note(io, "error: cannot read {s}: {s}", .{ options.path, options.reason });
}

pub fn file(reporter: *Reporter, rows: *const FileRows) void {
    reporter.report.render_file(FileRows, &reporter.terminal, rows);
}

pub fn flush(reporter: *Reporter) void {
    reporter.terminal.flush();

    if (reporter.terminal.is_failed()) {
        log.line("the report could not be written in full; the rest is dropped", .{});
    }
}

pub fn is_failed(reporter: *const Reporter) bool {
    return reporter.terminal.is_failed();
}

pub fn line(reporter: *Reporter, comptime format: []const u8, arguments: anytype) void {
    comptime assert(format.len > 0);

    reporter.terminal.push_line(format, arguments);
}

pub fn statistics_json(reporter: *Reporter, counted: []const Report.Count) void {
    assert(reporter.format == .json);
    assert(counted.len <= scylla.limits.report_tally_rows_max);

    reporter.report.tally_fill(counted);

    const written = reporter.report.statistics(&reporter.terminal);

    assert(written);
}

pub fn trailer(
    reporter: *const Reporter,
    io: std.Io,
    options: struct { fixable: u32, hidden: u32 },
) void {
    if (!reporter.format.colors()) return;
    if (reporter.quiet) return;
    if (reporter.terminal.is_silent()) return;

    const partly_hidden = options.fixable > 0 and options.hidden > 0;

    if (partly_hidden) {
        const noun = if (options.hidden == 1) "fix" else "fixes";

        note(
            io,
            "[*] {d} fixable with the `--fix` option ({d} hidden {s} can be enabled with the " ++
                "`--unsafe-fixes` option).",
            .{ options.fixable, options.hidden, noun },
        );

        return;
    }

    if (options.fixable > 0) {
        note(io, "[*] {d} fixable with the `--fix` option.", .{options.fixable});

        return;
    }

    if (options.hidden > 0) {
        const noun = if (options.hidden == 1) "fix" else "fixes";

        note(io, "{d} unsafe {s} available with `--fix --unsafe-fixes`.", .{
            options.hidden,
            noun,
        });
    }
}

pub fn target_of(io: std.Io, output_file: ?[]const u8) error{OutputOpenFailed}!Terminal.Target {
    if (output_file) |named| assert(named.len > 0);

    const path = output_file orelse return .{ .stdout = io };

    assert(path.len > 0);

    if (std.Io.Dir.path.dirname(path)) |parent| {
        if (parent.len > 0) {
            if (!std.mem.eql(u8, parent, ".")) {
                scylla.path.create_directories(io, parent) catch |err| {
                    output_open_failed_log(path, err);

                    return error.OutputOpenFailed;
                };
            }
        }
    }

    const created = scylla.path.create(io, path) catch |err| {
        output_open_failed_log(path, err);

        return error.OutputOpenFailed;
    };

    return .{ .file = .{ .handle = created, .io = io } };
}

fn output_open_failed_log(path: []const u8, err: scylla.path.SystemError) void {
    assert(path.len > 0);

    const shown = scylla.scan.utf8_or(&.{ .bytes = path, .fallback = "<path>" });
    const reason = scylla.path.error_text(err, scylla.path.platform_native) orelse @errorName(err);

    assert(reason.len > 0);

    log.line("error: cannot create output file {s}: {s}", .{ shown, reason });
}

fn note(io: std.Io, comptime format: []const u8, arguments: anytype) void {
    comptime assert(format.len > 0);

    var buffer: [note_bytes_max]u8 = undefined;

    const text = std.mem.print(&buffer, format ++ "\n", arguments) catch |err| switch (err) {
        error.NoSpaceLeft => {
            log.line("a note outgrew its buffer", .{});

            return;
        },
    };

    std.Io.File.stderr().writeStreamingAll(io, text) catch |err| switch (err) {
        error.AccessDenied,
        error.BrokenPipe,
        error.Canceled,
        error.DeviceBusy,
        error.DiskQuota,
        error.FileBusy,
        error.FileTooBig,
        error.InputOutput,
        error.LockViolation,
        error.NoDevice,
        error.NoSpaceLeft,
        error.NotOpenForWriting,
        error.PermissionDenied,
        error.SystemResources,
        error.Unexpected,
        error.WouldBlock,
        => return,
    };
}

test "only the human formats color" {
    try std.testing.expect(Format.full.colors());
    try std.testing.expect(Format.concise.colors());
    try std.testing.expect(Format.grouped.colors());
    try std.testing.expect(!Format.json.colors());
}

test "reporter forwards unsafe_fixes so the fix marker matches what --fix applies" {
    const gpa = std.testing.allocator;
    const Limits = @import("../limits.zig");
    var rules: Rules = try .init(gpa);
    defer rules.deinit(gpa);

    var document: Document = try .init(gpa, &Limits.default.document());
    defer document.deinit(gpa);

    try document.file.uri_set("sample.py");
    try document.file.text_replace("def f():\n    badName = 1\n");

    var fixes: Fixes = try .init(gpa, .{
        .edit_count_max = 8,
        .fix_count_max = 8,
        .text_bytes_max = 256,
    });

    defer fixes.deinit(gpa);

    fixes.open("rename", .unsafe, null);
    try fixes.edit(.{ .length = 7, .offset = 13 }, "bad_name");

    const unsafe_fix = fixes.close().?;

    try document.state.diagnostics.push(&.{
        .code = "TS032",
        .fix = unsafe_fix,
        .message = .{ .static = "the name carries uppercase letters" },
        .related_count = 0,
        .related_start = 0,
        .rule = rules.registry.index_of("TS032"),
        .severity = .warning,
        .span = .{ .length = 7, .offset = 13 },
    });

    const selected = [_]u32{0};
    var temporary = std.testing.tmpDir(.{ .iterate = false });
    defer temporary.cleanup();

    const safe_path = try std.Io.Dir.path.join(gpa, &.{
        std.testing.TmpDir.parent_dir_path,
        &temporary.sub_path,
        "safe.txt",
    });

    defer gpa.free(safe_path);

    const unsafe_path = try std.Io.Dir.path.join(gpa, &.{
        std.testing.TmpDir.parent_dir_path,
        &temporary.sub_path,
        "unsafe.txt",
    });

    defer gpa.free(unsafe_path);

    const io = std.testing.io;

    var safe_reporter: Reporter = try .init(gpa, io, &Limits.default.reporter(), &.{
        .colored = false,
        .format = .concise,
        .output_file = safe_path,
        .quiet = true,
        .silent = false,
        .stderr = false,
        .unsafe_fixes = false,
    });

    defer safe_reporter.deinit(gpa);

    safe_reporter.begin();

    const rows: FileRows = .{
        .document = document.view(),
        .fixes = &fixes,
        .rules = &rules,
        .selected = &selected,
    };

    safe_reporter.file(&rows);
    safe_reporter.end(&rules);

    var unsafe_reporter: Reporter = try .init(gpa, io, &Limits.default.reporter(), &.{
        .colored = false,
        .format = .concise,
        .output_file = unsafe_path,
        .quiet = true,
        .silent = false,
        .stderr = false,
        .unsafe_fixes = true,
    });

    defer unsafe_reporter.deinit(gpa);

    unsafe_reporter.begin();
    unsafe_reporter.file(&rows);
    unsafe_reporter.end(&rules);

    const safe_text = try temporary.dir.readFileAlloc(io, "safe.txt", gpa, .limited(4096));
    defer gpa.free(safe_text);

    const unsafe_text = try temporary.dir.readFileAlloc(io, "unsafe.txt", gpa, .limited(4096));
    defer gpa.free(unsafe_text);

    try std.testing.expect(std.mem.find(u8, safe_text, "[*]") == null);
    try std.testing.expect(std.mem.find(u8, unsafe_text, "[*]") != null);
}

test "reporter creates missing parent directories and fails on uncreatable paths" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const Limits = @import("../limits.zig");
    var temporary = std.testing.tmpDir(.{ .iterate = false });
    defer temporary.cleanup();

    const nested_path = try std.Io.Dir.path.join(gpa, &.{
        std.testing.TmpDir.parent_dir_path,
        &temporary.sub_path,
        "deep/nested/report.txt",
    });

    defer gpa.free(nested_path);

    var reporter: Reporter = try .init(gpa, io, &Limits.default.reporter(), &.{
        .colored = false,
        .format = .concise,
        .output_file = nested_path,
        .quiet = true,
        .silent = false,
        .stderr = false,
    });

    defer reporter.deinit(gpa);

    reporter.line("ok", .{});
    reporter.flush();

    const written = try temporary.dir.readFileAlloc(
        io,
        "deep/nested/report.txt",
        gpa,
        .limited(1024),
    );

    defer gpa.free(written);

    try std.testing.expectEqualStrings("ok\n", written);

    const directory_path = try std.Io.Dir.path.join(gpa, &.{
        std.testing.TmpDir.parent_dir_path,
        &temporary.sub_path,
        "deep",
    });

    defer gpa.free(directory_path);

    const failed = Reporter.init(gpa, io, &Limits.default.reporter(), &.{
        .colored = false,
        .format = .concise,
        .output_file = directory_path,
        .quiet = true,
        .silent = false,
        .stderr = false,
    });

    try std.testing.expectError(error.OutputOpenFailed, failed);
}

test "diff_write emits hunks for line ending changes and missing final newlines" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const Limits = @import("../limits.zig");
    var temporary = std.testing.tmpDir(.{ .iterate = false });
    defer temporary.cleanup();

    const crlf_out = try std.Io.Dir.path.join(gpa, &.{
        std.testing.TmpDir.parent_dir_path,
        &temporary.sub_path,
        "crlf.diff",
    });

    defer gpa.free(crlf_out);

    var crlf_reporter: Reporter = try .init(gpa, io, &Limits.default.reporter(), &.{
        .colored = false,
        .format = .concise,
        .output_file = crlf_out,
        .quiet = true,
        .silent = false,
        .stderr = false,
    });

    defer crlf_reporter.deinit(gpa);

    crlf_reporter.diff_write(&.{
        .after = "fn main() {\n    let x = 1;\n}\n",
        .before = "fn main() {\r\n    let x = 1;\r\n}\r\n",
        .path = "a.rs",
    });

    crlf_reporter.flush();

    const crlf_diff = try temporary.dir.readFileAlloc(io, "crlf.diff", gpa, .limited(4_096));
    defer gpa.free(crlf_diff);

    try std.testing.expect(std.mem.find(u8, crlf_diff, "@@ -1,3 +1,3 @@") != null);
    try std.testing.expect(std.mem.find(u8, crlf_diff, "-fn main() {\r\n") != null);
    try std.testing.expect(std.mem.find(u8, crlf_diff, "+fn main() {\n") != null);

    const eof_out = try std.Io.Dir.path.join(gpa, &.{
        std.testing.TmpDir.parent_dir_path,
        &temporary.sub_path,
        "eof.diff",
    });

    defer gpa.free(eof_out);

    var eof_reporter: Reporter = try .init(gpa, io, &Limits.default.reporter(), &.{
        .colored = false,
        .format = .concise,
        .output_file = eof_out,
        .quiet = true,
        .silent = false,
        .stderr = false,
    });

    defer eof_reporter.deinit(gpa);

    eof_reporter.diff_write(&.{
        .after = "def f():\n    return 2\ny = 3\n",
        .before = "def f( ):\n    return  2\ny = 3",
        .path = "b.py",
    });

    eof_reporter.flush();

    const eof_diff = try temporary.dir.readFileAlloc(io, "eof.diff", gpa, .limited(4_096));
    defer gpa.free(eof_diff);

    try std.testing.expect(std.mem.find(u8, eof_diff, "-y = 3\n") != null);
    try std.testing.expect(std.mem.find(u8, eof_diff, "\\ No newline at end of file\n") != null);
    try std.testing.expect(std.mem.find(u8, eof_diff, "+y = 3\n") != null);
}
