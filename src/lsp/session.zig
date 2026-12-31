const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const cli = @import("../config.zig").options;
const Analysis = @import("../rules.zig").Analysis;
const Buffer = scylla.Buffer;
const Configuration = @import("../config.zig").Configuration;
const Dependencies = @import("dependencies.zig");
const Diagnostic = scylla.Diagnostics.Diagnostic;
const Diagnostics = scylla.Diagnostics;
const Document = @import("../linter.zig").Document;
const Documents = @import("../linter.zig").Documents;
const Editor = @import("editor.zig");
const Encoding = scylla.LineIndex.Encoding;
const Grammar = @import("../linter.zig").Grammar;
const Handle = scylla.Documents.Handle;
const ID = scylla.transport.rpc.ID;
const Ignores = @import("../cli.zig").Workspace.Ignores;
const Limits = @import("../limits.zig");
const Options = @import("../config.zig").options.Options;
const Rejection = scylla.TextDocument.Error;
const Roots = scylla.lsp.Roots;
const Rules = @import("../rules.zig");
const Sender = scylla.transport.Sender;
const Settings = @import("../linter.zig").Settings;
const Span = scylla.Span;
const View = Document.View;
const json = @import("json");
const log = scylla.log;
const lsp = scylla.lsp;
const rpc = scylla.transport.rpc;
const scan = scylla.scan;

analysis: Analysis,
apply_edit: bool,
config: Buffer,
configuration: Configuration,
configured: Configured,
dependencies: Dependencies,
diagnostic_refresh: bool,
documents: Documents,
editors: [Editor.count]Editor,
encoding: Encoding,
exit_code: u8,
faults: Editor.Faults,
folders: Roots,
hover_markdown: bool,
ignores: Ignores,
initialized_handled: bool,
io: std.Io,
isolated: bool,
path: Buffer,
pull: bool,
refresh_request: i64,
resolve: bool,
rules: Rules,
sender: Sender,
settings: Settings,
state: State,
stdout: Sender.Stdout,
uri_text: Buffer,
watchers_dynamic: bool,
workspace_configuration: bool,

const Session = @This();

const ConfigurationFailure = struct {
    line: ?u32,
    path: []const u8,
    reason: []const u8,
};

pub const Configured = struct {
    directory: Buffer,
    editor_index: u32,
    located: bool,
    root: Buffer,
    valid: bool,
};

pub const State = enum {
    exited,
    initialized,
    shutting_down,
    uninitialized,
};

const RefusedNotice = struct {
    message: []const u8,
    uri: []const u8,
    version: i64,
};

pub const configuration_request: i64 = 4;
const fix_on_save_request: i64 = 3;
const open_refused_bytes_max: u32 = 160;
const refresh_request_first: i64 = 5;
const register_request: i64 = 1;
const result_id_bytes: u32 = 16;
pub const source = "tigerstyle-lsp";

const configuration_patterns = [_][]const u8{
    "**/tigerstyle.toml",
    "**/.tigerstyle.toml",
    "**/pyproject.toml",
};

const unnecessary = [_][]const u8{ "TS011", "TS013", "TS015", "TS020", "TS021" };

pub fn init(
    session: *Session,
    gpa: std.mem.Allocator,
    io: std.Io,
    options: *const Options,
    limits: *const Limits,
) std.mem.Allocator.Error!void {
    assert(options.mode == .server);
    assert(limits.document_count_max > 0);

    session.io = io;
    session.rules = try .init(gpa);
    session.configuration = try .init(gpa, &limits.configuration());
    session.settings = session.configuration.draft.settings(null, &session.rules.registry);
    session.config = try .init(gpa, limits.path_bytes_max);
    session.ignores = try .init(gpa, limits.ignores());

    session.configured = .{
        .directory = try .init(gpa, limits.path_bytes_max),
        .editor_index = 0,
        .located = false,
        .root = try .init(gpa, limits.path_bytes_max),
        .valid = false,
    };

    session.config_take(options);

    try session.analysis.init(gpa, io, &limits.analysis());

    session.documents = try .init(gpa, &limits.documents());
    session.dependencies = try .init(gpa, limits.document_count_max);

    for (&session.editors) |*editor| editor.* = try .init(gpa);

    session.faults = try .init(gpa, Limits.selector_count_max);

    session.folders = try .init(gpa, .{
        .path_bytes_max = limits.path_bytes_max,
        .root_count_max = Editor.folder_count_max,
    });

    session.path = try .init(gpa, limits.path_bytes_max);
    session.uri_text = try .init(gpa, uri_text_bytes_max(limits));

    session.stdout = try .init(gpa, io);

    session.sender = try .init(
        gpa,
        session.stdout.interface(),
        .{ .body_bytes_max = limits.message_bytes_max },
        .{ .members = .source },
    );

    session.flags_init(options);

    assert(session.documents.count() == 0);
    assert(session.folders.count() == 0);
}

fn flags_init(session: *Session, options: *const Options) void {
    assert(options.mode == .server);

    session.apply_edit = false;
    session.diagnostic_refresh = false;
    session.encoding = .utf16;
    session.exit_code = cli.exit_failure;
    session.hover_markdown = true;
    session.initialized_handled = false;
    session.isolated = options.isolated;
    session.pull = false;
    session.refresh_request = refresh_request_first;
    session.resolve = false;
    session.state = .uninitialized;
    session.watchers_dynamic = false;
    session.workspace_configuration = false;

    assert(session.state == .uninitialized);
}

