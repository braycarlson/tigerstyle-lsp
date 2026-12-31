const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const atomic_write = @import("atomic_write.zig");
const cache_module = @import("cache.zig");
const cli = @import("../config.zig").options;
const jsx = @import("../linter.zig").jsx;
const jsx_suppress = @import("jsx_suppress.zig");
const languages = @import("../linter.zig").languages;
const scan = scylla.scan;
const timing = @import("../linter.zig").timing;
const Analysis = @import("../rules.zig").Analysis;
const Baseline = scylla.Baseline;
const Buffer = scylla.Buffer;
const Cache = scylla.Cache;
const CodeSet = scylla.rule.CodeSet;
const Configuration = @import("../config.zig").Configuration;
const Diagnostic = scylla.Diagnostics.Diagnostic;
const Discovery = @import("../config.zig").Discovery;
const Document = @import("../linter.zig").Document;
const Draft = @import("../config.zig").Draft;
const Environment = std.process.Environ.Map;
const Facts = scylla.path.Stat;
const Fixes = scylla.Fixes;
const Grammar = @import("../linter.zig").Grammar;
const Language = scylla.Language;
const Limits = @import("../limits.zig");
const Log = @import("log.zig");
const Options = cli.Options;
const Parallel = @import("parallel.zig");
const Piped = @import("piped.zig");
const Reporter = @import("reporter.zig");
const Rules = @import("../rules.zig");
const Settings = @import("../linter.zig").Settings;
const Watch = @import("watch.zig");
const Workspace = @import("workspace.zig");
const rule_count_max = scylla.limits.rule_count_max;

analysis: Analysis,
applied_fixes: scylla.ArrayType(AppliedFix),
baseline: Baseline,
baseline_partial: bool,
baseline_path: Buffer,
baseline_paths: Buffer,
baseline_unreadable: bool,
cache: ?Cache,
configuration: Configuration,
counts: [rule_count_max]u32,
discovery: Discovery,
document: Document,
exit_non_zero_on_fix: bool,
exit_zero: bool,
file_baseline_paths: scylla.ArrayType([]const u8),
file_drafts: scylla.ArrayType(*Draft),
file_ignores: scylla.ArrayType(CodeSet),
file_project_paths: scylla.ArrayType([]const u8),
file_roots: scylla.ArrayType([]const u8),
filtering: bool,
fixable_counts: [rule_count_max]u32,
fixable_safe: u32,
fixable_unsafe: u32,
fixed: u32,
ignores: Workspace.Ignores,
io: std.Io,
language: ?Language,
limits: *const Limits,
log: Log,
mode: Repair,
options: *const Options,
original: Buffer,
output: Reporter,
parallel: ?Parallel,
piped: Piped,
previous: Buffer,
project_paths: Buffer,
recorded_baseline: ?Baseline,
recording: bool,
rules: Rules,
scratch: Buffer,
selected: scylla.ArrayType(u32),
settings: Settings,
show_fixes: bool,
statistics: bool,
stdin: Buffer,
stdin_written: bool,
timings: bool,
unsafe_fixes: bool,
watch: ?Watch,
working_directory: Buffer,
workspace: Workspace,

const Lint = @This();

pub const Repair = enum {
    diff,
    fix,
    fix_only,
    report,
    suppress,
};

pub const Error = std.mem.Allocator.Error || Configuration.LoadError || Reporter.Error;

const AppliedFix = struct {
    count: u32,
    file_index: u32,
    rule_index: u32,
};

const CountRow = struct {
    code: []const u8,
    count: u32,
    name: []const u8,

    fn order(_: void, left: CountRow, right: CountRow) bool {
        if (left.count != right.count) return left.count > right.count;
        return std.mem.order(u8, left.code, right.code) == .lt;
    }
};

const Drainer = struct {
    lint: *Lint,
    progress: *Progress,

    pub fn drain(drainer: *Drainer) bool {
        return drainer.lint.drained(drainer.progress);
    }
};

const Progress = struct {
    cursor: u32,
    tally: Tally,
};

const Ranked = struct {
    index: u32,
    nanoseconds: u64,

    fn slower(_: void, left: Ranked, right: Ranked) bool {
        return left.nanoseconds > right.nanoseconds;
    }
};

const Tally = struct {
    failures: u32,
    findings: u32,
};

const read_buffer_bytes: u32 = 1 << 12;
const rule_rank_max: u32 = 10;

pub fn init(
    lint: *Lint,
    gpa: std.mem.Allocator,
    io: std.Io,
    options: *const Options,
    limits: *const Limits,
    environment: *const Environment,
) Error!void {
    assert(options.mode == .lint);
    assert(!options.paths.empty());
    assert(!options.show_files);
    assert(!options.show_settings);

    lint.io = io;
    lint.limits = limits;
    lint.log = .{ .silent = options.silent };
    lint.options = options;
    lint.mode = repair_of(options);
    lint.piped = .{ .log = lint.log, .state = .unread };
    lint.stdin_written = stdin_written_of(options);
    lint.exit_zero = options.exit_zero;
    lint.exit_non_zero_on_fix = options.exit_non_zero_on_fix;
    lint.unsafe_fixes = options.unsafe_fixes;
    lint.show_fixes = options.show_fixes;
    lint.statistics = options.statistics;
    lint.timings = options.timings;
    lint.filtering = options.baseline != null;
    lint.recording = options.write_baseline != null;
    lint.recorded_baseline = null;
    lint.baseline_partial = false;
    lint.baseline_unreadable = false;
    lint.counts = @splat(0);
    lint.fixable_counts = @splat(0);
    lint.fixable_safe = 0;
    lint.fixable_unsafe = 0;
    lint.fixed = 0;
    lint.cache = null;
    lint.parallel = null;
    lint.watch = null;

    lint.rules = try .init(gpa);

    try lint.configure(gpa, options);
    lint.language_ignored_warn(options);
    try lint.walk(gpa, options, environment);

    assert(lint.workspace.count() <= limits.workspace_file_count_max);

    if (options.watch) try lint.discovery.reserve_all(gpa, limits);

    try lint.configurations_assign(gpa, options);
    try lint.cache_reserve(gpa, options, environment);
    try lint.reserve(gpa, options, environment);
    try lint.parallel_reserved(gpa);

    if (options.watch) {
        var capacity = limits.watch();

        capacity.config_count_max *= Discovery.configuration_count_max + 1;
        lint.watch = try Watch.init(gpa, capacity);
    }
}

fn cached(options: *const Options) bool {
    if (options.no_cache) return false;
    if (options.watch) return false;
    if (repair_of(options) != .report) return false;

    for (options.paths.const_slice()) |path| {
        if (std.mem.eql(u8, path, "-")) return false;
    }

    return true;
}

fn configure(lint: *Lint, gpa: std.mem.Allocator, options: *const Options) Error!void {
    assert(lint.rules.count() > 0);

    lint.configuration = try .init(gpa, &lint.limits.configuration());

    try lint.configuration.load(lint.io, &lint.rules.registry, options);

    lint.settings = lint.configuration.draft.settings(null, &lint.rules.registry);
}

fn walk(
    lint: *Lint,
    gpa: std.mem.Allocator,
    options: *const Options,
    environment: *const Environment,
) Error!void {
    lint.workspace = try .init(gpa, &lint.limits.workspace());
    lint.workspace.log = lint.log;
    lint.ignores = try .init(gpa, lint.limits.ignores());
    lint.discovery = try .init(gpa, lint.limits, options);
    lint.ignores.base_resolve(lint.io);
    lint.ignores.excludes_resolve(lint.io, lint.log, environment);

    const discovered: Workspace.Discovered = .{
        .context = lint.discovery_context(options),
        .discovery = &lint.discovery,
        .gpa = gpa,
    };

    lint.ignores.apply(&lint.configuration.draft, lint.configuration.root());
    try lint.workspace.collect(lint.io, options.paths.const_slice(), &lint.ignores, &discovered);

    assert(lint.workspace.count() <= lint.limits.workspace_file_count_max);
}

fn language_ignored_warn(lint: *const Lint, options: *const Options) void {
    assert(options.mode == .lint);
    assert(!options.paths.empty());

    if (options.language == null) return;

    for (options.paths.const_slice()) |path| {
        if (!std.mem.eql(u8, path, "-")) {
            lint.log.line(
                "--language applies only to standard input and is ignored for file paths",
                .{},
            );

            return;
        }
    }
}

fn discovery_context(lint: *Lint, options: *const Options) Discovery.Context {
    return .{
        .io = lint.io,
        .limits = lint.limits,
        .options = options,
        .registry = &lint.rules.registry,
        .root = &lint.configuration,
    };
}

fn configurations_assign(lint: *Lint, gpa: std.mem.Allocator, options: *const Options) Error!void {
    const file_count = lint.workspace.count();
    const file_capacity = if (options.watch)
        lint.limits.workspace_file_count_max
    else
        @max(file_count, 1);

    lint.file_drafts = try .init(gpa, file_capacity);
    lint.file_roots = try .init(gpa, file_capacity);
    lint.working_directory = try .init(gpa, lint.limits.path_bytes_max);

    lint.working_directory_read();
    try lint.file_drafts_populate(gpa, options);
    try lint.project_paths_assign(gpa, options);
    try lint.baseline_paths_assign(gpa, options);

    assert(lint.file_drafts.count() == file_count);
    assert(lint.file_project_paths.count() == file_count);
    assert(lint.file_roots.count() == file_count);
}

