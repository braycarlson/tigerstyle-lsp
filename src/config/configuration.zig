const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const catalog = @import("../rules.zig").catalog;
const python_requirement = @import("python_requirement.zig");
const scan = scylla.scan;
const toml = @import("toml");
const CodeSet = scylla.rule.CodeSet;
const Complaint = Draft.Complaint;
const Draft = @import("draft.zig");
const Limits = @import("../limits.zig");
const Options = @import("options.zig").Options;
const Problem = Draft.Problem;
const Registry = scylla.rule.Registry;
const Resolver = scylla.config.Resolver;
const Selection = scylla.rule.Selection;
const Span = scylla.Span;
const log = scylla.log;

complaint: Complaint,
document: toml.Document,
draft: Draft,
flags_logged: bool,
path: ?Span,
pyproject: Resolver,
pyproject_path: ?Span,
reading: u32,
resolver: Resolver,
search_reported: bool,
storage: toml.Storage,

const Configuration = @This();

pub const Capacity = struct {
    draft: Draft.Capacity,
    resolver: Resolver.Capacity,
};

pub const InputError = Resolver.InputError || error{ ConfigInvalid, ExtendInvalid };
pub const LoadError = error{ ConfigUnreadable, Usage, VersionUnsupported };
pub const ReadError = Resolver.CapacityError || InputError || scylla.path.SystemError;

const Extend = union(enum) {
    absent,
    target: []const u8,
};

const FlagLog = struct {
    silent: bool,

    fn line(flag_log: FlagLog, comptime format: []const u8, arguments: anytype) void {
        comptime assert(format.len > 0);

        if (flag_log.silent) return;

        log.line(format, arguments);
    }
};

pub const file_names = [_][]const u8{ ".tigerstyle.toml", "tigerstyle.toml" };
pub const pyproject_file_names = [_][]const u8{"pyproject.toml"};

const pyproject_options: Resolver.Options = .{
    .file_names = &pyproject_file_names,
    .section_file_name = null,
};

const resolver_options: Resolver.Options = .{
    .file_names = &file_names,
    .section_file_name = null,
};

pub fn init(
    gpa: std.mem.Allocator,
    capacity: *const Capacity,
) std.mem.Allocator.Error!Configuration {
    assert(capacity.resolver.path_bytes_max > 0);
    assert(capacity.draft.glob_count_max > 0);

    var draft: Draft = try .init(gpa, capacity.draft);
    errdefer draft.deinit(gpa);

    var storage: toml.Storage = try .init(gpa, document_capacity(&capacity.resolver));
    errdefer storage.deinit(gpa);

    var pyproject: Resolver = try .init(
        gpa,
        pyproject_capacity(&capacity.resolver),
        &pyproject_options,
    );

    errdefer pyproject.deinit(gpa);

    const resolver: Resolver = try .init(gpa, capacity.resolver, &resolver_options);

    assert(resolver.chain_count() == 0);
    assert(pyproject.chain_count() == 0);

    return .{
        .complaint = .{ .column = 0, .line = 0, .problem = .key_unknown },
        .document = undefined,
        .draft = draft,
        .flags_logged = false,
        .path = null,
        .pyproject = pyproject,
        .pyproject_path = null,
        .reading = 0,
        .resolver = resolver,
        .search_reported = false,
        .storage = storage,
    };
}

pub fn deinit(configuration: *Configuration, gpa: std.mem.Allocator) void {
    if (configuration.path) |path| assert(path.length > 0);
    if (configuration.pyproject_path) |path| assert(path.length > 0);

    configuration.resolver.deinit(gpa);
    configuration.pyproject.deinit(gpa);
    configuration.storage.deinit(gpa);
    configuration.draft.deinit(gpa);
    configuration.* = undefined;
}

pub fn reset(configuration: *Configuration) void {
    configuration.complaint = .{ .column = 0, .line = 0, .problem = .key_unknown };
    configuration.path = null;
    configuration.pyproject_path = null;
    configuration.reading = 0;
    configuration.search_reported = false;

    configuration.draft.clear();
    configuration.pyproject.clear();
    configuration.resolver.clear();

    assert(configuration.path == null);
    assert(configuration.resolver.chain_count() == 0);
}

pub fn discover(
    configuration: *Configuration,
    io: std.Io,
    start: []const u8,
    origin: Resolver.Origin,
) ?Span {
    assert(start.len > 0);

    const found = configuration.resolver.discover(io, start, origin) catch |err| {
        if (!configuration.search_reported) {
            log.line("the search for a configuration stopped: {s}; the defaults stand", .{
                search_failure(err),
            });
        }

        configuration.search_reported = true;

        return null;
    };

    return switch (found) {
        .absent => null,
        .found => |span| span,
    };
}

pub fn diagnostic(configuration: *const Configuration) Complaint {
    assert(configuration.complaint.line > 0);

    return configuration.complaint;
}

pub fn load(
    configuration: *Configuration,
    io: std.Io,
    registry: *const Registry,
    options: *const Options,
) LoadError!void {
    assert(registry.count() > 0);
    assert(configuration.path == null);

    if (!options.isolated) {
        try configuration.load_rooted(io, registry, options);
        configuration.pyproject_load(io, options);
    }

    const flag_log: FlagLog = .{ .silent = configuration.flags_logged };

    configuration.flags_logged = true;

    if (!configuration.flags_apply(io, registry, options, flag_log)) return error.Usage;
}