fn config_take(session: *Session, options: *const Options) void {
    assert(session.config.empty());

    const path = options.config orelse return;

    session.config.push(path) catch |err| switch (err) {
        error.Overflow => {
            session.config.clear();

            log.line(
                "the --config path is longer than {d} bytes or is not text; it is ignored",
                .{session.config.capacity()},
            );
        },
    };
}

fn uri_text_bytes_max(limits: *const Limits) u32 {
    const bytes = scylla.uri.bytes_max(limits.path_bytes_max);

    assert(bytes > limits.path_bytes_max);
    assert(bytes <= limits.uri_bytes_max);

    return bytes;
}

pub fn encoding_set(session: *Session, encoding: Encoding) void {
    session.encoding = encoding;

    session.documents.encoding_set(encoding);

    assert(session.encoding == encoding);
}

pub fn state_set(session: *Session, state: State) void {
    assert(session.state != .exited);
    assert(session.state != state);

    session.state = state;
}

pub fn analyze(session: *Session, handle: Handle) Sender.WriteError!void {
    assert(handle.slot < session.documents.states.len);

    try session.configure(handle);

    const entry = session.documents.get_mut(handle);
    const fixes = session.documents.fixes_of_mut(handle);

    entry.state.analysis_clear();
    fixes.clear();
    session.dependencies.clear(handle.slot);

    if (session.excluded()) return;

    session.analysis.run(entry, &session.rules, &session.settings);
    session.analysis.fixes_swap(fixes);

    session.dependencies.record(
        handle.slot,
        session.io,
        entry.view(),
        &session.analysis.imports,
        session.configured.root.const_slice(),
    );

    assert(entry.state.diagnostics.count() <= entry.state.diagnostics.capacity());
    assert(session.analysis.fixes.count() == 0);
}

pub fn refresh_if_stale(session: *Session, handle: Handle) Sender.WriteError!void {
    assert(handle.slot < session.documents.states.len);

    if (session.documents.get(handle).state.desynced) return;
    if (!session.dependencies.is_stale(handle.slot, session.io)) return;

    try session.analyze(handle);
}

pub fn reject(session: *Session, handle: Handle, rejection: Rejection) Sender.WriteError!void {
    assert(handle.slot < session.documents.states.len);

    try session.configure(handle);

    const entry = session.documents.get_mut(handle);

    entry.state.desynced = true;
    entry.state.analysis_clear();
    session.documents.fixes_of_mut(handle).clear();
    session.dependencies.clear(handle.slot);

    if (session.excluded()) return;

    rejection_push(&entry.state.diagnostics, rejection);

    assert(entry.state.diagnostics.count() == 1);
}

fn rejection_push(diagnostics: *Diagnostics, rejection: Rejection) void {
    assert(diagnostics.empty());

    diagnostics.push(&.{
        .code = Analysis.code_unnamed,
        .fix = null,
        .message = .{ .static = Document.rejection_text(rejection) },
        .related_count = 0,
        .related_start = 0,
        .rule = null,
        .severity = .warning,
        .span = .{ .offset = 0, .length = 0 },
    }) catch |err| switch (err) {
        error.RelatedExhausted, error.RowsExhausted => unreachable,
    };

    assert(diagnostics.count() == 1);
}

pub fn configuration_stale(session: *Session) void {
    session.configured.valid = false;

    assert(!session.configured.valid);
}

fn configure(session: *Session, handle: Handle) Sender.WriteError!void {
    assert(handle.slot < session.documents.states.len);

    const language = session.documents.get(handle).state.language;
    const located = session.path_locate(handle);
    const draft = &session.configuration.draft;

    if (!session.configured_current(located)) try session.draft_build(located);

    session.settings = draft.settings(language, &session.rules.registry);
    session.settings.project_path = session.project_path();

    session.settings.ignore(draft.ignored_for(session.path.const_slice()));

    assert(session.configured.valid);
    assert(draft.thresholds.validate());
}

fn excluded(session: *Session) bool {
    const path = session.path.const_slice();
    const root = scylla.path.trimmed(session.configured.root.const_slice());

    if (path.len == 0) return false;
    if (root.len == 0) return false;
    if (!scylla.path.contains(&.{ .directory = root, .path = path })) return false;

    assert(session.configured.valid);
    assert(session.configured.located);

    return session.ignores.path_excluded(path);
}

fn configured_current(session: *const Session, located: bool) bool {
    const configured = &session.configured;

    if (!configured.valid) return false;
    if (configured.located != located) return false;
    if (configured.editor_index != session.editor_index()) return false;

    return std.mem.eql(u8, configured.directory.const_slice(), session.path_directory());
}

fn draft_build(session: *Session, located: bool) Sender.WriteError!void {
    const index = session.editor_index();
    const editor = session.editor_for(index);
    const preference = editor.preference;
    const draft = &session.configuration.draft;

    draft.clear();
    session.configured.root.clear();

    if (preference == .filesystem_first) editor.apply(draft);
    if (preference != .editor_only) try session.chain_apply(editor, located);
    if (preference != .filesystem_first) editor.apply(draft);
    if (!draft.thresholds.validate()) draft.clear();

    if (session.configured.root.empty()) {
        if (index < session.folders.count()) session.root_record(session.folders.at(index));
    }

    session.configured_record(index, located);
    session.ignores.apply(draft, session.configured.root.const_slice());

    assert(draft.thresholds.validate());
}

fn root_record(session: *Session, directory: []const u8) void {
    assert(directory.len > 0);

    const root = &session.configured.root;

    root.clear();

    root.push(directory) catch |err| switch (err) {
        error.Overflow => root.clear(),
    };

    assert(root.empty() or std.mem.eql(u8, root.const_slice(), directory));
}