fn file_drafts_populate(
    lint: *Lint,
    gpa: ?std.mem.Allocator,
    options: *const Options,
) Discovery.Error!void {
    if (gpa == null) assert(options.watch);

    const file_count = lint.workspace.count();
    const context = lint.discovery_context(options);

    lint.file_drafts.clear();
    lint.file_roots.clear();
    lint.draft_bases_apply();

    var directory_previous: ?[]const u8 = null;
    var previous: *Configuration = &lint.configuration;
    var root_previous: []const u8 = "";

    for (0..file_count) |index| {
        const path = lint.workspace.path(@intCast(index));
        const spelled = lint.spelled_path(@intCast(index), options);
        const named = if (spelled.len == 0) path else spelled;
        const piped = std.mem.eql(u8, named, "-");
        const directory: ?[]const u8 = if (piped) null else scylla.path.directory_of(named);

        if (!directories_same(&.{ .current = directory, .previous = directory_previous })) {
            previous = try lint.discovery.found(gpa, &context, named, .file);
            previous.draft.base_set(lint.working_directory.const_slice());
            root_previous = lint.root_of(previous, options, path);
        }

        directory_previous = directory;

        lint.file_drafts.push(&previous.draft);
        lint.file_roots.push(root_previous);
    }

    assert(lint.file_drafts.count() == file_count);
    assert(lint.file_roots.count() == file_count);
}

fn draft_bases_apply(lint: *Lint) void {
    const base = lint.working_directory.const_slice();

    assert(base.len <= lint.limits.path_bytes_max);

    lint.configuration.draft.base_set(base);

    for (lint.discovery.configurations.slice()) |*held| held.draft.base_set(base);
}

fn baseline_paths_assign(lint: *Lint, gpa: std.mem.Allocator, options: *const Options) Error!void {
    const file_count = lint.workspace.count();

    assert(lint.file_drafts.count() == file_count);
    assert(lint.file_project_paths.count() == file_count);

    if (!lint.filtering) {
        if (!lint.recording) {
            lint.file_baseline_paths = try .init(gpa, 1);
            lint.baseline_paths = try .init(gpa, 1);

            return;
        }
    }

    var directory_buffer: [scylla.limits.path_bytes_max]u8 = undefined;
    const baseline_directory = lint.baseline_directory_of(options, &directory_buffer);
    var path_buffer: [scylla.limits.path_bytes_max]u8 = undefined;
    var text_bytes: u32 = 0;

    for (0..file_count) |index| {
        const held = lint.baseline_path_of(
            @intCast(index),
            options,
            baseline_directory,
            &path_buffer,
        );

        text_bytes += @intCast(held.len);
    }

    const file_capacity = if (options.watch)
        lint.limits.workspace_file_count_max
    else
        @max(file_count, 1);

    const capacity_bytes = if (options.watch)
        @max(lint.limits.workspace_bytes_max, text_bytes)
    else
        @max(text_bytes, 1);

    lint.file_baseline_paths = try .init(gpa, file_capacity);
    lint.baseline_paths = try .init(gpa, capacity_bytes);

    lint.baseline_paths_populate(options);

    assert(lint.file_baseline_paths.count() == file_count);
    assert(lint.baseline_paths.count() == text_bytes);
}

fn baseline_paths_populate(lint: *Lint, options: *const Options) void {
    const file_count = lint.workspace.count();

    assert(lint.file_drafts.count() == file_count);
    assert(lint.file_project_paths.count() == file_count);

    if (!lint.filtering) {
        if (!lint.recording) return;
    }

    lint.file_baseline_paths.clear();
    lint.baseline_paths.clear();

    var directory_buffer: [scylla.limits.path_bytes_max]u8 = undefined;
    const baseline_directory = lint.baseline_directory_of(options, &directory_buffer);
    var path_buffer: [scylla.limits.path_bytes_max]u8 = undefined;

    for (0..file_count) |index| {
        const held = lint.baseline_path_of(
            @intCast(index),
            options,
            baseline_directory,
            &path_buffer,
        );

        const span = lint.baseline_paths.intern(held) catch |err| switch (err) {
            error.Overflow => {
                lint.file_baseline_paths.push(lint.workspace.path(@intCast(index)));

                continue;
            },
        };

        lint.file_baseline_paths.push(lint.baseline_paths.slice_of(span));
    }

    assert(lint.file_baseline_paths.count() == file_count);
}

fn baseline_directory_of(
    lint: *const Lint,
    options: *const Options,
    buffer: *[scylla.limits.path_bytes_max]u8,
) []const u8 {
    assert(lint.filtering or lint.recording);

    const file_argument = options.baseline orelse options.write_baseline orelse return "";
    if (file_argument.len == 0) return "";

    const base = lint.working_directory.const_slice();

    const length = absolute_into(
        buffer,
        &.{ .base = base, .relative = file_argument },
    ) catch |err| switch (err) {
        error.Overflow => return "",
    };

    return scylla.path.directory_of(buffer[0..length]);
}

fn baseline_path_of(
    lint: *const Lint,
    index: u32,
    options: *const Options,
    baseline_directory: []const u8,
    buffer: *[scylla.limits.path_bytes_max]u8,
) []const u8 {
    assert(index < lint.workspace.count());
    assert(index < lint.file_project_paths.count());

    const spelled = lint.spelled_path(index, options);
    const raw = if (spelled.len > 0) spelled else lint.workspace.path(index);
    const project = lint.file_project_paths.get(index);
    const configured = !lint.file_drafts.get(index).paths.root.empty();

    if (configured) {
        if (project.len > 0) return project;
    }

    const joins = baseline_directory.len > 0 and spelled.len > 0;

    if (joins) {
        var joined: [scylla.limits.path_bytes_max]u8 = undefined;

        if (absolute_into(&joined, &.{
            .base = lint.working_directory.const_slice(),
            .relative = spelled,
        })) |length| {
            const absolute = joined[0..length];

            if (scylla.path.contains(&.{ .directory = baseline_directory, .path = absolute })) {
                const relative_length = scylla.path.relative_into(
                    buffer,
                    &.{ .directory = baseline_directory, .path = absolute },
                ) catch |err| switch (err) {
                    error.Overflow => 0,
                };

                if (relative_length > 0) return buffer[0..relative_length];
            }
        } else |err| switch (err) {
            error.Overflow => {},
        }
    }

    if (project.len > 0) return project;

    const length = scylla.path.normalised_into(buffer, raw) catch |err| switch (err) {
        error.Overflow => return raw,
    };

    return buffer[0..length];
}

fn project_paths_assign(lint: *Lint, gpa: std.mem.Allocator, options: *const Options) Error!void {
    const file_count = lint.workspace.count();

    assert(lint.file_roots.count() == file_count);

    var root_buffer: [scylla.limits.path_bytes_max]u8 = undefined;
    var path_buffer: [scylla.limits.path_bytes_max]u8 = undefined;
    var text_bytes: u32 = 0;

    for (0..file_count) |index| {
        const spelled = lint.spelled_path(@intCast(index), options);
        const root = lint.file_roots.get(@intCast(index));

        const project_path = lint.project_path_of(&.{
            .path = spelled,
            .path_buffer = &path_buffer,
            .root = root,
            .root_buffer = &root_buffer,
        });

        text_bytes += @intCast(project_path.len);
    }

    const file_capacity = if (options.watch)
        lint.limits.workspace_file_count_max
    else
        @max(file_count, 1);

    const capacity_bytes = if (options.watch)
        @max(lint.limits.workspace_bytes_max, text_bytes)
    else
        @max(text_bytes, 1);

    lint.file_project_paths = try .init(gpa, file_capacity);
    lint.project_paths = try .init(gpa, capacity_bytes);

    lint.project_paths_populate(options);

    assert(lint.project_paths.count() == text_bytes);
}

fn project_paths_populate(lint: *Lint, options: *const Options) void {
    const file_count = lint.workspace.count();

    assert(lint.file_roots.count() == file_count);

    lint.file_project_paths.clear();
    lint.project_paths.clear();

    var root_buffer: [scylla.limits.path_bytes_max]u8 = undefined;
    var path_buffer: [scylla.limits.path_bytes_max]u8 = undefined;

    for (0..file_count) |index| {
        const spelled = lint.spelled_path(@intCast(index), options);
        const root = lint.file_roots.get(@intCast(index));

        const project_path = lint.project_path_of(&.{
            .path = spelled,
            .path_buffer = &path_buffer,
            .root = root,
            .root_buffer = &root_buffer,
        });

        if (project_path.len == 0) {
            lint.file_project_paths.push("");

            continue;
        }

        const span = lint.project_paths.intern(project_path) catch |err| switch (err) {
            error.Overflow => {
                lint.file_project_paths.push("");

                continue;
            },
        };

        lint.file_project_paths.push(lint.project_paths.slice_of(span));
    }

    assert(lint.file_project_paths.count() == file_count);
}