pub fn load_at(
    configuration: *Configuration,
    io: std.Io,
    registry: *const Registry,
    options: *const Options,
    pair: *const struct { located: ?[]const u8, pyproject_located: ?[]const u8 },
) LoadError!void {
    assert(registry.count() > 0);
    assert(configuration.path == null);
    if (pair.located) |held| assert(held.len > 0);
    if (pair.pyproject_located) |held| assert(held.len > 0);

    if (pair.located) |held| {
        assert(!options.isolated);

        const path = configuration.resolver.record(held) catch {
            log.line("the configuration file does not fit the path table", .{});

            return configuration.flags_only(io, registry, options);
        };

        try configuration.load_from(io, path, registry, false);
    }

    if (pair.pyproject_located) |held| {
        assert(!options.isolated);

        configuration.pyproject_read_at(io, held);
    }

    return configuration.flags_only(io, registry, options);
}

fn flags_only(
    configuration: *Configuration,
    io: std.Io,
    registry: *const Registry,
    options: *const Options,
) LoadError!void {
    assert(registry.count() > 0);

    const valid = configuration.flags_apply(io, registry, options, .{ .silent = true });
    if (!valid) return error.Usage;
}

pub fn finder_init(
    gpa: std.mem.Allocator,
    capacity: *const Capacity,
) std.mem.Allocator.Error!Resolver {
    assert(capacity.resolver.path_bytes_max > 0);

    const finder: Resolver = try .init(gpa, capacity.resolver, &resolver_options);

    assert(finder.chain_count() == 0);

    return finder;
}

pub fn pyproject_finder_init(
    gpa: std.mem.Allocator,
    capacity: *const Capacity,
) std.mem.Allocator.Error!Resolver {
    assert(capacity.resolver.path_bytes_max > 0);

    const finder: Resolver = try .init(
        gpa,
        pyproject_capacity(&capacity.resolver),
        &pyproject_options,
    );

    assert(finder.chain_count() == 0);

    return finder;
}

pub fn pyproject_apply(
    configuration: *Configuration,
    io: std.Io,
    start: []const u8,
    origin: Resolver.Origin,
) void {
    assert(start.len > 0);

    configuration.pyproject.clear();
    configuration.pyproject_path = null;

    const discovered = configuration.pyproject.discover(io, start, origin) catch |err| {
        switch (err) {
            error.DepthExceeded,
            error.FileTooBig,
            error.PathTooLong,
            error.PathsExhausted,
            => return,
        }
    };

    const span = switch (discovered) {
        .absent => return,
        .found => |held| held,
    };

    configuration.pyproject_path = span;

    if (configuration.draft.target_version != null) return;

    configuration.pyproject_read(io, span);
}

pub fn pyproject_file_path(configuration: *const Configuration) ?[]const u8 {
    const span = configuration.pyproject_path orelse return null;
    const held = configuration.pyproject.path_of(span);

    assert(held.len > 0);

    return held;
}

fn pyproject_capacity(resolver: *const Resolver.Capacity) Resolver.Capacity {
    assert(resolver.path_bytes_max > 0);
    assert(resolver.config_bytes_max > 0);

    return .{
        .config_bytes_max = resolver.config_bytes_max,
        .extend_depth_max = 1,
        .path_bytes_max = resolver.path_bytes_max,
    };
}

fn pyproject_load(configuration: *Configuration, io: std.Io, options: *const Options) void {
    assert(!options.isolated);

    const raw = if (options.paths.empty()) "." else options.paths.get(0);
    const start = if (std.mem.eql(u8, raw, "-")) (options.stdin_filename orelse ".") else raw;
    const origin: Resolver.Origin = if (scylla.path.is_directory(io, start)) .directory else .file;

    configuration.pyproject_apply(io, start, origin);
}

fn pyproject_read_at(configuration: *Configuration, io: std.Io, located: []const u8) void {
    assert(located.len > 0);

    configuration.pyproject.clear();
    configuration.pyproject_path = null;

    const span = configuration.pyproject.record(located) catch |err| {
        switch (err) {
            error.AccessDenied,
            error.DepthExceeded,
            error.ExtendCycle,
            error.FileNotFound,
            error.FileTooBig,
            error.IsDirectory,
            error.NameTooLong,
            error.NotDirectory,
            error.PathEmpty,
            error.PathNotFound,
            error.PathTooLong,
            error.PathsExhausted,
            error.PermissionDenied,
            error.SymlinkLoop,
            error.UTF8Invalid,
            error.Unexpected,
            => return,
        }
    };

    configuration.pyproject_path = span;

    if (configuration.draft.target_version != null) return;

    configuration.pyproject_read(io, span);
}

fn pyproject_read(configuration: *Configuration, io: std.Io, span: Span) void {
    assert(span.length > 0);
    assert(configuration.draft.target_version == null);

    const file = pyproject_file_read(configuration, io, span) orelse return;
    if (!pyproject_document_parse(configuration, file.source)) return;

    const project = configuration.document.member(
        configuration.document.root(),
        "project",
    ) orelse return;

    if (configuration.document.kind_of(project) != .table) return;

    const requires = configuration.document.member(project, "requires-python") orelse return;
    const text = configuration.document.string_of(requires) orelse return;

    if (python_requirement.version_lowest(text)) |target_version| {
        configuration.draft.target_version = target_version;
    }
}