fn project_path(session: *const Session) []const u8 {
    const root = scylla.path.trimmed(session.configured.root.const_slice());
    const path = session.path.const_slice();

    if (root.len == 0) return "";
    if (!scylla.path.contains(&.{ .directory = root, .path = path })) return "";

    const below = std.mem.trimStart(u8, path[root.len..], "/\\");

    assert(below.len < path.len);

    return below;
}

fn configured_record(session: *Session, index: u32, located: bool) void {
    const configured = &session.configured;
    const directory = session.path_directory();

    assert(index <= Editor.folder_count_max);
    assert(directory.len <= configured.directory.capacity());

    configured.directory.clear();

    configured.directory.push(directory) catch |err| switch (err) {
        error.Overflow => unreachable,
    };

    configured.editor_index = index;
    configured.located = located;
    configured.valid = true;
}

fn path_directory(session: *const Session) []const u8 {
    const path = session.path.const_slice();
    const result = std.Io.Dir.path.dirname(path) orelse "";

    assert(result.len <= path.len);

    return result;
}

fn chain_apply(
    session: *Session,
    editor: *const Editor,
    located: bool,
) Sender.WriteError!void {
    if (session.isolated) return;

    session.configuration.resolver.clear();

    if (session.chain_found(located)) |found| {
        const registry = &session.rules.registry;
        const resolved = session.configuration.resolver.path_of(found);

        session.root_record(scylla.path.directory_of(resolved));

        session.configuration.read(session.io, found, registry) catch |err| {
            session.configuration.draft.clear();

            try session.configuration_report(err, resolved);

            if (editor.preference == .filesystem_first) editor.apply(&session.configuration.draft);
        };
    }

    if (located) {
        session.configuration.pyproject_apply(session.io, session.path.const_slice(), .file);
    }
}

fn configuration_report(
    session: *Session,
    err: Configuration.ReadError,
    path: []const u8,
) Sender.WriteError!void {
    assert(path.len > 0);

    const failure = session.configuration_failure(err, path);

    assert(failure.path.len > 0);
    assert(failure.reason.len > 0);

    if (failure.line) |line| {
        log.line("{s}:{d}: {s}; the defaults apply", .{ failure.path, line, failure.reason });
    } else {
        log.line("{s} {s}; the defaults apply", .{ failure.path, failure.reason });
    }

    const writer = session.sender.notify_open("window/showMessage") catch |write_error| {
        return session.sender.dropped(write_error);
    };

    try session.sender.delivered(configuration_shown_write(writer, &failure));
}

fn configuration_failure(
    session: *const Session,
    err: Configuration.ReadError,
    path: []const u8,
) ConfigurationFailure {
    assert(path.len > 0);

    const fallback = "the configuration file";
    const text = scan.utf8_or(&.{ .bytes = path, .fallback = fallback });

    const failed = scan.utf8_or(&.{
        .bytes = session.configuration.failed_path(),
        .fallback = fallback,
    });

    assert(failed.len > 0);
    assert(text.len > 0);

    return switch (err) {
        error.ConfigInvalid => invalid: {
            const complaint = session.configuration.diagnostic();

            assert(complaint.line > 0);

            break :invalid .{
                .line = complaint.line,
                .path = failed,
                .reason = complaint.problem.text(),
            };
        },
        error.ExtendCycle => .{ .line = null, .path = failed, .reason = "extends itself" },
        error.FileTooBig => .{
            .line = null,
            .path = failed,
            .reason = "is larger than tigerstyle-lsp reads",
        },
        error.DepthExceeded => .{
            .line = null,
            .path = text,
            .reason = "extends deeper than tigerstyle-lsp follows",
        },
        error.AccessDenied,
        error.ExtendInvalid,
        error.FileNotFound,
        error.IsDirectory,
        error.NameTooLong,
        error.NotDirectory,
        error.PathEmpty,
        error.PathNotFound,
        error.PathTooLong,
        error.PathsExhausted,
        error.PermissionDenied,
        error.SymlinkLoop,
        error.Unexpected,
        error.UTF8Invalid,
        => .{ .line = null, .path = failed, .reason = "could not be read" },
    };
}

fn configuration_shown_write(
    writer: *json.Writer,
    failure: *const ConfigurationFailure,
) json.Writer.Error!void {
    assert(failure.path.len > 0);
    assert(failure.reason.len > 0);

    try writer.object_begin();
    try writer.key("type");
    try writer.integer(2);
    try writer.key("message");
    try writer.string_begin();
    try writer.string_part(failure.path);

    if (failure.line) |line| {
        var line_bytes: [16]u8 = undefined;
        const digits = std.mem.print(&line_bytes, "{d}", .{line}) catch unreachable;

        try writer.string_part(":");
        try writer.string_part(digits);
        try writer.string_part(": ");
    } else {
        try writer.string_part(" ");
    }

    try writer.string_part(failure.reason);
    try writer.string_part("; the defaults apply");
    try writer.string_end();
    try writer.object_end();
}

fn chain_found(session: *Session, located: bool) ?Span {
    const configuration = &session.configuration;

    assert(!session.isolated);

    if (!session.config.empty()) {
        assert(configuration.resolver.chain_count() == 0);
        assert(session.config.count() <= session.config.capacity());

        return configuration.resolver.record(session.config.const_slice()) catch unreachable;
    }

    if (!located) return null;
    return configuration.discover(session.io, session.path.const_slice(), .file);
}