fn spelled_path(lint: *const Lint, index: u32, options: *const Options) []const u8 {
    assert(index < lint.workspace.count());

    const path = lint.workspace.path(index);

    if (!std.mem.eql(u8, path, "-")) return path;
    return options.stdin_filename orelse "";
}

fn absolute_into(target: []u8, parts: *const scylla.path.Join) error{Overflow}!u32 {
    assert(target.len <= std.math.maxInt(u32));
    assert(parts.relative.len > 0);

    var joined: [scylla.limits.path_bytes_max]u8 = undefined;
    const length = try scylla.path.join(&joined, parts);

    return scylla.path.normalised_into(target, joined[0..length]);
}

fn project_path_of(
    lint: *const Lint,
    options: *const struct {
        path: []const u8,
        path_buffer: []u8,
        root: []const u8,
        root_buffer: []u8,
    },
) []const u8 {
    assert(options.root_buffer.len == options.path_buffer.len);
    assert(options.root.len <= std.math.maxInt(u32));
    assert(options.path.len <= std.math.maxInt(u32));

    if (options.root.len == 0) return "";
    if (options.path.len == 0) return "";

    const base = lint.working_directory.const_slice();
    const root_parts: scylla.path.Join = .{ .base = base, .relative = options.root };
    const path_parts: scylla.path.Join = .{ .base = base, .relative = options.path };

    const root_length = absolute_into(options.root_buffer, &root_parts) catch |err| {
        switch (err) {
            error.Overflow => return "",
        }
    };

    const path_length = absolute_into(options.path_buffer, &path_parts) catch |err| {
        switch (err) {
            error.Overflow => return "",
        }
    };

    const absolute_root = scylla.path.trimmed(options.root_buffer[0..root_length]);
    const absolute_path = options.path_buffer[0..path_length];

    if (!scylla.path.contains(&.{ .directory = absolute_root, .path = absolute_path })) return "";

    const below = std.mem.trimStart(u8, absolute_path[absolute_root.len..], "/\\");

    assert(below.len < absolute_path.len);

    return below;
}

fn directories_same(options: *const struct { current: ?[]const u8, previous: ?[]const u8 }) bool {
    if (options.previous) |directory| assert(directory.len > 0);
    if (options.current) |directory| assert(directory.len > 0);

    const held = options.previous orelse return false;
    const wanted = options.current orelse return false;

    return std.mem.eql(u8, held, wanted);
}

fn working_directory_read(lint: *Lint) void {
    assert(lint.working_directory.empty());

    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;

    const length = std.Io.Dir.cwd().realPath(lint.io, &buffer) catch {
        lint.log.line(
            "the working directory could not be resolved; test paths are read whole",
            .{},
        );

        return;
    };

    lint.working_directory.push(buffer[0..length]) catch |err| switch (err) {
        error.Overflow => lint.log.line("the working directory does not fit the path buffer", .{}),
    };
}

fn root_of(
    lint: *const Lint,
    configuration: *const Configuration,
    options: *const Options,
    path: []const u8,
) []const u8 {
    assert(path.len > 0);

    const working_directory = lint.working_directory.const_slice();

    if (configuration.file_path() != null) {
        const root = configuration.root();

        if (root.len > 0) return root;
        return working_directory;
    }

    if (std.mem.eql(u8, path, "-")) return working_directory;

    const walked = walk_root_of(options, path);

    if (walked) |argument| {
        const under = under_working_directory(&.{
            .path = argument,
            .working_directory = working_directory,
        });

        if (!under) return argument;
    }

    const under = under_working_directory(&.{
        .path = path,
        .working_directory = working_directory,
    });

    if (under) return working_directory;
    return walked orelse "";
}

fn walk_root_of(options: *const Options, path: []const u8) ?[]const u8 {
    assert(path.len > 0);

    var walked: ?[]const u8 = null;

    for (options.paths.const_slice()) |argument| {
        if (std.mem.eql(u8, argument, path)) continue;
        if (!scylla.path.contains(&.{ .directory = argument, .path = path })) continue;

        const longer = if (walked) |held| argument.len > held.len else true;
        if (!longer) continue;

        walked = argument;
    }

    return walked;
}

fn under_working_directory(
    options: *const struct { path: []const u8, working_directory: []const u8 },
) bool {
    assert(options.working_directory.len <= std.math.maxInt(u32));
    assert(options.path.len > 0);

    if (scylla.path.is_absolute(options.path)) {
        if (options.working_directory.len == 0) return false;

        return scylla.path.contains(&.{
            .directory = options.working_directory,
            .path = options.path,
        });
    }

    var buffer: [scylla.limits.path_bytes_max]u8 = undefined;

    const length = scylla.path.normalised_into(&buffer, options.path) catch |err| switch (err) {
        error.Overflow => return false,
    };

    const normalised = buffer[0..length];

    if (std.mem.eql(u8, normalised, "..")) return false;
    return !std.mem.startsWith(u8, normalised, "../");
}

fn cache_reserve(
    lint: *Lint,
    gpa: std.mem.Allocator,
    options: *const Options,
    environment: *const Environment,
) std.mem.Allocator.Error!void {
    assert(lint.cache == null);
    assert(lint.limits.path_bytes_max <= scylla.limits.path_bytes_max);

    if (!cached(options)) return;

    var buffer: [scylla.limits.path_bytes_max]u8 = undefined;
    const target = buffer[0..lint.limits.path_bytes_max];

    const directory = lint.cache_directory(options, environment, target) orelse {
        lint.log.line("the cache directory does not fit; the cache is off", .{});

        return;
    };

    lint.cache = try .init(gpa, lint.limits.cache(), cache_module.magic);

    const key = lint.cache_key();

    lint.cache.?.open(lint.io, &.{
        .creator = cache_module.creator,
        .directory = directory,
        .key = key,
    }) catch |err| switch (err) {
        error.EntriesExhausted,
        error.PathTooLong,
        error.TextExhausted,
        error.AccessDenied,
        error.FileNotFound,
        error.IsDirectory,
        error.NameTooLong,
        error.NotDirectory,
        error.PathNotFound,
        error.PermissionDenied,
        error.SymlinkLoop,
        error.Unexpected,
        => lint.cache = null,
    };
}

fn cache_key(lint: *const Lint) u64 {
    const build = cache_module.build_stamp(lint.io, lint.log);
    const registry = &lint.rules.registry;
    const root_key = cache_module.key_of(&lint.configuration.draft, registry, &.{ .build = build });
    var hasher = std.hash.Fnv1a_64.init();
    var root_previous: []const u8 = "";
    var root_buffer: [scylla.limits.path_bytes_max]u8 = undefined;

    hasher.update(std.mem.asBytes(&root_key));

    for (lint.discovery.configurations.const_slice()) |*held| {
        const held_key = cache_module.key_of(&held.draft, registry, &.{ .build = build });

        hasher.update(std.mem.asBytes(&held_key));
    }

    for (lint.file_roots.const_slice()) |root| {
        if (std.mem.eql(u8, root, root_previous)) continue;

        root_previous = root;

        const parts: scylla.path.Join = .{
            .base = lint.working_directory.const_slice(),
            .relative = root,
        };

        const length = scylla.path.join(&root_buffer, &parts) catch |err| switch (err) {
            error.Overflow => {
                hasher.update(root);

                continue;
            },
        };

        hasher.update(root_buffer[0..length]);
    }

    const key = hasher.final();
    if (key == 0) return 1;
    return key;
}

fn cache_directory(
    lint: *const Lint,
    options: *const Options,
    environment: *const Environment,
    target: []u8,
) ?[]const u8 {
    assert(target.len == lint.limits.path_bytes_max);

    return cache_module.resolve_directory(target, &.{
        .cache_directory_flag = options.cache_directory,
        .config_cache_directory = lint.configuration.draft.cache_directory_path(),
        .config_root = lint.configuration.root(),
        .environment = environment,
    });
}

fn reserve(
    lint: *Lint,
    gpa: std.mem.Allocator,
    options: *const Options,
    environment: *const Environment,
) Reporter.Error!void {
    const limits = lint.limits;
    const file_count = lint.workspace.count();

    assert(lint.file_drafts.count() == file_count);

    lint.baseline = try .init(gpa, limits.baseline());

    if (options.baseline) |path| lint.baseline_load(path);
    if (lint.recording) lint.recorded_baseline = try .init(gpa, limits.baseline());

    const ignores_capacity = if (options.watch)
        limits.workspace_file_count_max
    else
        @max(file_count, 1);

    lint.file_ignores = try .init(gpa, ignores_capacity);
    lint.file_ignores_populate();

    lint.applied_fixes = try .init(gpa, if (options.show_fixes) limits.diagnostic_count_max else 1);
    try lint.analysis.init(gpa, lint.io, &limits.analysis());
    lint.baseline_path = try path_reserved(
        gpa,
        limits,
        lint.log,
        options.write_baseline orelse "",
    );
    lint.document = try .init(gpa, &limits.document());
    lint.language = language_of_options(options);
    lint.original = try .init(gpa, limits.file_bytes_max);
    lint.previous = try .init(gpa, if (lint.mode == .report) 1 else limits.file_bytes_max);
    lint.stdin = try stdin_path_of(gpa, limits, options);

    const target: scylla.Terminal.Target = if (lint.stdin_written)
        .{ .stderr = lint.io }
    else
        .{ .stdout = lint.io };

    const color = options.colored(&target, environment);

    lint.output = try .init(gpa, lint.io, &limits.reporter(), &.{
        .colored = color,
        .format = options.format,
        .output_file = options.output_file,
        .quiet = options.quiet,
        .silent = options.silent,
        .stderr = lint.stdin_written,
        .unsafe_fixes = lint.unsafe_fixes,
    });

    lint.scratch = try .init(gpa, limits.file_bytes_max);
    lint.selected = try .init(gpa, limits.diagnostic_count_max);

    assert(lint.file_ignores.count() == file_count);
    assert(!lint.stdin.empty());
}