fn pyproject_file_read(configuration: *Configuration, io: std.Io, span: Span) ?Resolver.File {
    assert(span.length > 0);

    var chain = Resolver.Chain.init(&configuration.pyproject, io, span);

    assert(chain.remaining > 0);

    return chain.next() catch |err| switch (err) {
        error.AccessDenied,
        error.DepthExceeded,
        error.ExtendCycle,
        error.FileNotFound,
        error.FileTooBig,
        error.IsDirectory,
        error.NameTooLong,
        error.NotDirectory,
        error.PathEmpty,
        error.PathNotFound,
        error.PathTooLong,
        error.PathsExhausted,
        error.PermissionDenied,
        error.SymlinkLoop,
        error.UTF8Invalid,
        error.Unexpected,
        => null,
    };
}

fn pyproject_document_parse(configuration: *Configuration, source: []const u8) bool {
    assert(source.len <= configuration.storage.text.len);

    configuration.document.parse(
        configuration.storage,
        source,
        .{ .version = .v1_1 },
    ) catch |err| {
        switch (err) {
            error.ArrayInvalid,
            error.ArrayUnterminated,
            error.CharacterInvalid,
            error.CommentInvalid,
            error.DatetimeInvalid,
            error.DepthExceeded,
            error.EqualsMissing,
            error.EscapeInvalid,
            error.ExpressionInvalid,
            error.InlineTableInvalid,
            error.InlineTableUnterminated,
            error.KeyDuplicate,
            error.KeyInvalid,
            error.LinesExhausted,
            error.NewlineInvalid,
            error.NodesExhausted,
            error.NumberInvalid,
            error.StringInvalid,
            error.StringUnterminated,
            error.TableInvalid,
            error.TableRedefined,
            error.TableUnterminated,
            error.TextExhausted,
            error.UTF8Invalid,
            error.ValueInvalid,
            error.ValueMissing,
            => return false,
        }
    };

    assert(configuration.document.node_count > 0);

    return true;
}

pub fn read(
    configuration: *Configuration,
    io: std.Io,
    path: Span,
    registry: *const Registry,
) ReadError!void {
    assert(path.length > 0);
    assert(registry.count() > 0);

    try configuration.chain_collect(io, path);

    configuration.draft.root_set(scylla.path.directory_of(configuration.resolver.path_of(path)));

    var files = Resolver.Files.init(&configuration.resolver, io);

    assert(files.remaining == configuration.resolver.chain_count());

    for (0..files.remaining) |_| {
        configuration.reading = files.remaining - 1;

        const file = try files.next();

        configuration.draft.declaring_set(io, scylla.path.directory_of(file.path));

        try configuration.applied(file.source, registry);
    }
}

pub fn reload(
    configuration: *Configuration,
    io: std.Io,
    registry: *const Registry,
    options: *const Options,
) void {
    const located = configuration.path orelse return;
    const held = configuration.resolver.path_of(located);

    assert(held.len <= scylla.limits.path_bytes_max);

    var buffer: [scylla.limits.path_bytes_max]u8 = undefined;
    const path = buffer[0..held.len];

    @memcpy(path, held);
    configuration.resolver.clear();
    configuration.path = configuration.resolver.record(path) catch unreachable;

    configuration.resolve(io, configuration.path.?, registry) catch |err| {
        configuration.failure_report(err, path);
        configuration.draft.clear();
    };

    if (!configuration.draft.thresholds.validate()) configuration.draft.clear();

    if (configuration.pyproject_path) |pyproject_span| {
        const held_pyproject = configuration.pyproject.path_of(pyproject_span);
        var pyproject_buffer: [scylla.limits.path_bytes_max]u8 = undefined;
        const copied = pyproject_buffer[0..held_pyproject.len];

        @memcpy(copied, held_pyproject);
        configuration.pyproject_read_at(io, copied);
    }

    const applied_flags = configuration.flags_apply(io, registry, options, .{ .silent = true });

    assert(applied_flags);
}

pub fn reload_full(
    configuration: *Configuration,
    io: std.Io,
    registry: *const Registry,
    options: *const Options,
) void {
    assert(registry.count() > 0);

    configuration.reset();

    configuration.load(io, registry, options) catch {
        configuration.draft.clear();
        _ = configuration.flags_apply(io, registry, options, .{ .silent = true });
    };

    assert(configuration.draft.thresholds.validate());
}

pub fn load_discovered(
    configuration: *Configuration,
    io: std.Io,
    registry: *const Registry,
    start: []const u8,
    origin: Resolver.Origin,
) error{VersionUnsupported}!void {
    assert(registry.count() > 0);
    assert(start.len > 0);

    configuration.reset();

    const found = configuration.discover(io, start, origin) orelse return;

    configuration.load_from(io, found, registry, false) catch |err| switch (err) {
        error.ConfigUnreadable => unreachable,
        error.VersionUnsupported => return error.VersionUnsupported,
    };
}

pub fn file_path(configuration: *const Configuration) ?[]const u8 {
    const span = configuration.path orelse return null;
    const held = configuration.resolver.path_of(span);

    assert(held.len > 0);

    return held;
}