fn path_locate(session: *Session, handle: Handle) bool {
    assert(handle.slot < session.documents.states.len);

    const uri = session.documents.get(handle).file.uri();

    assert(uri.len > 0);

    scylla.uri.decode(&session.path, uri) catch |err| switch (err) {
        error.Overflow, error.SchemeNotFile => {
            session.path.clear();

            return false;
        },
    };

    assert(session.path.count() <= uri.len);

    return !session.path.empty();
}

fn editor_index(session: *const Session) u32 {
    const found = session.folders.deepest(session.path.const_slice()) orelse {
        return Editor.folder_count_max;
    };

    assert(found < session.folders.count());
    assert(found < Editor.folder_count_max);

    return found;
}

fn editor_for(session: *const Session, folder_index: u32) *const Editor {
    assert(folder_index <= Editor.folder_count_max);

    const slot = if (session.workspace_configuration) folder_index else Editor.folder_count_max;

    assert(slot < Editor.count);

    return &session.editors[slot];
}

pub fn fixes_on_save(session: *Session, handle: Handle) bool {
    assert(handle.slot < session.documents.states.len);

    const located = session.path_locate(handle);
    const index = session.editor_index();

    if (!located) assert(index == Editor.folder_count_max);

    return session.editor_for(index).fix_on_save;
}

pub fn folder_add_uri(session: *Session, text: []const u8) bool {
    assert(text.len <= std.math.maxInt(u32));

    const decoded = session.uri_decode_path(text) orelse return false;
    const added = session.folder_add(decoded);

    session.path.clear();

    return added;
}

pub fn folder_remove_uri(session: *Session, text: []const u8) bool {
    assert(text.len <= std.math.maxInt(u32));

    const decoded = session.uri_decode_path(text) orelse return false;
    const removed = session.folder_remove(decoded);

    session.path.clear();

    return removed;
}

fn uri_decode_path(session: *Session, text: []const u8) ?[]const u8 {
    assert(text.len <= std.math.maxInt(u32));

    scylla.uri.decode(&session.path, text) catch |err| switch (err) {
        error.Overflow, error.SchemeNotFile => {
            session.path.clear();

            return null;
        },
    };

    const decoded = session.path.const_slice();
    if (decoded.len == 0) return null;

    assert(decoded.len <= text.len);

    return decoded;
}

fn folder_add(session: *Session, path: []const u8) bool {
    assert(path.len <= std.math.maxInt(u32));

    const count_before = session.folders.count();

    session.folders.record(path) catch |err| switch (err) {
        error.Empty, error.Overflow => {
            log.line("dropping a workspace folder past the folder table", .{});

            return false;
        },
    };

    const count_after = session.folders.count();

    assert(count_after >= count_before);
    assert(count_after <= Editor.folder_count_max);

    if (count_after == count_before) return false;

    session.editors[count_after - 1].clear();

    return true;
}

fn folder_remove(session: *Session, path: []const u8) bool {
    assert(path.len <= std.math.maxInt(u32));

    const trimmed = scylla.path.trimmed(path);
    if (trimmed.len == 0) return false;

    const index = session.folders.index_of(trimmed) orelse return false;
    const count_before = session.folders.count();

    assert(index < count_before);
    assert(count_before <= Editor.folder_count_max);

    const removed = session.folders.remove(trimmed);

    assert(removed);
    assert(session.folders.count() == count_before - 1);

    const vacated = session.editors[index];

    for (index..count_before - 1) |position| {
        session.editors[position] = session.editors[position + 1];
    }

    session.editors[count_before - 1] = vacated;
    session.editors[count_before - 1].clear();

    return true;
}

pub fn editor_clear(session: *Session, index: u32) void {
    assert(index < Editor.count);

    session.editors[index].clear();
    session.configuration_stale();

    assert(!session.configured.valid);
}

pub fn roots_read(session: *Session, message: *const json.Document, parameters: json.Node) void {
    assert(@backingInt(parameters) < message.node_count);
    assert(session.state == .uninitialized);

    session.folders.read(message, parameters) catch |err| switch (err) {
        error.Empty, error.Overflow => {
            log.line("dropping a workspace folder past the folder table", .{});
        },
    };

    assert(session.folders.count() <= Editor.folder_count_max);
}

pub fn editor_read(
    session: *Session,
    index: u32,
    message: *const json.Document,
    settings: json.Node,
) Sender.WriteError!void {
    assert(index < Editor.count);
    assert(@backingInt(settings) < message.node_count);

    session.faults.clear();
    session.editors[index].read(message, settings, &session.rules.registry, &session.faults);
    session.configuration_stale();

    for (session.faults.const_slice()) |faulted| {
        try session.show_message(&.{ .field = faulted.field, .reason = faulted.fault.reason() });
    }
}

fn show_message(
    session: *Session,
    options: *const struct { field: []const u8, reason: []const u8 },
) Sender.WriteError!void {
    assert(options.field.len > 0);
    assert(options.reason.len > 0);

    log.line("tigerstyle.{s}: {s} (named by the editor settings)", .{
        options.field,
        options.reason,
    });

    const writer = session.sender.notify_open("window/showMessage") catch |err| {
        return session.sender.dropped(err);
    };

    try session.sender.delivered(shown_write(writer, &.{
        .field = options.field,
        .reason = options.reason,
    }));
}

fn shown_write(
    writer: *json.Writer,
    options: *const struct { field: []const u8, reason: []const u8 },
) json.Writer.Error!void {
    assert(options.field.len > 0);
    assert(options.reason.len > 0);

    try writer.object_begin();
    try writer.key("type");
    try writer.integer(2);
    try writer.key("message");
    try writer.string_begin();
    try writer.string_part("tigerstyle.");
    try writer.string_part(options.field);
    try writer.string_part(": ");
    try writer.string_part(options.reason);
    try writer.string_part(" (named by the editor settings)");
    try writer.string_end();
    try writer.object_end();
}