fn baseline_load(lint: *Lint, path: []const u8) void {
    assert(path.len <= std.math.maxInt(u32));
    assert(lint.filtering);
    assert(lint.baseline.count() == 0);

    const named = scan.utf8_or(&.{ .bytes = path, .fallback = "the baseline file" });

    const result = lint.baseline.load(lint.io, path) catch |err| {
        lint.baseline_unreadable = true;

        const reason: []const u8 = switch (err) {
            error.EntriesExhausted => "the baseline holds more entries than reserved",
            error.TextExhausted => "the baseline file is larger than tigerstyle-lsp reads",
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
        };

        lint.log.line("error: cannot read baseline {s}: {s}", .{ named, reason });

        return;
    };

    if (result.invalid_count == 0) return;

    if (result.loaded == 0) {
        lint.baseline_unreadable = true;

        lint.log.line("error: {s}:{d}: not a baseline key; the baseline file could not be read", .{
            named,
            result.invalid_line_first,
        });

        return;
    }

    if (result.invalid_count == 1) {
        lint.log.line("{s}:{d}: not a baseline key", .{ named, result.invalid_line_first });
    } else {
        lint.log.line("{s}:{d}: not a baseline key ({d} lines skipped)", .{
            named,
            result.invalid_line_first,
            result.invalid_count,
        });
    }
}

fn path_reserved(
    gpa: std.mem.Allocator,
    limits: *const Limits,
    log: Log,
    path: []const u8,
) std.mem.Allocator.Error!Buffer {
    assert(limits.path_bytes_max > 0);
    assert(path.len <= std.math.maxInt(u32));

    var reserved: Buffer = try .init(gpa, limits.path_bytes_max);

    if (path.len > limits.path_bytes_max) {
        log.line("a path longer than {d} bytes is ignored", .{limits.path_bytes_max});

        return reserved;
    }

    if (!std.unicode.utf8ValidateSlice(path)) {
        log.line("a path that is not UTF-8 is ignored", .{});

        return reserved;
    }

    reserved.push(path) catch unreachable;

    return reserved;
}

fn stdin_path_of(
    gpa: std.mem.Allocator,
    limits: *const Limits,
    options: *const Options,
) std.mem.Allocator.Error!Buffer {
    var stdin = try path_reserved(
        gpa,
        limits,
        .{ .silent = options.silent },
        options.stdin_filename orelse "-",
    );

    if (stdin.empty()) stdin.push("-") catch unreachable;

    assert(stdin.count() > 0);
    assert(stdin.count() <= limits.path_bytes_max);

    return stdin;
}

fn language_of_options(options: *const Options) ?Language {
    const name = options.language orelse return null;
    const language = languages.of_name(name) orelse return null;

    assert(languages.linted_set.contains(language));

    return language;
}

fn parallel_reserved(lint: *Lint, gpa: std.mem.Allocator) std.mem.Allocator.Error!void {
    assert(lint.parallel == null);
    assert(lint.file_ignores.count() == lint.workspace.count());

    if (!lint.parallel_eligible()) return;

    const file_count = lint.workspace.count();
    const capacity = lint.limits.parallel();
    const reserved = Parallel.init(gpa, lint.io, &capacity, file_count);

    lint.parallel = reserved catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Unstarted => {
            lint.log.line(
                "a worker thread could not be started; the files are checked in turn",
                .{},
            );

            return;
        },
    };
}

fn parallel_eligible(lint: *const Lint) bool {
    const workspace = &lint.workspace;

    if (lint.mode != .report) return false;
    if (lint.options.watch) return false;
    if (lint.options.statistics) return false;
    if (lint.options.timings) return false;
    if (workspace.count() < Parallel.file_count_min) return false;

    for (0..workspace.count()) |index| {
        if (std.mem.eql(u8, workspace.path(@intCast(index)), "-")) return false;
    }

    return true;
}

fn repair_of(options: *const Options) Repair {
    if (options.add_suppressions) return .suppress;
    if (options.diff) return .diff;
    if (options.fix_only) return .fix_only;
    if (options.fix) return .fix;
    return .report;
}

fn stdin_written_of(options: *const Options) bool {
    const writing = switch (repair_of(options)) {
        .fix, .fix_only, .suppress => true,
        .diff, .report => false,
    };

    if (!writing) return false;

    for (options.paths.const_slice()) |path| {
        if (std.mem.eql(u8, path, "-")) return true;
    }

    return false;
}

pub fn run(lint: *Lint) u8 {
    if (lint.watch) |*watch| return watch.run(lint);

    if (!lint.statistics) lint.output.begin();

    lint.empty_workspace_warn();

    var tally = if (lint.parallel == null) lint.run_serial() else lint.run_chunked();

    tally.failures += lint.workspace.failure_count();

    if (lint.stdin_written) lint.piped.settle(lint.io, &lint.original);

    if (lint.statistics) {
        lint.statistics_write();
    } else {
        lint.output.end(&lint.rules);
    }

    if (lint.show_fixes) lint.applied_fixes_write();
    if (lint.timings) lint.timings_write();

    lint.trailer();

    if (lint.cache) |*cache| {
        cache.persist(lint.io) catch |err| switch (err) {
            error.AccessDenied,
            error.FileNotFound,
            error.IsDirectory,
            error.NameTooLong,
            error.NotDirectory,
            error.PathNotFound,
            error.PermissionDenied,
            error.SymlinkLoop,
            error.Unexpected,
            => {},
        };
    }

    if (lint.recording) {
        if (!lint.baseline_write()) return cli.exit_failure;
        if (lint.output.is_failed()) return cli.exit_failure;
        return cli.exit_success;
    }

    const code = lint.verdict(tally.findings + tally.failures);

    assert(code == cli.exit_success or code == cli.exit_failure);

    if (lint.stdin_written) {
        if (lint.piped.state == .lost) return cli.exit_error;
    }

    return code;
}

fn run_serial(lint: *Lint) Tally {
    var tally: Tally = .{ .failures = 0, .findings = 0 };

    for (0..lint.workspace.count()) |index| {
        if (lint.file(@intCast(index))) |count| {
            tally.findings += count;
        } else |err| switch (err) {
            error.Skipped => tally.failures += 1,
        }
    }

    assert(tally.failures <= lint.workspace.count());

    return tally;
}

fn run_chunked(lint: *Lint) Tally {
    const parallel = &lint.parallel.?;
    const task = lint.parallel_task(parallel);

    assert(parallel.clean_files.empty());
    assert(task.checkers.len > 0);

    var progress: Progress = .{ .cursor = 0, .tally = .{ .failures = 0, .findings = 0 } };
    var drainer: Drainer = .{ .lint = lint, .progress = &progress };

    parallel.run(Drainer, &task, &drainer);

    assert(progress.cursor == lint.workspace.count());

    lint.clean_recorded(parallel);

    return progress.tally;
}

fn parallel_task(lint: *const Lint, parallel: *Parallel) Parallel.Check {
    assert(parallel.checkers.len == parallel.slot_states.len);
    assert(lint.file_ignores.count() == lint.workspace.count());

    return .{
        .analyses = parallel.analyses,
        .cache = if (lint.cache) |*cache| cache else null,
        .checkers = parallel.checkers,
        .file_drafts = lint.file_drafts.const_slice(),
        .file_ignores = lint.file_ignores.const_slice(),
        .file_project_paths = lint.file_project_paths.const_slice(),
        .io = lint.io,
        .log = lint.log,
        .rules = &lint.rules,
        .slot_states = parallel.slot_states,
        .workspace = &lint.workspace,
    };
}

fn drained(lint: *Lint, progress: *Progress) bool {
    const parallel = &lint.parallel.?;
    const file_count = lint.workspace.count();
    const slot_count: u32 = @intCast(parallel.checkers.len);

    assert(slot_count > 0);
    assert(progress.cursor <= file_count);

    for (progress.cursor..file_count) |_| {
        const cursor = progress.cursor;
        const state = &parallel.slot_states[cursor % slot_count];
        const ready_for_round = @divFloor(cursor, slot_count) * 2 + 1;
        if (state.load(.acquire) != ready_for_round) return false;

        if (lint.slot_reported(parallel, cursor)) |counted| {
            progress.tally.findings += counted;
        } else |err| switch (err) {
            error.Skipped => progress.tally.failures += 1,
        }

        state.store(ready_for_round + 1, .release);
        progress.cursor += 1;
    }

    assert(progress.cursor == file_count);

    return true;
}