pub fn root(configuration: *const Configuration) []const u8 {
    const located = configuration.path orelse return "";
    const directory = scylla.path.directory_of(configuration.resolver.path_of(located));

    assert(directory.len > 0);
    assert(directory.len <= configuration.resolver.path_of(located).len);

    return directory;
}

fn load_rooted(
    configuration: *Configuration,
    io: std.Io,
    registry: *const Registry,
    options: *const Options,
) error{ ConfigUnreadable, VersionUnsupported }!void {
    assert(!options.isolated);

    if (options.config) |named| {
        const path = try configuration.path_recorded(named);

        return configuration.load_from(io, path, registry, true);
    }

    const path = configuration.path_discovered(io, options) orelse return;

    return configuration.load_from(io, path, registry, false);
}

fn load_from(
    configuration: *Configuration,
    io: std.Io,
    path: Span,
    registry: *const Registry,
    explicit: bool,
) error{ ConfigUnreadable, VersionUnsupported }!void {
    assert(path.length > 0);
    assert(configuration.path == null);

    configuration.path = path;

    configuration.resolve(io, path, registry) catch |err| {
        if (explicit) {
            if (is_unreadable_error(err)) {
                configuration.explicit_unreadable_report(err);

                return error.ConfigUnreadable;
            }
        }

        configuration.failure_report(err, configuration.resolver.path_of(path));

        if (configuration.version_unsupported(err)) return error.VersionUnsupported;

        configuration.draft.clear();

        return;
    };

    if (configuration.draft.thresholds.validate()) return;

    log.line("a configuration limit is zero; the defaults stand", .{});
    configuration.draft.clear();
}

fn is_unreadable_error(err: ReadError) bool {
    return switch (err) {
        error.ConfigInvalid, error.DepthExceeded, error.ExtendCycle, error.ExtendInvalid => false,
        error.AccessDenied,
        error.FileNotFound,
        error.FileTooBig,
        error.IsDirectory,
        error.NameTooLong,
        error.NotDirectory,
        error.PathEmpty,
        error.PathNotFound,
        error.PathTooLong,
        error.PathsExhausted,
        error.PermissionDenied,
        error.SymlinkLoop,
        error.UTF8Invalid,
        error.Unexpected,
        => true,
    };
}

fn explicit_unreadable_report(configuration: *const Configuration, err: ReadError) void {
    assert(is_unreadable_error(err));

    const named = scan.utf8_or(&.{
        .bytes = configuration.failed_path(),
        .fallback = "the configuration file",
    });

    const reason = read_error_reason(err);

    assert(reason.len > 0);

    log.line("error: cannot read configuration {s}: {s}", .{ named, reason });
}

fn read_error_reason(err: ReadError) []const u8 {
    return switch (err) {
        error.AccessDenied,
        error.FileNotFound,
        error.IsDirectory,
        error.NameTooLong,
        error.NotDirectory,
        error.PathNotFound,
        error.PermissionDenied,
        error.SymlinkLoop,
        error.Unexpected,
        => |sys_error| scylla.path.error_text(
            sys_error,
            scylla.path.platform_native,
        ) orelse @errorName(sys_error),
        error.ExtendInvalid => "extend must be a string path",
        error.FileTooBig => "the file is larger than tigerstyle-lsp reads",
        error.PathEmpty => "extend must not be an empty path",
        error.PathTooLong => "the path is longer than the path table holds",
        error.PathsExhausted => "the path table is full",
        error.UTF8Invalid => "the path is not valid UTF-8",
        error.ConfigInvalid, error.DepthExceeded, error.ExtendCycle => unreachable,
    };
}

fn version_unsupported(configuration: *const Configuration, err: ReadError) bool {
    const unsupported = switch (err) {
        error.ConfigInvalid => configuration.diagnostic().problem == .version_unsupported,
        else => false,
    };

    if (unsupported) assert(configuration.complaint.line > 0);

    return unsupported;
}

fn path_recorded(configuration: *Configuration, path: []const u8) error{ConfigUnreadable}!Span {
    return configuration.resolver.record(path) catch |err| {
        const named = scan.utf8_or(&.{ .bytes = path, .fallback = "the configuration file" });

        log.line("error: cannot read configuration {s}: {s}", .{
            named,
            read_error_reason(err),
        });

        return error.ConfigUnreadable;
    };
}

fn path_discovered(configuration: *Configuration, io: std.Io, options: *const Options) ?Span {
    assert(options.config == null);
    assert(!options.isolated);

    const raw = if (options.paths.empty()) "." else options.paths.get(0);
    const start = if (std.mem.eql(u8, raw, "-")) (options.stdin_filename orelse ".") else raw;
    const origin: Resolver.Origin = if (scylla.path.is_directory(io, start)) .directory else .file;

    return configuration.discover(io, start, origin);
}

fn search_failure(err: Resolver.CapacityError) []const u8 {
    const text: []const u8 = switch (err) {
        error.DepthExceeded => "the start lies more directories deep than the search climbs",
        error.FileTooBig => "a configuration it found is larger than tigerstyle-lsp reads",
        error.PathTooLong => "the start path is longer than the path table holds",
        error.PathsExhausted => "the path table is full",
    };

    assert(text.len > 0);
    assert(std.mem.startsWith(u8, text, "the ") or std.mem.startsWith(u8, text, "a "));

    return text;
}