pub fn configuration_pull(session: *Session) Sender.WriteError!void {
    assert(session.workspace_configuration);
    assert(session.folders.count() <= Editor.folder_count_max);

    const writer = session.sender.request_open(
        configuration_request,
        "workspace/configuration",
    ) catch |err| return session.sender.dropped(err);

    try session.sender.delivered(session.pulled_write(writer));
}

fn pulled_write(session: *Session, writer: *json.Writer) json.Writer.Error!void {
    try writer.object_begin();
    try writer.key("items");
    try writer.array_begin();

    for (0..session.folders.count()) |index| {
        const folder = session.folders.at(@intCast(index));

        scylla.uri.encode(&session.uri_text, folder) catch |err| switch (err) {
            error.Overflow => unreachable,
        };

        try writer.object_begin();
        try writer.key("scopeUri");
        try writer.string(session.uri_text.const_slice());
        try writer.key("section");
        try writer.string("tigerstyle");
        try writer.object_end();
    }

    try writer.object_begin();
    try writer.key("section");
    try writer.string("tigerstyle");
    try writer.object_end();
    try writer.array_end();
    try writer.object_end();
}

pub fn reload(session: *Session) Sender.WriteError!void {
    session.configuration_stale();

    var handles = session.documents.handles();

    for (0..handles.remaining + 1) |_| {
        const handle = handles.next() orelse break;

        if (session.documents.get(handle).state.desynced) continue;

        try session.analyze(handle);
        try session.publish(handle);
    } else unreachable;

    assert(handles.remaining == 0);

    if (session.pull) {
        if (session.diagnostic_refresh) try session.diagnostic_refresh_send();
    }
}

fn diagnostic_refresh_send(session: *Session) Sender.WriteError!void {
    assert(session.pull);
    assert(session.diagnostic_refresh);
    assert(session.refresh_request >= refresh_request_first);

    const id = session.refresh_request;
    const writer = session.sender.message_open();

    session.refresh_request += 1;

    try session.sender.delivered(refresh_write(writer, id));
}

fn refresh_write(writer: *json.Writer, id: i64) json.Writer.Error!void {
    assert(id >= refresh_request_first);
    assert(id < std.math.maxInt(i32));

    try writer.object_begin();
    try writer.key("jsonrpc");
    try writer.string(rpc.version);
    try writer.key("id");
    try writer.integer(id);
    try writer.key("method");
    try writer.string("workspace/diagnostic/refresh");
    try writer.object_end();
}

pub fn open_refused_clear(session: *Session, uri: []const u8) Sender.WriteError!void {
    assert(uri.len > 0);

    if (session.pull) return;

    const writer = session.sender.notify_open("textDocument/publishDiagnostics") catch |err| {
        return session.sender.dropped(err);
    };

    try session.sender.delivered(notice_cleared_write(writer, uri));
}

pub fn open_refused_notice(
    session: *Session,
    uri: []const u8,
    version: i64,
) Sender.WriteError!void {
    assert(uri.len > 0);
    assert(version >= std.math.minInt(i32));
    assert(version <= std.math.maxInt(i32));
    assert(session.documents.states.len > 0);

    var message_buffer: [open_refused_bytes_max]u8 = undefined;

    const message = std.mem.print(
        &message_buffer,
        "tigerstyle-lsp holds at most {d} open documents; " ++
            "close another file and reopen this one to lint it",
        .{session.documents.states.len},
    ) catch unreachable;

    if (session.pull) {
        const writer = session.sender.notify_open("window/showMessage") catch |err| {
            return session.sender.dropped(err);
        };

        return session.sender.delivered(notice_shown_write(writer, message));
    }

    const writer = session.sender.notify_open("textDocument/publishDiagnostics") catch |err| {
        return session.sender.dropped(err);
    };

    try session.sender.delivered(notice_published_write(writer, &.{
        .message = message,
        .uri = uri,
        .version = version,
    }));
}

fn notice_shown_write(writer: *json.Writer, message: []const u8) json.Writer.Error!void {
    assert(message.len > 0);

    try writer.object_begin();
    try writer.key("type");
    try writer.integer(2);
    try writer.key("message");
    try writer.string(message);
    try writer.object_end();
}

fn notice_cleared_write(writer: *json.Writer, uri: []const u8) json.Writer.Error!void {
    assert(uri.len > 0);

    try writer.object_begin();
    try writer.key("uri");
    try writer.string(uri);
    try writer.key("diagnostics");
    try writer.array_begin();
    try writer.array_end();
    try writer.object_end();
}

fn notice_published_write(
    writer: *json.Writer,
    notice: *const RefusedNotice,
) json.Writer.Error!void {
    assert(notice.uri.len > 0);
    assert(notice.message.len > 0);

    const zero: scylla.LineIndex.Range = .{
        .end = .{ .character = 0, .line = 0 },
        .start = .{ .character = 0, .line = 0 },
    };

    try writer.object_begin();
    try writer.key("uri");
    try writer.string(notice.uri);
    try writer.key("version");
    try writer.integer(notice.version);
    try writer.key("diagnostics");
    try writer.array_begin();
    try writer.object_begin();
    try writer.key("range");
    try lsp.range_write(writer, zero);
    try writer.key("severity");
    try writer.integer(scylla.Diagnostics.Severity.warning.lsp_code());
    try writer.key("source");
    try writer.string(source);
    try writer.key("message");
    try writer.string(notice.message);
    try writer.object_end();
    try writer.array_end();
    try writer.object_end();
}