fn slot_reported(lint: *Lint, parallel: *Parallel, index: u32) error{Skipped}!u32 {
    assert(index < lint.workspace.count());

    const slot_count: u32 = @intCast(parallel.checkers.len);
    const checker = &parallel.checkers[index % slot_count];

    switch (checker.verdict) {
        .cached => return 0,
        .failed => return error.Skipped,
        .rejected => |rejection| return lint.rejection_reported(index, false, rejection),
        .unreadable => |err| return lint.open_failure_reported(lint.workspace.path(index), err),
        .ready => {
            const counted = lint.report_with(index, &checker.document, &checker.fixes);

            if (checker.document.state.diagnostics.empty()) {
                const stamp = checker.stamp orelse return counted;

                parallel.clean_files.push(.{ .index = index, .stamp = stamp });
            }

            return counted;
        },
    }
}

fn clean_recorded(lint: *Lint, parallel: *Parallel) void {
    assert(parallel.clean_files.count() <= lint.workspace.count());

    if (lint.cache != null) {
        for (parallel.clean_files.const_slice()) |clean| {
            lint.cache_record(clean.index, clean.stamp);
        }
    }

    parallel.clean_files.clear();

    assert(parallel.clean_files.empty());
}

fn cache_record(lint: *Lint, index: u32, stamp: Facts) void {
    assert(index < lint.workspace.count());
    assert(stamp.nanoseconds >= 0);
    assert(stamp.nanoseconds < std.time.ns_per_s);

    const path = lint.workspace.path(index);
    assert(path.len > 0);

    lint.cache.?.record(lint.io, path, stamp) catch |err| switch (err) {
        error.EntriesExhausted, error.PathTooLong, error.TextExhausted => {},
    };
}

pub fn rescan(lint: *Lint, reload_configs: bool) void {
    assert(lint.options.watch);
    assert(lint.watch != null);

    if (reload_configs) {
        lint.configuration.reload_full(lint.io, &lint.rules.registry, lint.options);
        lint.discovery.reset();
    }

    lint.workspace.clear();
    lint.ignores.apply(&lint.configuration.draft, lint.configuration.root());

    const discovered: Workspace.Discovered = .{
        .context = lint.discovery_context(lint.options),
        .discovery = &lint.discovery,
        .gpa = null,
    };

    lint.workspace.collect(
        lint.io,
        lint.options.paths.const_slice(),
        &lint.ignores,
        &discovered,
    ) catch |err| lint.configuration_failed(err);

    const gpa_none: ?std.mem.Allocator = null;

    lint.file_drafts_populate(gpa_none, lint.options) catch |err| {
        lint.configuration_failed(err);
        lint.file_drafts_complete();
    };

    lint.project_paths_populate(lint.options);
    lint.baseline_paths_populate(lint.options);
    lint.file_ignores_populate();
    lint.settings = lint.configuration.draft.settings(null, &lint.rules.registry);

    assert(lint.file_drafts.count() == lint.workspace.count());
}

fn configuration_failed(lint: *const Lint, err: Discovery.Error) void {
    assert(lint.watch != null);

    switch (err) {
        error.ConfigUnreadable, error.Usage, error.VersionUnsupported => lint.log.line(
            "the scan stopped at a configuration that could not be loaded: {t}",
            .{err},
        ),
        error.OutOfMemory => unreachable,
    }
}

fn file_drafts_complete(lint: *Lint) void {
    assert(lint.file_drafts.count() == lint.file_roots.count());
    assert(lint.file_drafts.count() < lint.workspace.count());

    for (lint.file_drafts.count()..lint.workspace.count()) |index| {
        const path = lint.workspace.path(@intCast(index));

        lint.file_drafts.push(&lint.configuration.draft);
        lint.file_roots.push(lint.root_of(&lint.configuration, lint.options, path));
    }

    assert(lint.file_drafts.count() == lint.workspace.count());
}

fn file_ignores_populate(lint: *Lint) void {
    const file_count = lint.workspace.count();

    assert(lint.file_drafts.count() == file_count);

    lint.file_ignores.clear();

    for (0..file_count) |index| {
        const draft = lint.file_drafts.get(@intCast(index));

        lint.file_ignores.push(draft.ignored_for(lint.workspace.path(@intCast(index))));
    }

    assert(lint.file_ignores.count() == file_count);
}

pub fn sweep(lint: *Lint) u8 {
    if (!lint.statistics) lint.output.begin();
    if (lint.filtering) lint.baseline.reset();

    lint.empty_workspace_warn();

    lint.applied_fixes.clear();
    lint.counts = @splat(0);
    lint.fixable_counts = @splat(0);
    lint.fixable_safe = 0;
    lint.fixable_unsafe = 0;

    var findings: u32 = 0;
    var failures: u32 = lint.workspace.failure_count();

    for (0..lint.workspace.count()) |index| {
        const count = lint.file(@intCast(index)) catch |err| switch (err) {
            error.Skipped => {
                failures += 1;

                continue;
            },
        };

        findings += count;
    }

    if (lint.statistics) {
        lint.statistics_write();
    } else {
        lint.output.end(&lint.rules);
    }

    if (lint.show_fixes) lint.applied_fixes_write();
    if (lint.timings) lint.timings_write();

    lint.trailer();

    if (findings > 0) return cli.exit_failure;
    if (failures > 0) return cli.exit_failure;
    if (lint.output.is_failed()) return cli.exit_failure;
    return cli.exit_success;
}

fn trailer(lint: *const Lint) void {
    const fixable = lint.fixable_safe + if (lint.unsafe_fixes) lint.fixable_unsafe else 0;
    const hidden = if (lint.unsafe_fixes) 0 else lint.fixable_unsafe;

    lint.output.trailer(lint.io, .{ .fixable = fixable, .hidden = hidden });
}

fn empty_workspace_warn(lint: *const Lint) void {
    assert(lint.workspace.count() <= lint.limits.workspace_file_count_max);
    assert(lint.options.mode == .lint);

    if (lint.workspace.count() > 0) return;
    if (lint.workspace.failure_count() > 0) return;
    if (lint.workspace.stdin_excluded) return;
    if (lint.options.silent) return;

    lint.log.line("warning: no files found under the given paths", .{});
}

fn verdict(lint: *const Lint, findings: u32) u8 {
    if (lint.baseline_unreadable) return cli.exit_failure;
    if (lint.output.is_failed()) return cli.exit_failure;
    if (lint.exit_zero) return cli.exit_success;
    if (findings > 0) return cli.exit_failure;

    if (lint.exit_non_zero_on_fix) {
        if (lint.fixed > 0) return cli.exit_failure;
    }

    return cli.exit_success;
}

fn file(lint: *Lint, index: u32) error{Skipped}!u32 {
    assert(index < lint.workspace.count());

    const piped = std.mem.eql(u8, lint.workspace.path(index), "-");
    const echoed = if (piped) lint.stdin_written else false;
    defer if (echoed) lint.piped.settle(lint.io, &lint.original);

    const path = lint.path_of(index, piped);
    const named = languages.of_path(path);
    const chosen = if (piped) (lint.language orelse named) else named;

    const language = chosen orelse {
        if (piped) {
            if (std.mem.eql(u8, path, "-")) {
                lint.log.line(
                    "standard input needs --stdin-filename or --language to choose a language",
                    .{},
                );
            } else {
                lint.log.line("no language checks {s}", .{
                    scan.utf8_or(&.{ .bytes = path, .fallback = "<path>" }),
                });
            }

            return error.Skipped;
        }

        return lint.unknown_language_report(path);
    };

    if (piped) assert(lint.cache == null);

    const stamp = lint.stamp_of(language, path);

    if (stamp) |recorded| {
        if (lint.cache.?.is_clean(path, recorded)) return 0;
    }

    lint.loaded(index, language, piped) catch |err| switch (err) {
        error.Skipped => return error.Skipped,
        error.ByteUndefined,
        error.EncodingUnsupported,
        error.LinesExhausted,
        error.NullByte,
        error.TextExhausted,
        error.UTF8Invalid,
        => |rejection| return lint.rejection_reported(index, piped, rejection),
    };

    if (lint.mode == .report) return lint.reported(index, stamp);
    return lint.repaired(index);
}

fn rejection_reported(
    lint: *Lint,
    index: u32,
    piped: bool,
    rejection: Document.Rejection,
) error{Skipped}!u32 {
    assert(index < lint.workspace.count());

    const path = lint.path_of(index, piped);

    switch (rejection) {
        error.LinesExhausted, error.TextExhausted, error.UTF8Invalid => {},
        error.ByteUndefined, error.EncodingUnsupported, error.NullByte => {
            if (lint.encoding_reported(index, path, piped)) |count| return count;
        },
    }

    const named = scan.utf8_or(&.{ .bytes = path, .fallback = "<line>" });

    lint.output.error_note(lint.io, &.{
        .path = named,
        .reason = Document.rejection_text(rejection),
    });

    return error.Skipped;
}