fn resolve(
    configuration: *Configuration,
    io: std.Io,
    path: Span,
    registry: *const Registry,
) ReadError!void {
    assert(path.length > 0);

    configuration.draft.clear();

    return configuration.read(io, path, registry);
}

fn failure_report(configuration: *const Configuration, err: ReadError, path: []const u8) void {
    assert(path.len > 0);

    const fallback = "the configuration file";
    const failed = scan.utf8_or(&.{ .bytes = configuration.failed_path(), .fallback = fallback });

    switch (err) {
        error.ConfigInvalid => {
            const complaint = configuration.diagnostic();

            log.line("{s}:{d}: {s}", .{ failed, complaint.line, complaint.problem.text() });
        },
        error.DepthExceeded => log.line("{s} extends deeper than tigerstyle-lsp follows", .{
            scan.utf8_or(&.{ .bytes = path, .fallback = fallback }),
        }),
        error.ExtendCycle => log.line("{s} extends itself; the defaults stand", .{failed}),
        error.FileTooBig => log.line("{s} is larger than tigerstyle-lsp reads", .{failed}),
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
        => log.line("{s} could not be read: {s}; the defaults stand", .{
            failed,
            read_error_reason(err),
        }),
    }
}

pub fn failed_path(configuration: *const Configuration) []const u8 {
    assert(configuration.reading < configuration.resolver.chain_count());

    if (configuration.resolver.failure.length > 0) return configuration.resolver.diagnostic();
    return configuration.resolver.chain_at(configuration.reading);
}

fn chain_collect(configuration: *Configuration, io: std.Io, path: Span) ReadError!void {
    assert(path.length > 0);

    var chain = Resolver.Chain.init(&configuration.resolver, io, path);

    assert(chain.remaining > 0);

    for (0..chain.remaining + 1) |_| {
        if (!chain.pending()) return;

        configuration.reading = chain.read_count;

        const file = try chain.next();

        try configuration.parsed(file.source);

        switch (try extend_of(&configuration.document)) {
            .absent => return,
            .target => |target| try chain.extend(target),
        }
    }

    unreachable;
}

fn applied(
    configuration: *Configuration,
    source: []const u8,
    registry: *const Registry,
) error{ConfigInvalid}!void {
    assert(source.len <= configuration.storage.text.len);
    assert(registry.count() > 0);

    try configuration.parsed(source);

    configuration.draft.apply(&configuration.document, registry) catch |err| {
        const line = configuration.draft.line;

        assert(line > 0);

        configuration.complaint = .{ .column = 0, .line = line, .problem = .of(err) };

        return error.ConfigInvalid;
    };
}

fn parsed(configuration: *Configuration, source: []const u8) error{ConfigInvalid}!void {
    assert(source.len <= configuration.storage.text.len);

    configuration.document.parse(configuration.storage, source, .{ .version = .v1_1 }) catch |err| {
        const position = configuration.document.diagnostic;

        configuration.complaint = .{
            .column = position.column,
            .line = position.line,
            .problem = .{ .syntax = err },
        };

        return error.ConfigInvalid;
    };
}

fn document_capacity(resolver: *const Resolver.Capacity) toml.Capacity {
    assert(resolver.config_bytes_max > 0);

    return .{
        .line_count_max = null,
        .node_count_max = @divFloor(resolver.config_bytes_max, 2) + 2,
        .text_bytes_max = resolver.config_bytes_max,
    };
}

fn extend_of(document: *const toml.Document) error{ExtendInvalid}!Extend {
    const value = document.member(document.root(), Resolver.extend_key) orelse return .absent;
    const target = document.string_of(value) orelse return error.ExtendInvalid;

    return .{ .target = target };
}

fn flags_apply(
    configuration: *Configuration,
    io: std.Io,
    registry: *const Registry,
    options: *const Options,
    flag_log: FlagLog,
) bool {
    assert(registry.count() > 0);

    const draft = &configuration.draft;

    if (options.preview) draft.selection.preview.enabled = true;
    if (options.force_exclude) draft.force_exclude = true;
    if (options.lint_generated) draft.lint_generated = true;
    if (options.respect_gitignore) |respect| draft.respect_gitignore = respect;

    if (options.target_version) |target| {
        draft.target_version_set(target) catch {
            log.line(
                "error: invalid value '{s}' for '--target-version': expected py38 through py315",
                .{scan.utf8_or(&.{ .bytes = target, .fallback = "<value>" })},
            );

            return false;
        };
    }

    const thresholds_valid = thresholds_apply(options, draft);

    draft.declaring_set(io, ".");
    globs_apply(options, draft, flag_log);

    const valid = thresholds_valid and file_ignores_apply(options, registry, draft, flag_log);

    if (selectors_any_valid(options.select.const_slice(), registry)) {
        draft.selection.replace(.select);
    }

    if (selectors_any_valid(options.fixable.const_slice(), registry)) {
        draft.selection.replace(.fixable);
    }

    const pushes = [_]struct { []const []const u8, Selection.List }{
        .{ options.select.const_slice(), .select },
        .{ options.extend_select.const_slice(), .extend_select },
        .{ options.ignore.const_slice(), .ignore },
        .{ options.fixable.const_slice(), .fixable },
        .{ options.extend_fixable.const_slice(), .extend_fixable },
        .{ options.unfixable.const_slice(), .unfixable },
    };

    for (pushes) |push| {
        selectors_push(push[0], registry, &draft.selection, push[1], flag_log);
    }

    return valid;
}