pub fn initialized_handle(session: *Session) Sender.WriteError!void {
    assert(session.state == .initialized);

    if (session.initialized_handled) return;

    session.initialized_handled = true;

    if (session.watchers_dynamic) try session.watchers_register();
    if (session.workspace_configuration) try session.configuration_pull();
}

pub fn watchers_register(session: *Session) Sender.WriteError!void {
    assert(session.state == .initialized);
    assert(session.watchers_dynamic);

    const writer = session.sender.request_open(
        register_request,
        "client/registerCapability",
    ) catch |err| return session.sender.dropped(err);

    try session.sender.delivered(registration_write(writer));
}

fn registration_write(writer: *json.Writer) json.Writer.Error!void {
    assert(configuration_patterns.len > 0);

    try writer.object_begin();
    try writer.key("registrations");
    try writer.array_begin();
    try writer.object_begin();
    try writer.key("id");
    try writer.string("tigerstyle-lsp-configuration");
    try writer.key("method");
    try writer.string("workspace/didChangeWatchedFiles");
    try writer.key("registerOptions");
    try writer.object_begin();
    try writer.key("watchers");
    try writer.array_begin();

    for (configuration_patterns) |pattern| {
        try writer.object_begin();
        try writer.key("globPattern");
        try writer.string(pattern);
        try writer.object_end();
    }

    try writer.array_end();
    try writer.object_end();
    try writer.object_end();
    try writer.array_end();
    try writer.object_end();
}

pub fn debug_log(session: *const Session) void {
    assert(session.state == .initialized);

    log.line("tigerstyle-lsp {s}", .{cli.version});
    log.line("encoding: {s}", .{session.encoding.name()});
    log.line("pull diagnostics: {}", .{session.pull});
    log.line("open documents: {d}", .{session.documents.count()});
    log.line("rules: {d}", .{session.rules.count()});
}

pub fn publish(session: *Session, handle: Handle) Sender.WriteError!void {
    assert(handle.slot < session.documents.states.len);

    if (session.pull) return;

    const document = session.documents.get(handle);

    assert(document.file.uri().len > 0);

    const writer = session.sender.notify_open("textDocument/publishDiagnostics") catch |err| {
        return session.sender.dropped(err);
    };

    try session.sender.delivered(published_write(writer, document));
}

fn published_write(writer: *json.Writer, document: View) json.Writer.Error!void {
    assert(document.file.uri().len > 0);

    try writer.object_begin();
    try writer.key("uri");
    try writer.string(document.file.uri());
    try writer.key("version");
    try writer.integer(document.file.version_get());
    try writer.key("diagnostics");
    try items_write(writer, document);
    try writer.object_end();
}

fn items_write(writer: *json.Writer, document: View) json.Writer.Error!void {
    assert(document.file.uri().len > 0);

    const diagnostics = &document.state.diagnostics;

    assert(diagnostics.count() <= diagnostics.capacity());

    try writer.array_begin();

    for (diagnostics.slice()) |*diagnostic| try diagnostic_write(writer, document, diagnostic);

    if (diagnostics.is_overflowed()) try overflow_write(writer, document);

    try writer.array_end();
}

pub fn fix_on_save(session: *Session, handle: Handle) Sender.WriteError!void {
    assert(handle.slot < session.documents.states.len);
    assert(session.apply_edit);

    const document = session.documents.get(handle);
    const fixes = session.documents.fixes_of_mut(handle);

    const writer = session.sender.request_open(
        fix_on_save_request,
        "workspace/applyEdit",
    ) catch |err| return session.sender.dropped(err);

    try session.sender.delivered(saved_write(writer, document, fixes));
}

fn saved_write(
    writer: *json.Writer,
    document: View,
    fixes: *scylla.Fixes,
) json.Writer.Error!void {
    assert(document.file.uri().len > 0);

    try writer.object_begin();
    try writer.key("label");
    try writer.string("TigerStyle: Fix all on save");
    try writer.key("edit");
    try writer.object_begin();
    try writer.key("changes");
    try writer.object_begin();
    try writer.key(document.file.uri());
    try writer.array_begin();

    try safe_edits_write(writer, document, fixes);

    try writer.array_end();
    try writer.object_end();
    try writer.object_end();
    try writer.object_end();
}

pub fn safe_edits_write(
    writer: *json.Writer,
    document: View,
    fixes: *scylla.Fixes,
) json.Writer.Error!void {
    assert(document.file.uri().len > 0);

    var cursor: u32 = 0;

    for (fixes.edits_planned(document.file.text_bytes(), .safe)) |*edit| {
        assert(cursor <= edit.span.offset);

        try text_edit_write(writer, document, edit.span, fixes.replacement_of(edit));

        cursor = edit.span.end();
    }

    assert(cursor <= document.file.text_count());
}

pub fn text_edit_write(
    writer: *json.Writer,
    document: View,
    span: Span,
    text: []const u8,
) json.Writer.Error!void {
    assert(span.end() <= document.file.text_count());
    assert(text.len <= std.math.maxInt(u32));

    try writer.object_begin();
    try writer.key("range");
    try lsp.range_write(writer, document.file.range_of(span));
    try writer.key("newText");
    try writer.string(text);
    try writer.object_end();
}