fn encoding_refused(
    codec: scylla.python.encoding.Codec,
    nulled: bool,
    undefined_at: ?u32,
) bool {
    if (nulled) return true;

    return switch (codec) {
        .ascii,
        .charmap,
        .chinese,
        .japanese,
        .korean,
        .single_byte,
        .special,
        .utf_8,
        => undefined_at != null,
        .invalid, .unsupported => true,
    };
}

fn encoding_reported(lint: *Lint, index: u32, path: []const u8, piped: bool) ?u32 {
    assert(index < lint.workspace.count());
    assert(path.len > 0);

    if (!piped) {
        if (!lint.raw_read(path)) return null;
    }

    const original = lint.original.const_slice();
    const declared = scylla.python.encoding.declaration(original);
    const nulled = scylla.python.encoding.null_at(original) != null;
    const undefined_at = if (nulled) null else scylla.python.encoding.undefined_at(original);
    if (!encoding_refused(declared.codec, nulled, undefined_at)) return null;

    const kept = declared.codec == .utf_8 and std.unicode.utf8ValidateSlice(original);

    assert(lint.scratch.capacity() >= original.len);

    if (kept) {
        lint.scratch.clear();
        lint.scratch.push(original) catch unreachable;
    } else {
        lint.original_mask();
    }

    lint.document.reset();

    lint.document.file.uri_set(path) catch |err| switch (err) {
        error.URITooLong => return null,
    };

    lint.document.state.language = .python;

    lint.document.file.text_replace(lint.scratch.const_slice()) catch |err| switch (err) {
        error.LinesExhausted, error.TextExhausted => return null,
        error.UTF8Invalid => unreachable,
    };

    if (undefined_at) |offset| {
        lint.analysis.fixes.clear();
        Analysis.undefined_rejected(lint.document.entry(), &lint.settings, original, offset);
    } else {
        lint.analyze();
    }

    return switch (lint.mode) {
        .diff, .fix_only => 0,
        .fix, .report, .suppress => lint.report(index),
    };
}

fn original_mask(lint: *Lint) void {
    const bytes = lint.original.const_slice();
    const mark = scan.mark_width(bytes);

    assert(lint.scratch.capacity() >= bytes.len);

    lint.scratch.clear();
    lint.scratch.push(bytes[0..mark]) catch unreachable;

    for (bytes[mark..]) |byte| {
        const masked = if (std.ascii.isAscii(byte)) byte else '?';

        lint.scratch.push_byte(masked) catch unreachable;
    }

    assert(lint.scratch.count() == bytes.len);
}

fn raw_read(lint: *Lint, path: []const u8) bool {
    assert(path.len > 0);

    var opened = scylla.path.open(lint.io, path) catch |err| {
        lint.log.line("cannot reopen a file to read its encoding: {t}", .{err});

        return false;
    };

    defer opened.close(lint.io);

    var buffer: [read_buffer_bytes]u8 = undefined;
    var reader = opened.reader(lint.io, &buffer);

    lint.original.clear();

    lint.original.read_from(&reader.interface) catch |err| switch (err) {
        error.Overflow, error.ReadFailed => return false,
    };

    return true;
}

fn stdin_loaded(lint: *Lint, decode: ?scylla.TextDocument.Decode) Document.LoadError!void {
    assert(decode == languages.decode_of(lint.document.state.language.?));

    lint.original.clear();

    lint.piped.read(lint.io, &lint.original) catch |err| switch (err) {
        error.Overflow => return error.TextExhausted,
        error.ReadFailed => {
            lint.log.line("standard input could not be read", .{});

            return error.FileUnreadable;
        },
    };

    var reader: std.Io.Reader = .fixed(lint.original.const_slice());

    lint.document.file.text_read(&reader, decode) catch |err| switch (err) {
        error.ByteUndefined,
        error.EncodingUnsupported,
        error.LinesExhausted,
        error.NullByte,
        error.TextExhausted,
        error.UTF8Invalid,
        => |rejection| return rejection,
        error.ReadFailed => unreachable,
    };
}

fn path_of(lint: *const Lint, index: u32, piped: bool) []const u8 {
    assert(index < lint.workspace.count());

    const path = lint.workspace.path(index);
    assert(path.len > 0);
    assert(piped == std.mem.eql(u8, path, "-"));

    if (piped) return lint.stdin.const_slice();
    return path;
}

fn stamp_of(lint: *Lint, language: Language, path: []const u8) ?Facts {
    assert(path.len > 0);
    assert(languages.linted_set.contains(language));

    if (lint.cache == null) return null;
    return lint.analysis.stamp_of(language, path);
}

fn reported(lint: *Lint, index: u32, stamp: ?Facts) u32 {
    assert(index < lint.workspace.count());

    if (stamp != null) assert(lint.cache != null);
    if (stamp) |recorded| assert(recorded.nanoseconds >= 0);
    if (stamp) |recorded| assert(recorded.nanoseconds < std.time.ns_per_s);

    lint.analyze();

    const count = lint.report(index);
    const cacheable = if (lint.analysis.imports.consulted) null else stamp;

    if (cacheable) |recorded| {
        if (lint.document.state.diagnostics.empty()) lint.cache_record(index, recorded);
    }

    assert(count <= lint.document.state.diagnostics.count());

    return count;
}

fn loaded(
    lint: *Lint,
    index: u32,
    language: Language,
    piped: bool,
) (error{Skipped} || Document.Rejection)!void {
    assert(index < lint.workspace.count());

    const path = lint.path_of(index, piped);
    const draft = lint.file_drafts.get(index);
    const codes = if (piped) draft.ignored_for(path) else lint.file_ignores.get(index);

    assert(path.len > 0);
    assert(languages.linted_set.contains(language));

    lint.settings = draft.settings(language, &lint.rules.registry);
    lint.settings.project_path = lint.file_project_paths.get(index);

    lint.settings.ignore(codes);
    lint.document.reset();

    lint.document.file.uri_set(path) catch {
        lint.log.line("skipping a path longer than the document uri buffer", .{});

        return error.Skipped;
    };

    lint.document.state.language = language;

    const decode = languages.decode_of(language);

    if (piped) {
        lint.stdin_loaded(decode) catch |err| switch (err) {
            error.FileUnreadable => return error.Skipped,
            error.ByteUndefined,
            error.EncodingUnsupported,
            error.LinesExhausted,
            error.NullByte,
            error.TextExhausted,
            error.UTF8Invalid,
            => |rejection| return rejection,
        };

        return;
    }

    lint.document.load_file(lint.io, path, decode) catch |err| switch (err) {
        error.AccessDenied,
        error.FileNotFound,
        error.FileUnreadable,
        error.IsDirectory,
        error.NameTooLong,
        error.NotDirectory,
        error.SymlinkLoop,
        => |open_error| return lint.open_failure_reported(path, open_error),
        error.ByteUndefined,
        error.EncodingUnsupported,
        error.LinesExhausted,
        error.NullByte,
        error.TextExhausted,
        error.UTF8Invalid,
        => |rejection| return rejection,
    };
}

fn unknown_language_report(lint: *Lint, path: []const u8) error{Skipped} {
    assert(path.len > 0);
    assert(languages.of_path(path) == null);

    if (scylla.path.is_directory(lint.io, path)) {
        return lint.open_failure_reported(path, error.IsDirectory);
    }

    var opened = scylla.path.open(lint.io, path) catch |err| {
        return lint.open_failure_reported(path, open_failure_of(err));
    };

    opened.close(lint.io);

    lint.log.line("no language checks {s}", .{
        scan.utf8_or(&.{ .bytes = path, .fallback = "<path>" }),
    });

    return error.Skipped;
}

fn open_failure_of(err: scylla.path.SystemError) Document.OpenFailureError {
    return switch (err) {
        error.AccessDenied, error.PermissionDenied => error.AccessDenied,
        error.FileNotFound, error.PathNotFound => error.FileNotFound,
        error.IsDirectory => error.IsDirectory,
        error.NameTooLong => error.NameTooLong,
        error.NotDirectory => error.NotDirectory,
        error.SymlinkLoop => error.SymlinkLoop,
        error.Unexpected => error.FileUnreadable,
    };
}

fn open_failure_reported(
    lint: *Lint,
    path: []const u8,
    err: Document.OpenFailureError,
) error{Skipped} {
    assert(path.len > 0);

    lint.output.error_note(lint.io, &.{
        .path = scan.utf8_or(&.{ .bytes = path, .fallback = "<line>" }),
        .reason = Document.open_failure_text(err),
    });

    return error.Skipped;
}

fn analyze(lint: *Lint) void {
    lint.document.state.diagnostics.clear();
    lint.analysis.run(lint.document.entry(), &lint.rules, &lint.settings);

    if (lint.document.state.diagnostics.is_overflowed()) {
        lint.log.line("a file reported past the {d} finding bound; the rest were dropped", .{
            lint.limits.diagnostic_count_max,
        });
    }
}