fn selectors_any_valid(texts: []const []const u8, registry: *const Registry) bool {
    assert(texts.len <= std.math.maxInt(u32));
    assert(registry.count() > 0);

    for (texts) |text| {
        if (Selection.Selector.named(registry, text) != null) return true;
    }

    return false;
}

fn selectors_push(
    texts: []const []const u8,
    registry: *const Registry,
    selection: *Selection,
    list: Selection.List,
    flag_log: FlagLog,
) void {
    assert(texts.len <= std.math.maxInt(u32));
    assert(list != .external);

    for (texts) |text| {
        const selector = Selection.Selector.named(registry, text) orelse {
            flag_log.line("a selector on the command line names no rule: {s}", .{
                scan.utf8_or(&.{ .bytes = text, .fallback = "<selector>" }),
            });

            continue;
        };

        selection.push(list, selector) catch |err| switch (err) {
            error.SelectorsExhausted => {
                flag_log.line("more selectors than tigerstyle-lsp reserves", .{});
            },
        };
    }
}

fn file_ignores_apply(
    options: *const Options,
    registry: *const Registry,
    draft: *Draft,
    flag_log: FlagLog,
) bool {
    for (options.per_file_ignores.const_slice()) |entry| {
        const shown = scan.utf8_or(&.{ .bytes = entry, .fallback = "<value>" });

        const split = std.mem.findScalarLast(u8, entry, ':') orelse {
            log.line(
                "error: invalid value '{s}' for '--per-file-ignores': expected <pattern>:<rules>",
                .{shown},
            );

            return false;
        };

        const pattern = scan.trim_ascii(entry[0..split]);

        const codes = file_ignore_codes(
            &.{ .entry = entry, .names_text = entry[split + 1 ..] },
            registry,
            flag_log,
        );

        draft.file_ignore_add(pattern, codes) catch |err| switch (err) {
            error.TooMany => {
                flag_log.line("more per-file exemptions than tigerstyle-lsp reserves ({s})", .{
                    shown,
                });
            },
            error.ValueKind => {
                flag_log.line("a per-file exemption is skipped: the pattern is empty ({s})", .{
                    shown,
                });
            },
            error.BraceTooDeep,
            error.BraceUnclosed,
            error.BytesExhausted,
            error.ClassUnclosed,
            error.ClassesExhausted,
            error.DoubleStarComponent,
            error.Empty,
            error.EscapeUnfinished,
            error.PatternsExhausted,
            error.VariantsExhausted,
            => |glob_error| flag_log.line("a per-file exemption is skipped: {s} ({s})", .{
                scylla.glob.message(glob_error),
                shown,
            }),
        };
    }

    return true;
}

fn file_ignore_codes(
    options: *const struct { entry: []const u8, names_text: []const u8 },
    registry: *const Registry,
    flag_log: FlagLog,
) CodeSet {
    assert(options.entry.len > options.names_text.len);
    assert(registry.count() > 0);

    var codes: CodeSet = .empty;
    var empty_logged = false;
    var names = std.mem.splitAny(u8, options.names_text, "|,");

    for (0..options.names_text.len + 1) |_| {
        const name = scan.trim_ascii(names.next() orelse break);

        if (name.len == 0) {
            if (empty_logged) continue;

            flag_log.line("a per-file selector names no rule: it is empty ({s})", .{
                scan.utf8_or(&.{ .bytes = options.entry, .fallback = "<value>" }),
            });

            empty_logged = true;

            continue;
        }

        const selector = Selection.Selector.named(registry, name) orelse {
            flag_log.line("a per-file selector names no rule: {s}", .{
                scan.utf8_or(&.{ .bytes = name, .fallback = "<selector>" }),
            });

            continue;
        };

        for (registry.slice(), 0..) |*rule, rule_index| {
            if (selector.matches(rule.code)) codes.insert(@intCast(rule_index));
        }
    }

    assert(names.index == null);

    return codes;
}

fn thresholds_apply(options: *const Options, draft: *Draft) bool {
    for (options.thresholds.const_slice()) |threshold| {
        const value = Options.positive_decimal_parse(threshold.value) orelse {
            threshold_invalid_log(&.{ .key = threshold.key, .value = threshold.value });

            return false;
        };

        draft.threshold_set(threshold.key, value) catch |err| switch (err) {
            error.KeyUnknown, error.ValueZero => {
                threshold_invalid_log(&.{ .key = threshold.key, .value = threshold.value });

                return false;
            },
        };
    }

    return true;
}

fn threshold_invalid_log(options: *const struct { key: []const u8, value: []const u8 }) void {
    assert(options.key.len > 0);
    assert(options.value.len <= std.math.maxInt(u32));

    log.line("error: invalid value '{s}' for '{s}': expected a positive integer", .{
        scan.utf8_or(&.{ .bytes = options.value, .fallback = "<value>" }),
        scan.utf8_or(&.{ .bytes = options.key, .fallback = "<threshold>" }),
    });
}