pub fn respond_report(
    session: *Session,
    id: ID,
    handle: Handle,
    previous: ?[]const u8,
) Sender.WriteError!void {
    assert(handle.slot < session.documents.states.len);
    assert(id.is_request());

    const document = session.documents.get(handle);
    const writer = session.sender.respond_open(&id) catch |err| return session.sender.dropped(err);
    const result = report_identifier(document);
    const unchanged = if (previous) |held| std.mem.eql(u8, held, &result) else false;

    try session.sender.delivered(reported_write(writer, document, &result, unchanged));
}

fn reported_write(
    writer: *json.Writer,
    document: View,
    result: *const [result_id_bytes]u8,
    unchanged: bool,
) json.Writer.Error!void {
    assert(document.file.uri().len > 0);
    assert(result.len == result_id_bytes);

    try writer.object_begin();
    try writer.key("kind");
    try writer.string(if (unchanged) "unchanged" else "full");
    try writer.key("resultId");
    try writer.string(result);

    if (!unchanged) {
        try writer.key("items");
        try items_write(writer, document);
    }

    try writer.object_end();
}

pub fn respond_workspace_report(
    session: *Session,
    id: ID,
    message: *const json.Document,
    parameters: ?json.Node,
) Sender.WriteError!void {
    assert(id.is_request());

    if (parameters) |held| assert(@backingInt(held) < message.node_count);

    const writer = session.sender.respond_open(&id) catch |err| return session.sender.dropped(err);

    try session.sender.delivered(session.swept_write(writer, message, parameters));
}

fn swept_write(
    session: *const Session,
    writer: *json.Writer,
    message: *const json.Document,
    parameters: ?json.Node,
) json.Writer.Error!void {
    if (parameters) |held| assert(@backingInt(held) < message.node_count);

    var handles = session.documents.handles();

    try writer.object_begin();
    try writer.key("items");
    try writer.array_begin();

    for (0..handles.remaining + 1) |_| {
        const handle = handles.next() orelse break;

        try swept_item_write(writer, session.documents.get(handle), message, parameters);
    } else unreachable;

    try writer.array_end();
    try writer.object_end();
}

fn swept_item_write(
    writer: *json.Writer,
    document: View,
    message: *const json.Document,
    parameters: ?json.Node,
) json.Writer.Error!void {
    assert(document.file.uri().len > 0);

    if (parameters) |held| assert(@backingInt(held) < message.node_count);

    const result = report_identifier(document);
    const previous = identifier_previous(message, parameters, document.file.uri());
    const unchanged = if (previous) |held| std.mem.eql(u8, held, &result) else false;

    try writer.object_begin();
    try writer.key("kind");
    try writer.string(if (unchanged) "unchanged" else "full");
    try writer.key("uri");
    try writer.string(document.file.uri());
    try writer.key("version");
    try writer.integer(document.file.version_get());
    try writer.key("resultId");
    try writer.string(&result);

    if (!unchanged) {
        try writer.key("items");
        try items_write(writer, document);
    }

    try writer.object_end();
}

fn identifier_previous(
    message: *const json.Document,
    parameters: ?json.Node,
    uri: []const u8,
) ?[]const u8 {
    assert(uri.len > 0);

    if (parameters) |node| assert(@backingInt(node) < message.node_count);

    const held = parameters orelse return null;
    const listed = message.member(held, "previousResultIds") orelse return null;
    if (message.kind_of(listed) != .array) return null;

    var items = message.items(listed);

    for (0..items.remaining + 1) |_| {
        const item = items.next() orelse return null;
        const named = message.member(item, "uri") orelse continue;
        if (!message.text_is(named, uri)) continue;

        const value = message.member(item, "value") orelse return null;

        return message.text_of(value);
    } else unreachable;
}

fn report_identifier(document: View) [result_id_bytes]u8 {
    assert(document.file.uri().len > 0);

    const diagnostics = &document.state.diagnostics;
    var hasher = std.hash.Fnv1a_64.init();

    hash_u32(&hasher, diagnostics.count());
    hash_u32(&hasher, @intFromBool(diagnostics.is_overflowed()));

    for (diagnostics.slice()) |*diagnostic| {
        hash_diagnostic(&hasher, document, diagnostic);
    }

    var result: [result_id_bytes]u8 = undefined;
    const written = std.mem.print(&result, "{x:0>16}", .{hasher.final()}) catch unreachable;

    assert(written.len == result_id_bytes);

    return result;
}

fn hash_diagnostic(
    hasher: *std.hash.Fnv1a_64,
    document: View,
    diagnostic: *const Diagnostic,
) void {
    assert(document.file.uri().len > 0);
    assert(diagnostic.code.len > 0);

    const diagnostics = &document.state.diagnostics;
    const related = diagnostics.related_of(diagnostic);

    hash_range(hasher, document.file.range_of(diagnostic.span));
    hash_u32(hasher, @intCast(diagnostic.severity.lsp_code()));
    hash_bytes(hasher, code_wire(diagnostic));
    hash_bytes(hasher, diagnostics.message_of(diagnostic));
    hash_u32(hasher, @intCast(related.len));

    for (related) |*item| {
        hash_range(hasher, document.file.range_of(item.span));
        hash_bytes(hasher, diagnostics.related_message_of(item));
    }
}

fn hash_range(hasher: *std.hash.Fnv1a_64, range: scylla.LineIndex.Range) void {
    assert(range.start.line <= range.end.line);

    hash_u32(hasher, range.start.line);
    hash_u32(hasher, range.start.character);
    hash_u32(hasher, range.end.line);
    hash_u32(hasher, range.end.character);
}

fn hash_bytes(hasher: *std.hash.Fnv1a_64, text: []const u8) void {
    assert(text.len <= std.math.maxInt(u32));

    hash_u32(hasher, @intCast(text.len));
    hasher.update(text);
}