fn repaired(lint: *Lint, index: u32) error{Skipped}!u32 {
    assert(index < lint.workspace.count());

    const piped = std.mem.eql(u8, lint.workspace.path(index), "-");
    const save_original = !piped or lint.mode == .diff;

    if (save_original) {
        lint.original.clear();

        lint.original.push(lint.document.file.text_bytes()) catch {
            lint.log.line("skipping a file larger than the fix buffer", .{});

            return error.Skipped;
        };
    }

    defer if (!piped) lint.original.clear();

    var file_fixed: [rule_count_max]u32 = @splat(0);
    const passes = lint.converge(index, piped, &file_fixed);

    if (lint.mode == .diff) return lint.diff_report(index, piped);

    if (passes > 0) {
        if (!lint.write(index, piped)) {
            if (!piped) lint.unwritten_report(index);

            return error.Skipped;
        }

        lint.fixed += 1;

        if (lint.show_fixes) lint.applied_fixes_record(index, &file_fixed);
    }

    lint.analyze();

    if (lint.mode == .fix_only) return 0;
    return lint.report(index);
}

fn unwritten_report(lint: *Lint, index: u32) void {
    assert(index < lint.workspace.count());
    assert(!std.mem.eql(u8, lint.workspace.path(index), "-"));

    lint.document.file.text_replace(lint.original.const_slice()) catch unreachable;
    lint.analyze();

    if (lint.mode != .fix_only) _ = lint.report(index);
}

fn converge(lint: *Lint, index: u32, piped: bool, file_fixed: *[rule_count_max]u32) u32 {
    assert(index < lint.workspace.count());

    const named = scan.utf8_or(&.{ .bytes = lint.path_of(index, piped), .fallback = "<line>" });
    const pass_count_max = lint.limits.fix_pass_count_max;
    var confirmed = file_fixed.*;

    for (0..pass_count_max + 1) |step| {
        const passes: u32 = @intCast(step);

        assert(passes <= pass_count_max);

        lint.analyze();

        if (passes > 0) {
            if (lint.analysis.rejected) {
                file_fixed.* = confirmed;
                lint.pass_revert(named);

                return passes - 1;
            }
        }

        if (passes == pass_count_max) break;
        if (!lint.pass_apply(named)) return passes;

        confirmed = file_fixed.*;

        if (lint.show_fixes) lint.pass_fixes_tally(file_fixed);
    }

    lint.log.line("{s} did not converge in {d} passes; report it at the issue tracker", .{
        named,
        pass_count_max,
    });

    return pass_count_max;
}

fn pass_apply(lint: *Lint, named: []const u8) bool {
    assert(named.len > 0);

    const minimum: scylla.Fixes.Applicability = if (lint.unsafe_fixes) .unsafe else .safe;
    const unsuppressed = if (lint.mode == .suppress) lint.suppressions_plan() else 0;
    const source = lint.document.file.text_bytes();

    const applied = lint.analysis.fixes.apply(&lint.scratch, source, minimum) catch |err| {
        switch (err) {
            error.EditsExhausted, error.TargetExhausted, error.TextExhausted => {
                lint.log.line(
                    "{s} outgrew the fix buffer; the pass is abandoned and the file is left alone",
                    .{named},
                );

                return false;
            },
        }
    };

    if (applied > 0) return lint.adopt(named);

    if (unsuppressed > 0) {
        const noun = if (unsuppressed == 1) "finding remains" else "findings remain";

        lint.log.line(
            "{s} hit the {d} directive limit; {d} {s} unsuppressed",
            .{ named, lint.analysis.suppressions.capacity(), unsuppressed, noun },
        );
    }

    return false;
}

fn pass_fixes_tally(lint: *const Lint, file_fixed: *[rule_count_max]u32) void {
    const diagnostics = lint.document.state.diagnostics.slice();
    const applied = lint.analysis.fixes.applied_slice();

    assert(applied.len <= lint.analysis.fixes.count());
    assert(lint.rules.count() <= rule_count_max);

    for (applied) |fix_index| {
        for (diagnostics) |*diagnostic| {
            const held = diagnostic.fix orelse continue;
            if (held != fix_index) continue;

            if (diagnostic.rule) |rule_index| file_fixed[rule_index] += 1;

            break;
        }
    }
}

fn applied_fixes_record(lint: *Lint, file_index: u32, file_fixed: *const [rule_count_max]u32) void {
    assert(file_index < lint.workspace.count());
    assert(lint.show_fixes);

    for (0..lint.rules.count()) |rule_index| {
        const count = file_fixed[rule_index];
        if (count == 0) continue;
        if (lint.applied_fixes.full()) return;

        lint.applied_fixes.push(.{
            .count = count,
            .file_index = file_index,
            .rule_index = @intCast(rule_index),
        });
    }
}

fn applied_fixes_write(lint: *Lint) void {
    assert(lint.show_fixes);

    if (lint.applied_fixes.empty()) return;
    if (lint.statistics) return;
    if (!lint.output.format.colors()) return;
    if (lint.output.terminal.is_silent()) return;

    var total: u32 = 0;

    for (lint.applied_fixes.const_slice()) |entry| total += entry.count;

    assert(total > 0);

    const noun = if (total == 1) "error" else "errors";

    lint.output.line("Fixed {d} {s}:", .{ total, noun });

    var file_current: ?u32 = null;

    for (lint.applied_fixes.const_slice()) |entry| {
        const file_changed = file_current == null or file_current.? != entry.file_index;

        if (file_changed) {
            file_current = entry.file_index;

            const piped = std.mem.eql(u8, lint.workspace.path(entry.file_index), "-");
            const path = lint.path_of(entry.file_index, piped);
            const shown = scan.utf8_or(&.{ .bytes = path, .fallback = "<path>" });

            lint.output.line("- {s}:", .{shown});
        }

        const rule = lint.rules.at(entry.rule_index);

        lint.output.line("    {d} x {s} ({s})", .{ entry.count, rule.code, rule.name });
    }

    lint.output.flush();
}

fn suppressions_plan(lint: *Lint) u32 {
    assert(lint.mode == .suppress);

    if (lint.document.state.language) |language| {
        const scripted = language == .javascript or language == .typescript;

        if (scripted) {
            const front = lint.analysis.fronts.front(language);

            if (jsx.present(front)) {
                return jsx_suppress.plan(&.{
                    .diagnostics = &lint.document.state.diagnostics,
                    .fixes = &lint.analysis.fixes,
                    .front = front,
                    .lines = lint.document.file.lines_index(),
                    .source = lint.document.file.text_bytes(),
                    .suppressions = &lint.analysis.suppressions,
                    .tokens = lint.analysis.tokens.const_slice(),
                    .unnamed = Analysis.code_unnamed,
                });
            }
        }
    }

    const prefix = if (lint.document.state.language) |language|
        Grammar.of(language).comment_prefix
    else
        "//";

    assert(prefix.len > 0);

    return lint.analysis.suppressions_plan(lint.document.entry(), prefix);
}

fn adopt(lint: *Lint, named: []const u8) bool {
    assert(named.len > 0);

    lint.previous.clear();
    lint.previous.push(lint.document.file.text_bytes()) catch unreachable;

    lint.document.file.text_replace(lint.scratch.const_slice()) catch |err| switch (err) {
        error.LinesExhausted, error.TextExhausted, error.UTF8Invalid => {
            lint.document.file.text_replace(lint.previous.const_slice()) catch unreachable;

            lint.log.line(
                "{s} cannot hold the fixed text ({t}); the pass is abandoned",
                .{ named, err },
            );

            return false;
        },
    };

    return true;
}

fn pass_revert(lint: *Lint, named: []const u8) void {
    assert(lint.analysis.rejected);
    assert(named.len > 0);

    lint.document.file.text_replace(lint.previous.const_slice()) catch unreachable;

    lint.log.line(
        "{s} could not be checked after a fix pass; the pass is reverted, " ++
            "report it at the issue tracker",
        .{named},
    );
}

fn write(lint: *Lint, index: u32, piped: bool) bool {
    assert(index < lint.workspace.count());

    const path = lint.workspace.path(index);
    const shown = scan.utf8_or(&.{ .bytes = lint.path_of(index, piped), .fallback = "<line>" });

    const text = lint.encoded() catch |err| switch (err) {
        error.CharacterUndefined, error.EncodingUnsupported => {
            lint.log.line("{s} is left alone; its encoding cannot hold the fixed text", .{shown});

            return false;
        },
    };

    if (piped) return lint.piped.send(lint.io, text);

    atomic_write.replace(lint.io, lint.log, &.{ .content = text, .target = path }) catch |err| {
        lint.log.line("error: cannot write {s}: {s}", .{ shown, atomic_write.error_reason(err) });

        return false;
    };

    return true;
}

fn encoded(lint: *Lint) scylla.python.encoding.EncodeError![]const u8 {
    const text = lint.document.file.text_bytes();
    const encode = languages.encode_of(lint.document.state.language.?, text) orelse return text;

    assert(lint.scratch.capacity() >= text.len);

    lint.scratch.clear();
    lint.scratch.push(text) catch unreachable;

    try encode(&lint.scratch);

    return lint.scratch.const_slice();
}