fn globs_apply(options: *const Options, draft: *Draft, flag_log: FlagLog) void {
    const lists = [_]struct { []const []const u8, Draft.Target }{
        .{ options.includes.const_slice(), .include },
        .{ options.extend_includes.const_slice(), .extend_include },
        .{ options.excludes.const_slice(), .extend_exclude },
    };

    for (lists) |list| {
        for (list[0]) |text| glob_list_apply(text, list[1], draft, flag_log);
    }
}

fn glob_list_apply(
    text: []const u8,
    target: Draft.Target,
    draft: *Draft,
    flag_log: FlagLog,
) void {
    assert(text.len <= std.math.maxInt(u32));
    assert(target != .exclude);

    var parts = std.mem.splitScalar(u8, text, ',');

    for (0..text.len + 1) |_| {
        const pattern = scan.trim_ascii(parts.next() orelse break);
        if (pattern.len == 0) continue;
        if (target == .include) draft.include_replaced = true;

        draft.glob_add(pattern, target) catch |err| switch (err) {
            error.TooMany, error.ValueKind => {
                flag_log.line("more patterns than tigerstyle-lsp reserves", .{});
            },
            error.BraceTooDeep,
            error.BraceUnclosed,
            error.BytesExhausted,
            error.ClassUnclosed,
            error.ClassesExhausted,
            error.DoubleStarComponent,
            error.Empty,
            error.EscapeUnfinished,
            error.PatternsExhausted,
            error.VariantsExhausted,
            => |glob_error| flag_log.line("a pattern is skipped: {s} ({s})", .{
                scylla.glob.message(glob_error),
                scan.utf8_or(&.{ .bytes = pattern, .fallback = "<pattern>" }),
            }),
        };
    }

    assert(parts.index == null);
}

test read {
    var fixture: Fixture = undefined;

    try fixture.init();
    defer fixture.deinit();

    const draft = &fixture.configuration.draft;

    try fixture.seed(&.{
        .name = "base.toml",
        .text = "line_length_max = 90\nfunction_lines_max = 50\n",
    });

    try fixture.seed(&.{
        .name = "tigerstyle.toml",
        .text = "extend = \"base.toml\"\nline_length_max = 80\n",
    });

    try fixture.resolved("tigerstyle.toml");
    try std.testing.expectEqual(@as(u32, 80), draft.thresholds.line_length_max);
    try std.testing.expectEqual(@as(u32, 50), draft.thresholds.function_lines_max);
    try std.testing.expectEqual(@as(u32, 2), fixture.configuration.resolver.chain_count());
}

const Fixture = struct {
    configuration: Configuration,
    registry: Registry,
    root_bytes: [scylla.limits.path_bytes_max]u8,
    root_length: usize,
    temporary: std.testing.TmpDir,

    fn init(fixture: *Fixture) !void {
        const gpa = std.testing.allocator;

        fixture.temporary = std.testing.tmpDir(.{ .iterate = false });
        errdefer fixture.temporary.cleanup();

        fixture.root_length = try fixture.temporary.dir.realPath(
            std.testing.io,
            &fixture.root_bytes,
        );

        fixture.registry = try catalog.registry_initialize(gpa);
        errdefer fixture.registry.deinit(gpa);

        fixture.configuration = try .init(gpa, &Limits.default.configuration());

        assert(fixture.root_length > 0);
        assert(fixture.configuration.path == null);
    }

    fn deinit(fixture: *Fixture) void {
        const gpa = std.testing.allocator;

        fixture.configuration.deinit(gpa);
        fixture.registry.deinit(gpa);
        fixture.temporary.cleanup();
    }

    fn recorded(fixture: *Fixture, name: []const u8) !Span {
        assert(name.len > 0);
        assert(fixture.root_length > 0);

        var path_bytes: [scylla.limits.path_bytes_max]u8 = undefined;
        const root_path = fixture.root_bytes[0..fixture.root_length];
        const path = try std.mem.print(&path_bytes, "{s}/{s}", .{ root_path, name });

        fixture.configuration.resolver.clear();

        return fixture.configuration.resolver.record(path);
    }

    fn resolved(fixture: *Fixture, name: []const u8) !void {
        assert(name.len > 0);

        const span = try fixture.recorded(name);

        return fixture.configuration.resolve(std.testing.io, span, &fixture.registry);
    }

    fn seed(
        fixture: *Fixture,
        options: *const struct { name: []const u8, text: []const u8 },
    ) !void {
        assert(options.name.len > 0);
        assert(options.text.len > 0);

        try fixture.temporary.dir.writeFile(std.testing.io, .{
            .sub_path = options.name,
            .data = options.text,
        });
    }
};

test diagnostic {
    var fixture: Fixture = undefined;

    try fixture.init();
    defer fixture.deinit();

    try fixture.seed(&.{
        .name = "tigerstyle.toml",
        .text = "line_length_max = 80\nnonsense = 1\n",
    });

    const outcome = fixture.resolved("tigerstyle.toml");

    try std.testing.expectError(error.ConfigInvalid, outcome);

    const complaint = fixture.configuration.diagnostic();

    try std.testing.expectEqual(Problem.key_unknown, complaint.problem);
    try std.testing.expectEqual(@as(u32, 2), complaint.line);
    try std.testing.expectEqual(@as(u32, 0), complaint.column);
}