fn hash_u32(hasher: *std.hash.Fnv1a_64, value: u32) void {
    var bytes: [4]u8 = undefined;

    std.mem.writeInt(u32, &bytes, value, .little);
    hasher.update(&bytes);
}

pub fn code_wire(diagnostic: *const Diagnostic) []const u8 {
    assert(diagnostic.code.len > 0);

    if (std.mem.eql(u8, diagnostic.code, Analysis.code_unnamed)) return "";
    return diagnostic.code;
}

pub fn diagnostic_write(
    writer: *json.Writer,
    document: View,
    diagnostic: *const Diagnostic,
) json.Writer.Error!void {
    assert(document.file.uri().len > 0);

    try writer.object_begin();
    try writer.key("range");
    try lsp.range_write(writer, document.file.range_of(diagnostic.span));
    try writer.key("severity");
    try writer.integer(diagnostic.severity.lsp_code());

    const code = code_wire(diagnostic);

    if (code.len > 0) {
        try writer.key("code");
        try writer.string(code);
    }

    if (is_unnecessary(code)) {
        try writer.key("tags");
        try writer.array_begin();
        try writer.integer(1);
        try writer.array_end();
    }

    try writer.key("source");
    try writer.string(source);
    try writer.key("message");
    try writer.string(document.state.diagnostics.message_of(diagnostic));

    const related = document.state.diagnostics.related_of(diagnostic);

    if (related.len > 0) try related_write(writer, document, related);

    try writer.object_end();
}

fn related_write(
    writer: *json.Writer,
    document: View,
    related: []const Diagnostics.Related,
) json.Writer.Error!void {
    assert(related.len > 0);
    assert(document.file.uri().len > 0);

    try writer.key("relatedInformation");
    try writer.array_begin();

    for (related) |*item| {
        try writer.object_begin();
        try writer.key("location");
        try writer.object_begin();
        try writer.key("uri");
        try writer.string(document.file.uri());
        try writer.key("range");
        try lsp.range_write(writer, document.file.range_of(item.span));
        try writer.object_end();
        try writer.key("message");
        try writer.string(document.state.diagnostics.related_message_of(item));
        try writer.object_end();
    }

    try writer.array_end();
}

fn is_unnecessary(code: []const u8) bool {
    assert(code.len <= scylla.limits.rule_code_bytes_max);

    for (unnecessary) |listed| {
        if (std.mem.eql(u8, listed, code)) return true;
    }

    return false;
}

fn overflow_write(writer: *json.Writer, document: View) json.Writer.Error!void {
    assert(document.state.diagnostics.is_overflowed());

    try writer.object_begin();
    try writer.key("range");
    try lsp.range_write(writer, document.file.range_of(.{ .offset = 0, .length = 0 }));
    try writer.key("severity");
    try writer.integer(scylla.Diagnostics.Severity.information.lsp_code());
    try writer.key("source");
    try writer.string(source);
    try writer.key("message");
    try writer.string("the findings for this file were truncated");
    try writer.object_end();
}

pub fn prefix_of(session: *const Session, handle: Handle) []const u8 {
    assert(handle.slot < session.documents.states.len);

    const language = session.documents.get(handle).state.language orelse return "//";
    const grammar = Grammar.of(language);

    assert(grammar.comment_prefix.len > 0);

    return grammar.comment_prefix;
}

test "report_identifier changes when message end severity line related or overflow changes" {
    const gpa = std.testing.allocator;

    var document: Document = try .init(gpa, &.{
        .diagnostic_bytes_max = 1024,
        .diagnostic_count_max = 2,
        .directive_count_max = 4,
        .line_count_max = 16,
        .text_bytes_max = 1024,
        .uri_bytes_max = 256,
    });

    defer document.deinit(gpa);

    try document.file.uri_set("file:///a.py");
    try document.file.text_replace("aaaa\nbbbb\n");

    const base_row: Diagnostic = .{
        .code = "TS004",
        .message = .{ .static = "one" },
        .severity = .information,
        .span = .{ .length = 3, .offset = 0 },
    };

    try document.state.diagnostics.push(&base_row);
    const id_base = report_identifier(document.view());

    document.state.diagnostics.clear();
    var changed = base_row;

    changed.message = .{ .static = "two" };
    try document.state.diagnostics.push(&changed);
    try std.testing.expect(!std.mem.eql(u8, &id_base, &report_identifier(document.view())));

    document.state.diagnostics.clear();
    changed = base_row;
    changed.span.length = 4;
    try document.state.diagnostics.push(&changed);
    try std.testing.expect(!std.mem.eql(u8, &id_base, &report_identifier(document.view())));

    document.state.diagnostics.clear();
    changed = base_row;
    changed.severity = .warning;
    try document.state.diagnostics.push(&changed);
    try std.testing.expect(!std.mem.eql(u8, &id_base, &report_identifier(document.view())));

    document.state.diagnostics.clear();
    try document.state.diagnostics.push(&base_row);
    try document.file.text_replace("\naaa\nbbbb\n");
    try std.testing.expect(!std.mem.eql(u8, &id_base, &report_identifier(document.view())));

    try document.file.text_replace("aaaa\nbbbb\n");
    document.state.diagnostics.clear();
    try document.state.diagnostics.push(&base_row);
    try document.state.diagnostics.push(&base_row);
    const id_full = report_identifier(document.view());
    const overflow = document.state.diagnostics.push(&base_row);

    try std.testing.expectError(error.RowsExhausted, overflow);
    try std.testing.expect(!std.mem.eql(u8, &id_full, &report_identifier(document.view())));
}