fn diff_report(lint: *Lint, index: u32, piped: bool) u32 {
    assert(index < lint.workspace.count());

    const named = scan.utf8_or(&.{ .bytes = lint.path_of(index, piped), .fallback = "<line>" });
    const before = lint.original.const_slice();
    const after = lint.document.file.text_bytes();
    if (std.mem.eql(u8, before, after)) return 0;

    lint.output.diff_write(&.{ .after = after, .before = before, .path = named });

    return 1;
}

fn report(lint: *Lint, index: u32) u32 {
    assert(index < lint.workspace.count());

    return lint.report_with(index, &lint.document, &lint.analysis.fixes);
}

fn report_with(lint: *Lint, file_index: u32, document: *const Document, fixes: *const Fixes) u32 {
    assert(file_index < lint.workspace.count());

    const diagnostics = &document.state.diagnostics;
    const minimum: scylla.Fixes.Applicability = if (lint.unsafe_fixes) .unsafe else .safe;

    lint.selected.clear();

    for (diagnostics.slice(), 0..) |*diagnostic, index| {
        if (lint.baseline_claims(file_index, document, diagnostic)) continue;

        lint.selected.push(@intCast(index));

        if (diagnostic.rule) |counted| lint.counts[counted] += 1;

        const held = fixes.fix_of(diagnostic) orelse continue;

        switch (held.applicability) {
            .safe => lint.fixable_safe += 1,
            .unsafe => lint.fixable_unsafe += 1,
            .display_only => {},
        }

        if (!held.applicability.reaches(minimum)) continue;

        if (diagnostic.rule) |counted| lint.fixable_counts[counted] += 1;
    }

    if (lint.recording) return 0;

    if (!lint.statistics) {
        lint.output.file(&.{
            .document = document.view(),
            .fixes = fixes,
            .rules = &lint.rules,
            .selected = lint.selected.const_slice(),
        });
    }

    return lint.selected.count();
}

fn baseline_claims(
    lint: *Lint,
    file_index: u32,
    document: *const Document,
    diagnostic: *const Diagnostic,
) bool {
    assert(file_index < lint.workspace.count());

    if (!lint.filtering) {
        if (!lint.recording) return false;
    }

    const key = lint.baseline_key_of(file_index, document, diagnostic);

    if (lint.recording) lint.baseline_record(key);

    if (lint.filtering) {
        if (lint.baseline.covers(key)) return true;
    }

    return lint.recording;
}

fn baseline_key_of(
    lint: *const Lint,
    file_index: u32,
    document: *const Document,
    diagnostic: *const Diagnostic,
) u64 {
    const source = &document.file;
    const offset = diagnostic.span.offset;

    assert(file_index < lint.file_baseline_paths.count());
    assert(offset <= source.text_bytes().len);
    assert(diagnostic.code.len > 0);

    const line = source.lines_index().line_of(offset);
    const unnamed = std.mem.eql(u8, diagnostic.code, Analysis.code_unnamed);
    const code = if (unnamed) "" else diagnostic.code;
    const path = lint.file_baseline_paths.get(file_index);

    assert(path.len > 0);

    return Baseline.key_of(&.{ .code = code, .line = source.line(line), .path = path });
}

fn baseline_record(lint: *Lint, key: u64) void {
    assert(lint.recording);
    assert(lint.recorded_baseline != null);
    assert(key < std.math.maxInt(u64));

    const recorded = &lint.recorded_baseline.?;

    recorded.record(key) catch |err| switch (err) {
        error.EntriesExhausted, error.TextExhausted => {
            if (lint.baseline_partial) return;

            lint.baseline_partial = true;

            lint.log.line("the baseline filled at {d} findings; no baseline is written", .{
                recorded.count(),
            });
        },
    };
}

fn baseline_write(lint: *Lint) bool {
    assert(lint.recording);
    assert(lint.recorded_baseline != null);

    if (lint.baseline_path.empty()) {
        lint.log.line("error: cannot write baseline: path is empty or invalid", .{});

        return false;
    }

    if (lint.baseline_partial) {
        lint.log.line("refusing to write a baseline that is missing findings", .{});

        return false;
    }

    const recorded = &lint.recorded_baseline.?;

    lint.original.clear();

    for (0..recorded.count()) |index| {
        var digits: [scan.decimal_bytes_max]u8 = undefined;
        const length = scan.decimal_write(&digits, recorded.key_at(@intCast(index)));

        lint.original.push(digits[0..length]) catch {
            lint.baseline_overflowed();

            return false;
        };

        lint.original.push("\n") catch {
            lint.baseline_overflowed();

            return false;
        };
    }

    const path = lint.baseline_path.const_slice();
    const shown = scan.utf8_or(&.{ .bytes = path, .fallback = "<path>" });

    atomic_write.replace(lint.io, lint.log, &.{
        .content = lint.original.const_slice(),
        .target = path,
    }) catch |err| {
        lint.log.line("error: cannot write baseline {s}: {s}", .{
            shown,
            atomic_write.error_reason(err),
        });

        return false;
    };

    return true;
}

fn baseline_overflowed(lint: *const Lint) void {
    lint.log.line("the baseline outgrew its buffer; no baseline is written", .{});
}

fn statistics_json_write(lint: *Lint) void {
    assert(lint.statistics);
    assert(lint.output.format == .json);

    var counted: [rule_count_max]scylla.Report.Count = undefined;
    var counted_count: u32 = 0;

    for (0..lint.rules.count()) |rule_index| {
        const count = lint.counts[rule_index];
        if (count == 0) continue;

        const rule = lint.rules.at(@intCast(rule_index));

        counted[counted_count] = .{
            .code = rule.code,
            .count = count,
            .fixable_count = lint.fixable_counts[rule_index],
            .rule = rule.name,
        };

        counted_count += 1;
    }

    assert(counted_count <= rule_count_max);

    lint.output.statistics_json(counted[0..counted_count]);
}

fn statistics_text_write(lint: *Lint) void {
    assert(lint.statistics);

    var rows: [rule_count_max]CountRow = undefined;
    var row_count: u32 = 0;
    var total: u32 = 0;

    for (0..lint.rules.count()) |rule_index| {
        const count = lint.counts[rule_index];
        if (count == 0) continue;

        const rule = lint.rules.at(@intCast(rule_index));

        rows[row_count] = .{ .code = rule.code, .count = count, .name = rule.name };
        row_count += 1;
        total += count;
    }

    std.sort.insertion(CountRow, rows[0..row_count], {}, CountRow.order);

    for (rows[0..row_count]) |row| {
        lint.output.line("{d:>7}  {s} {s}", .{ row.count, row.code, row.name });
    }

    assert(total >= lint.counts[0]);

    lint.output.line("{d:>7}  total", .{total});
}

fn timings_write(lint: *Lint) void {
    assert(lint.timings);

    lint.timings_stages_write();
    lint.timings_rules_write();
    lint.output.flush();
}

fn statistics_write(lint: *Lint) void {
    assert(lint.statistics);

    if (lint.output.format == .json) {
        lint.statistics_json_write();
    } else {
        lint.statistics_text_write();
    }

    lint.output.flush();
}

fn timings_stages_write(lint: *Lint) void {
    const timings = &lint.analysis.timings;
    const total = timings.total();
    if (total == 0) return;

    assert(timings.document_count() > 0);

    lint.output.line("{d:>7}  documents in {d}us", .{
        timings.document_count(),
        @divFloor(total, 1_000),
    });

    var ranked: [timing.stage_count]Ranked = undefined;

    for (std.enums.values(timing.Stage), &ranked) |stage, *entry| {
        entry.* = .{ .index = stage.index(), .nanoseconds = timings.stage_at(stage) };
    }

    std.sort.insertion(Ranked, &ranked, {}, Ranked.slower);

    for (ranked) |entry| {
        assert(entry.nanoseconds <= total);

        lint.output.line("{d:>7}us {d:>3}%  {s}", .{
            @divFloor(entry.nanoseconds, 1_000),
            @divFloor(entry.nanoseconds * 100, total),
            timing.stage_names[entry.index],
        });
    }
}

fn timings_rules_write(lint: *Lint) void {
    const timings = &lint.analysis.timings;
    const total = timings.total();
    if (total == 0) return;

    var ranked: [rule_count_max]Ranked = undefined;

    for (&ranked, 0..) |*entry, rule_index| {
        entry.* = .{
            .index = @intCast(rule_index),
            .nanoseconds = timings.rule_at(@intCast(rule_index)),
        };
    }

    std.sort.insertion(Ranked, &ranked, {}, Ranked.slower);

    assert(ranked[0].nanoseconds >= ranked[rule_count_max - 1].nanoseconds);

    for (ranked[0..rule_rank_max]) |entry| {
        if (entry.nanoseconds == 0) continue;

        const rule = lint.rules.at(entry.index);

        lint.output.line("{d:>7}us {d:>3}%  {s} {s}", .{
            @divFloor(entry.nanoseconds, 1_000),
            @divFloor(entry.nanoseconds * 100, total),
            rule.code,
            rule.name,
        });
    }
}