test "a syntax failure is a complaint at its column" {
    var fixture: Fixture = undefined;

    try fixture.init();
    defer fixture.deinit();

    try fixture.seed(&.{ .name = "tigerstyle.toml", .text = "line_length_max =\n" });

    const outcome = fixture.resolved("tigerstyle.toml");

    try std.testing.expectError(error.ConfigInvalid, outcome);

    const complaint = fixture.configuration.diagnostic();
    const expected: Problem = .{ .syntax = error.ValueMissing };

    try std.testing.expectEqual(expected, complaint.problem);
    try std.testing.expectEqual(@as(u32, 1), complaint.line);
    try std.testing.expectEqual(@as(u32, 18), complaint.column);
}

test "the extend key is read from the top level only" {
    const Document = toml.DocumentType(.{
        .line_count_max = null,
        .node_count_max = 64,
        .text_bytes_max = 256,
    });

    var document: Document = undefined;

    try document.parse("select = [\"GL\"]\nextend = \"../base.toml\"\n", .{ .version = .v1_1 });

    const base = try extend_of(&document.base);

    try std.testing.expectEqualStrings("../base.toml", base.target);
    try document.parse("[tool]\nextend = \"x\"\n", .{ .version = .v1_1 });
    try std.testing.expect(try extend_of(&document.base) == .absent);
    try document.parse("extend = 3\n", .{ .version = .v1_1 });
    try std.testing.expectError(error.ExtendInvalid, extend_of(&document.base));
    try document.parse("extend = \"a\\tb\"\n", .{ .version = .v1_1 });

    const tabbed = try extend_of(&document.base);

    try std.testing.expectEqualStrings("a\tb", tabbed.target);
    try document.parse("x = 1\n", .{ .version = .v1_1 });
    try std.testing.expect(try extend_of(&document.base) == .absent);
}

test "an extend that names itself is a cycle and a missing extend is unreadable" {
    var fixture: Fixture = undefined;

    try fixture.init();
    defer fixture.deinit();

    try fixture.seed(&.{ .name = "loop.toml", .text = "extend = \"loop.toml\"\n" });
    try fixture.seed(&.{ .name = "dangling.toml", .text = "extend = \"absent.toml\"\n" });

    const cycle = fixture.resolved("loop.toml");

    try std.testing.expectError(error.ExtendCycle, cycle);

    const missing = fixture.resolved("dangling.toml");

    try std.testing.expectError(error.FileNotFound, missing);
}

test "a resolve clears what the draft held and a read keeps it" {
    var fixture: Fixture = undefined;

    try fixture.init();
    defer fixture.deinit();

    const draft = &fixture.configuration.draft;

    try fixture.seed(&.{ .name = "tigerstyle.toml", .text = "line_length_max = 80\n" });
    try draft.threshold_set("parameters_max", 3);
    try fixture.resolved("tigerstyle.toml");
    try std.testing.expectEqual(@as(u32, 7), draft.thresholds.parameters_max);
    try draft.threshold_set("parameters_max", 3);

    const span = try fixture.recorded("tigerstyle.toml");

    try fixture.configuration.read(std.testing.io, span, &fixture.registry);
    try std.testing.expectEqual(@as(u32, 3), draft.thresholds.parameters_max);
    try std.testing.expectEqual(@as(u32, 80), draft.thresholds.line_length_max);
}

test "an extend that cannot be read is named by its own path" {
    var fixture: Fixture = undefined;

    try fixture.init();
    defer fixture.deinit();

    try fixture.seed(&.{ .name = "tigerstyle.toml", .text = "extend = \"../absent.toml\"\n" });

    const outcome = fixture.resolved("tigerstyle.toml");

    try std.testing.expectError(error.FileNotFound, outcome);

    const unread = fixture.configuration.failed_path();
    const fixture_root = fixture.root_bytes[0..fixture.root_length];
    const parent = scylla.path.directory_of(fixture_root);

    try std.testing.expect(std.mem.startsWith(u8, unread, parent));
    try std.testing.expect(std.mem.endsWith(u8, unread, "/absent.toml"));
    try std.testing.expect(!std.mem.startsWith(u8, unread, fixture_root));
}

test "pyproject requires-python sets target version unless tigerstyle overrides it" {
    var fixture: Fixture = undefined;

    try fixture.init();
    defer fixture.deinit();

    try fixture.seed(&.{
        .name = "pyproject.toml",
        .text = "[project]\nname = \"demo\"\nrequires-python = \">=3.9\"\n",
    });

    const fixture_root = fixture.root_bytes[0..fixture.root_length];

    fixture.configuration.pyproject_apply(std.testing.io, fixture_root, .directory);

    const inferred = fixture.configuration.draft.settings(null, &fixture.registry);

    try std.testing.expectEqual(
        scylla.Front.Options.PythonVersion.py39,
        inferred.python_version,
    );

    try fixture.seed(&.{ .name = "tigerstyle.toml", .text = "target_version = \"py311\"\n" });
    try fixture.resolved("tigerstyle.toml");

    fixture.configuration.pyproject_apply(std.testing.io, fixture_root, .directory);

    const overridden = fixture.configuration.draft.settings(null, &fixture.registry);

    try std.testing.expectEqual(
        scylla.Front.Options.PythonVersion.py311,
        overridden.python_version,
    );
}
