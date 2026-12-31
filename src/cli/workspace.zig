const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const languages = @import("../linter.zig").languages;
const scan_module = scylla.scan;
const Configuration = @import("../config.zig").Configuration;
const Discovery = @import("../config.zig").Discovery;
const Draft = @import("../config.zig").Draft;
const FileWalk = scylla.FileWalk;
const Limits = @import("../limits.zig");
const Log = @import("log.zig");
const settings_log = scylla.log;

entries: FileWalk,
failures: u32,
log: Log,
nested: scylla.ArrayType(scylla.Span),
nested_pushed: u32,
nested_reported: bool,
nested_text: scylla.Buffer,
path_bytes_max: u32,
stdin_excluded: bool,
walk: FileWalk,

const Workspace = @This();

pub const Capacity = struct {
    entry_bytes_max: u32,
    entry_count_max: u32,
    path_bytes_max: u32,
    walk_bytes_max: u32,
    walk_count_max: u32,
};

pub const Discovered = struct {
    context: Discovery.Context,
    discovery: *Discovery,
    gpa: ?std.mem.Allocator,

    fn apply(
        discovered: *const Discovered,
        ignores: *Ignores,
        named: []const u8,
        origin: Discovery.Origin,
    ) Discovery.Error!void {
        assert(named.len > 0);

        const gpa = discovered.gpa;
        const configuration = try discovered.discovery.found(
            gpa,
            &discovered.context,
            named,
            origin,
        );

        ignores.apply(&configuration.draft, configuration.root());
    }

    fn nests(discovered: *const Discovered) bool {
        return discovered.discovery.discovering();
    }

    fn stdin_named(discovered: *const Discovered) ?[]const u8 {
        const named = discovered.context.options.stdin_filename orelse return null;

        if (named.len == 0) return null;
        return named;
    }
};

pub const Ignores = struct {
    base: scylla.Buffer,
    exclude_forced: bool,
    gitignore: FileWalk.Ignores,
    gitignore_respected: bool,
    globs: scylla.glob.Filter,
    include_replaced: bool,
    include_text: scylla.Buffer,
    include_tracked: scylla.ArrayType(IncludePattern),
    root: []const u8,
    skipped: []const []const u8,

    pub const Capacity = struct {
        glob_bytes_max: u32,
        glob_count_max: u32,
        text_bytes_max: u32,
    };

    const IncludePattern = struct {
        claimed: bool,
        end: u32,
        first: u32,
        text: scylla.Span,
        unclaimed: bool,
    };

    pub fn init(
        gpa: std.mem.Allocator,
        capacity: Ignores.Capacity,
    ) std.mem.Allocator.Error!Ignores {
        assert(capacity.glob_count_max > 0);
        assert(capacity.glob_bytes_max > 0);
        assert(capacity.text_bytes_max > 0);

        var base: scylla.Buffer = try .init(gpa, scylla.limits.path_bytes_max);
        errdefer base.deinit(gpa);

        const line_count_max = @max(
            capacity.glob_count_max *| ignore_lines_per_glob,
            @divFloor(capacity.text_bytes_max, ignore_bytes_per_line),
        );

        var gitignore: FileWalk.Ignores = try .init(
            gpa,
            .{
                .arena_bytes_max = @max(capacity.glob_bytes_max, capacity.text_bytes_max),
                .file_count_max = directory_count_max,
                .line_count_max = line_count_max,
                .text_bytes_max = capacity.text_bytes_max,
            },
            .{ .git = true },
        );

        errdefer gitignore.deinit(gpa);

        var globs: scylla.glob.Filter = try .init(
            gpa,
            .{
                .byte_count_max = capacity.glob_bytes_max,
                .class_count_max = Limits.glob_class_count_max,
                .pattern_count_max = capacity.glob_count_max,
            },
            .inferred,
        );

        errdefer globs.deinit(gpa);

        var include_text: scylla.Buffer = try .init(gpa, capacity.glob_bytes_max);
        errdefer include_text.deinit(gpa);

        const include_tracked: scylla.ArrayType(IncludePattern) = try .init(
            gpa,
            capacity.glob_count_max,
        );

        return .{
            .base = base,
            .exclude_forced = false,
            .gitignore = gitignore,
            .gitignore_respected = true,
            .globs = globs,
            .include_replaced = false,
            .include_text = include_text,
            .include_tracked = include_tracked,
            .root = "",
            .skipped = &skipped,
        };
    }

    pub fn deinit(ignores: *Ignores, gpa: std.mem.Allocator) void {
        assert(ignores.gitignore.count() <= directory_count_max);
        assert(ignores.base.capacity() == scylla.limits.path_bytes_max);

        ignores.include_tracked.deinit(gpa);
        ignores.include_text.deinit(gpa);
        ignores.base.deinit(gpa);
        ignores.gitignore.deinit(gpa);
        ignores.globs.deinit(gpa);
        ignores.* = undefined;
    }

    pub fn base_resolve(ignores: *Ignores, io: std.Io) void {
        assert(ignores.base.capacity() == scylla.limits.path_bytes_max);
        assert(ignores.gitignore.count() <= directory_count_max);

        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = std.Io.Dir.cwd().realPath(io, &buffer) catch |err| {
            settings_log.line("the working directory could not be resolved: {t}", .{err});

            return;
        };

        ignores.base_set(buffer[0..length]);
    }

    pub fn base_set(ignores: *Ignores, directory: []const u8) void {
        assert(ignores.base.capacity() == scylla.limits.path_bytes_max);
        assert(directory.len <= std.math.maxInt(u32));

        ignores.base.clear();

        if (directory.len == 0) return;

        var scratch: [scylla.limits.path_bytes_max]u8 = undefined;
        const length = scylla.path.normalised_into(&scratch, directory) catch |err| switch (err) {
            error.Overflow => return,
        };

        ignores.base.push(scratch[0..length]) catch unreachable;
    }

    pub fn excludes_resolve(
        ignores: *Ignores,
        io: std.Io,
        log: Log,
        environment: *const std.process.Environ.Map,
    ) void {
        const resolved: scylla.config.Environment = .init(environment, "");
        var buffer: [scylla.limits.path_bytes_max]u8 = undefined;
        const file = FileWalk.Excludes.path_of(io, &resolved, &buffer) orelse return;

        ignores.gitignore.excludes_set(file) catch |err| switch (err) {
            error.ArenaExhausted,
            error.FilesExhausted,
            error.LinesExhausted,
            error.PathTooLong,
            error.TextExhausted,
            => log.line("skipping a git excludes file whose path is too long", .{}),
        };
    }

    pub fn apply(ignores: *Ignores, draft: *const Draft, root: []const u8) void {
        assert(root.len <= scylla.limits.path_bytes_max);

        ignores.globs.root_clear();
        ignores.globs.exclude_clear();
        ignores.globs.include_clear();
        ignores.globs.per_file_clear();
        ignores.include_text.clear();
        ignores.include_tracked.clear();
        ignores.root_apply(root);
        ignores.patterns_apply(draft, .exclude);
        ignores.patterns_apply(draft, .extend_exclude);
        ignores.include_track(draft, .include);
        ignores.include_track(draft, .extend_include);

        const include_replaced = draft.include_replaced or draft.includes.count() > 0;

        if (include_replaced) {
            ignores.patterns_apply(draft, .include);
            ignores.patterns_apply(draft, .extend_include);
        }

        ignores.exclude_forced = draft.force_exclude;
        ignores.gitignore_respected = draft.respect_gitignore;
        ignores.include_replaced = include_replaced;
        ignores.root = root;
        ignores.skipped = if (draft.exclude_replaced) &skipped_replaced else &skipped;

        if (!include_replaced) assert(ignores.globs.includes.empty());
    }

    fn root_apply(ignores: *Ignores, root: []const u8) void {
        assert(root.len <= scylla.limits.path_bytes_max);
        assert(ignores.base.count() <= scylla.limits.path_bytes_max);

        const base = ignores.base.const_slice();

        if (base.len > 0) ignores.glob_base_set(base);

        if (root.len == 0) {
            if (base.len > 0) ignores.glob_root_set(base);

            return;
        }

        const stands_alone = scylla.path.is_absolute(root) or base.len == 0;

        if (stands_alone) {
            ignores.glob_root_set(root);

            return;
        }

        var buffer: [scylla.limits.path_bytes_max]u8 = undefined;

        if (scylla.path.join(&buffer, &.{ .base = base, .relative = root })) |length| {
            ignores.glob_root_set(buffer[0..length]);
        } else |err| switch (err) {
            error.Overflow => ignores.glob_root_set(root),
        }
    }

    fn glob_base_set(ignores: *Ignores, base: []const u8) void {
        assert(base.len > 0);
        assert(base.len <= scylla.limits.path_bytes_max);

        ignores.globs.base_set(base) catch |err| switch (err) {
            error.Overflow => settings_log.line(
                "the glob base is ignored; it is longer than {d} bytes",
                .{scylla.limits.path_bytes_max},
            ),
        };
    }

    fn glob_root_set(ignores: *Ignores, root: []const u8) void {
        assert(root.len > 0);
        assert(root.len <= scylla.limits.path_bytes_max);

        ignores.globs.root_set(root) catch |err| switch (err) {
            error.Overflow => settings_log.line(
                "the glob root is ignored; it is longer than {d} bytes",
                .{scylla.limits.path_bytes_max},
            ),
        };
    }

    fn patterns_apply(ignores: *Ignores, draft: *const Draft, target: Draft.Target) void {
        var patterns = draft.glob_patterns(target);

        for (0..patterns.remaining) |_| {
            const pattern = patterns.next() orelse break;

            const added = switch (target) {
                .exclude, .extend_exclude => ignores.exclude(pattern),
                .extend_include, .include => ignores.include(pattern),
            };

            added catch |err| skipped_log(err, pattern);
        }

        assert(patterns.remaining == 0);
    }

    fn include_track(ignores: *Ignores, draft: *const Draft, target: Draft.Target) void {
        assert(target == .include or target == .extend_include);

        var patterns = draft.glob_patterns(target);

        for (0..patterns.remaining) |_| {
            const pattern = patterns.next() orelse break;
            if (ignores.include_tracked.full()) break;

            const first = ignores.globs.per_file_patterns.count();

            Draft.pattern_push_into(
                &ignores.globs.per_file_patterns,
                pattern,
            ) catch |err| switch (err) {
                error.BraceTooDeep,
                error.BraceUnclosed,
                error.BytesExhausted,
                error.ClassesExhausted,
                error.ClassUnclosed,
                error.DoubleStarComponent,
                error.Empty,
                error.EscapeUnfinished,
                error.PatternsExhausted,
                error.VariantsExhausted,
                => continue,
            };

            const end = ignores.globs.per_file_patterns.count();
            const span = ignores.include_text.intern(pattern) catch {
                ignores.globs.per_file_patterns.truncate(first);

                break;
            };

            assert(end > first);

            ignores.include_tracked.push(.{
                .claimed = false,
                .end = end,
                .first = first,
                .text = span,
                .unclaimed = false,
            });
        }

        assert(ignores.include_tracked.count() <= ignores.include_tracked.capacity());
    }

    pub fn include_observe(ignores: *Ignores, path_found: []const u8, claimed: bool) void {
        assert(path_found.len > 0);
        assert(ignores.include_tracked.count() <= ignores.include_tracked.capacity());

        if (ignores.include_tracked.empty()) return;

        var scratch: [scylla.limits.path_bytes_max]u8 = undefined;
        const relative = ignores.globs.relative_of(path_found, &scratch);

        for (ignores.include_tracked.slice()) |*entry| {
            assert(entry.first < entry.end);
            assert(entry.end <= ignores.globs.per_file_patterns.count());

            const rows = scylla.Span.between(.{ .start = entry.first, .stop = entry.end });
            if (!ignores.globs.per_file_patterns.matches_within(
                &ignores.globs.scratch,
                rows,
                relative,
            )) continue;

            if (claimed) {
                entry.claimed = true;
            } else {
                entry.unclaimed = true;
            }
        }
    }

    pub fn unclaimed_includes_warn(ignores: *Ignores) void {
        assert(ignores.include_tracked.count() <= ignores.include_tracked.capacity());

        for (ignores.include_tracked.slice()) |*entry| {
            if (!entry.unclaimed) continue;
            if (entry.claimed) continue;

            const pattern = ignores.include_text.slice_of(entry.text);
            const shown = scan_module.utf8_or(&.{ .bytes = pattern, .fallback = "<pattern>" });

            settings_log.line(
                "warning: include pattern '{s}' matched only files no language reads",
                .{shown},
            );

            entry.unclaimed = false;
        }
    }

    pub fn named_excluded(ignores: *Ignores, named: []const u8) bool {
        assert(named.len > 0);

        if (!ignores.exclude_forced) return false;
        return ignores.path_excluded(named);
    }

    pub fn path_excluded(ignores: *Ignores, named: []const u8) bool {
        assert(named.len > 0);
        assert(ignores.base.capacity() == scylla.limits.path_bytes_max);

        var scratch: [scylla.limits.path_bytes_max]u8 = undefined;
        const relative = ignores.globs.relative_of(named, &scratch);
        var component_start: usize = 0;

        for (0..relative.len + 1) |end| {
            if (end < relative.len) {
                if (!scylla.path.is_separator(relative[end])) continue;
            }

            const component = relative[component_start..end];

            component_start = end + 1;

            if (component.len == 0) continue;
            if (name_skipped(ignores.skipped, component)) return true;
            if (ignores.globs.exclude_matches(relative[0..end])) return true;
        }

        return false;
    }

    pub fn included(ignores: *Ignores, path_found: []const u8) bool {
        assert(path_found.len > 0);

        if (!ignores.include_replaced) {
            assert(ignores.globs.includes.empty());

            return true;
        }

        if (ignores.globs.includes.empty()) return false;

        var scratch: [scylla.limits.path_bytes_max]u8 = undefined;
        const relative = ignores.globs.relative_of(path_found, &scratch);

        return ignores.globs.include_matches(relative);
    }

    pub fn exclude(ignores: *Ignores, pattern: []const u8) scylla.glob.Error!void {
        assert(pattern.len > 0);
        assert(ignores.gitignore.count() <= directory_count_max);

        return Draft.pattern_push_into(&ignores.globs.excludes, pattern);
    }

    pub fn include(ignores: *Ignores, pattern: []const u8) scylla.glob.Error!void {
        assert(pattern.len > 0);
        assert(ignores.gitignore.count() <= directory_count_max);

        return Draft.pattern_push_into(&ignores.globs.includes, pattern);
    }
};

pub const RecordError = error{ EntriesExhausted, PathInvalid, PathTooLong };
const depth_max: u32 = 64;
const directory_count_max: u32 = 16_384;
const ignore_bytes_per_line: u32 = 16;
const ignore_lines_per_glob: u32 = 8;
const nested_count_max = Discovery.configuration_count_max;
const skipped_cache = ".tigerstyle_cache";
const skipped = FileWalk.skipped_default ++ [_][]const u8{skipped_cache};
const skipped_replaced = [_][]const u8{skipped_cache};

pub fn init(gpa: std.mem.Allocator, capacity: *const Capacity) std.mem.Allocator.Error!Workspace {
    assert(capacity.entry_count_max > 0);
    assert(capacity.entry_bytes_max >= capacity.path_bytes_max);
    assert(capacity.walk_count_max >= capacity.entry_count_max);
    assert(capacity.walk_bytes_max >= capacity.entry_bytes_max);

    var entries: FileWalk = try .init(gpa, .{
        .arena_bytes_max = capacity.entry_bytes_max,
        .depth_max = depth_max,
        .entry_count_max = capacity.entry_count_max,
        .pending_max = capacity.entry_count_max,
    });

    errdefer entries.deinit(gpa);

    var walk: FileWalk = try .init(gpa, .{
        .arena_bytes_max = capacity.walk_bytes_max,
        .depth_max = depth_max,
        .entry_count_max = capacity.walk_count_max,
        .pending_max = capacity.walk_count_max,
    });

    errdefer walk.deinit(gpa);

    var nested: scylla.ArrayType(scylla.Span) = try .init(gpa, nested_count_max);
    errdefer nested.deinit(gpa);

    const nested_text: scylla.Buffer = try .init(gpa, nested_count_max * capacity.path_bytes_max);

    return .{
        .entries = entries,
        .failures = 0,
        .log = .{ .silent = false },
        .nested = nested,
        .nested_pushed = 0,
        .nested_reported = false,
        .nested_text = nested_text,
        .path_bytes_max = capacity.path_bytes_max,
        .stdin_excluded = false,
        .walk = walk,
    };
}

pub fn clear(workspace: *Workspace) void {
    workspace.entries.entries.clear();
    workspace.entries.arena.clear();
    workspace.entries.scratch.clear();
    workspace.entries.stack.clear();
    workspace.failures = 0;
    workspace.nested.clear();
    workspace.nested_pushed = 0;
    workspace.nested_reported = false;
    workspace.nested_text.clear();
    workspace.stdin_excluded = false;

    assert(workspace.count() == 0);
    assert(workspace.failures == 0);
}

pub fn failure_count(workspace: *const Workspace) u32 {
    return workspace.failures;
}

pub fn deinit(workspace: *Workspace, gpa: std.mem.Allocator) void {
    assert(workspace.path_bytes_max > 0);

    workspace.entries.deinit(gpa);
    workspace.nested.deinit(gpa);
    workspace.nested_text.deinit(gpa);
    workspace.walk.deinit(gpa);
    workspace.* = undefined;
}

pub fn collect(
    workspace: *Workspace,
    io: std.Io,
    paths: []const []const u8,
    ignores: *Ignores,
    discovered: ?*const Discovered,
) Discovery.Error!void {
    assert(workspace.count() == 0);
    assert(paths.len > 0);
    if (discovered) |held| assert(held.discovery.configurations.capacity() > 0);

    const stdin_named = if (discovered) |held| held.stdin_named() else null;

    workspace.stdin_excluded = false;

    for (paths) |argument| {
        const piped = std.mem.eql(u8, argument, "-");
        const directory = !piped and scylla.path.is_directory(io, argument);
        const named = if (piped) stdin_named else argument;

        if (named) |held| {
            if (discovered) |found| try found.apply(ignores, held, origin_of(directory));

            if (ignores.named_excluded(held)) {
                if (piped) workspace.stdin_excluded = true;

                continue;
            }
        }

        if (directory) {
            try workspace.tree_scan(io, argument, ignores, discovered);

            continue;
        }

        workspace.argument_record(argument);
    }

    workspace.settle();
}

fn origin_of(directory: bool) Discovery.Origin {
    return if (directory) .directory else .file;
}

fn argument_record(workspace: *Workspace, argument: []const u8) void {
    assert(argument.len > 0);

    const shown = scan_module.utf8_or(&.{ .bytes = argument, .fallback = "<path>" });

    workspace.record(argument) catch |err| {
        workspace.failures += 1;

        switch (err) {
            error.EntriesExhausted => {
                workspace.log.line(
                    "error: cannot read {s}: workspace exceeded the {d} file bound",
                    .{ shown, workspace.entries.entries.capacity() },
                );
            },
            error.PathInvalid => {
                workspace.log.line("error: cannot read {s}: path is not valid UTF-8", .{shown});
            },
            error.PathTooLong => {
                workspace.log.line(
                    "error: cannot read {s}: skipping a path longer than {d} bytes",
                    .{ shown, workspace.path_bytes_max },
                );
            },
        }
    };
}

fn tree_scan(
    workspace: *Workspace,
    io: std.Io,
    root: []const u8,
    ignores: *Ignores,
    discovered: ?*const Discovered,
) Discovery.Error!void {
    assert(root.len > 0);
    if (discovered) |held| assert(held.discovery.configurations.capacity() > 0);

    workspace.nested.clear();
    workspace.nested_pushed = 0;
    workspace.nested_text.clear();

    const nesting = if (discovered) |held| held.nests() else false;

    workspace.scan_nested(io, root, ignores, nesting);

    if (!nesting) return;

    var buffer: [scylla.limits.path_bytes_max]u8 = undefined;

    for (0..nested_count_max) |_| {
        const span = workspace.nested.pop() orelse return;
        const held = workspace.nested_text.slice_of(span);

        assert(held.len <= buffer.len);

        @memcpy(buffer[0..held.len], held);

        const nested_root = buffer[0..held.len];

        try discovered.?.apply(ignores, nested_root, .directory);
        workspace.scan_nested(io, nested_root, ignores, true);
    }

    assert(workspace.nested.empty());
    assert(workspace.nested_pushed <= nested_count_max);
}

pub fn count(workspace: *const Workspace) u32 {
    return workspace.entries.count();
}

pub fn path(workspace: *const Workspace, index: u32) []const u8 {
    assert(index < workspace.count());

    return workspace.entries.path_of(index);
}

pub fn record(workspace: *Workspace, bytes: []const u8) RecordError!void {
    if (!std.unicode.utf8ValidateSlice(bytes)) return error.PathInvalid;
    if (bytes.len > workspace.path_bytes_max) return error.PathTooLong;

    const entry_count_before = workspace.count();

    workspace.entries.record(bytes) catch |err| switch (err) {
        error.ArenaExhausted,
        error.DepthExceeded,
        error.EntriesExhausted,
        error.IgnoresExhausted,
        error.ListingExhausted,
        error.PathEmpty,
        error.PathTooLong,
        error.PendingExhausted,
        => return error.EntriesExhausted,
    };

    assert(workspace.count() == entry_count_before + 1);
}

pub fn scan(workspace: *Workspace, io: std.Io, root: []const u8, ignores: *Ignores) void {
    assert(root.len > 0);

    workspace.scan_nested(io, root, ignores, false);
}

fn scan_nested(
    workspace: *Workspace,
    io: std.Io,
    root: []const u8,
    ignores: *Ignores,
    nesting: bool,
) void {
    assert(root.len > 0);

    if (!std.unicode.utf8ValidateSlice(root)) {
        workspace.failures += 1;

        workspace.log.line("error: cannot read <path>: root path is not valid UTF-8", .{});

        return;
    }

    const options: FileWalk.Options = .{
        .directories = true,
        .excludes = if (ignores.globs.excludes.empty()) null else &ignores.globs,
        .ignores = if (ignores.gitignore_respected) &ignores.gitignore else null,
        .kept = if (nesting) &Configuration.file_names else &.{},
        .skipped = ignores.skipped,
    };

    workspace.walk.run(io, root, &options) catch |err| {
        workspace.walk_failure_report(io, root, ignores, err);
    };

    const nested_before = workspace.nested.count();

    if (nesting) workspace.nested_find(io, root);

    workspace.scan_record(io, ignores, nested_before);
    ignores.unclaimed_includes_warn();
}

fn walk_failure_report(
    workspace: *Workspace,
    io: std.Io,
    root: []const u8,
    ignores: *const Ignores,
    err: FileWalk.Error,
) void {
    assert(root.len > 0);

    const shown = scan_module.utf8_or(&.{ .bytes = root, .fallback = "<path>" });

    workspace.failures += 1;

    switch (err) {
        error.DepthExceeded => {
            workspace.log.line(
                "stopping the scan at {s}: directory depth exceeded the {d} directory bound",
                .{ shown, depth_max },
            );
        },
        error.ArenaExhausted => {
            workspace.log.line(
                "stopping the scan at {d} entries: path buffer exceeded the {d} byte bound",
                .{ workspace.walk.count(), workspace.walk.arena.capacity() },
            );
        },
        error.EntriesExhausted => {
            workspace.log.line(
                "stopping the scan at {d} entries: walk exceeded the {d} entry bound",
                .{ workspace.walk.count(), workspace.walk.entries.capacity() },
            );
        },
        error.IgnoresExhausted => workspace.ignores_exhausted_report(io, root, ignores),
        error.ListingExhausted => {
            workspace.log.line("stopping the scan at {s}: directory listing exceeded the bound", .{
                shown,
            });
        },
        error.PathTooLong => {
            workspace.log.line("stopping the scan at {s}: a path exceeded the {d} byte bound", .{
                shown,
                scylla.limits.path_bytes_max,
            });
        },
        error.PendingExhausted => {
            workspace.log.line(
                "stopping the scan at {s}: directory queue exceeded the {d} directory bound",
                .{ shown, workspace.walk.stack.capacity() },
            );
        },
        error.Unopenable => workspace.directory_unreadable_report(io, root),
    }

    assert(workspace.failures > 0);
}

fn ignores_exhausted_report(
    workspace: *const Workspace,
    io: std.Io,
    root: []const u8,
    ignores: *const Ignores,
) void {
    assert(root.len > 0);
    assert(ignores.gitignore.text.capacity() > 0);

    const shown = scan_module.utf8_or(&.{ .bytes = root, .fallback = "<path>" });
    var file_buffer: [scylla.limits.path_bytes_max]u8 = undefined;

    if (workspace.overflowed_ignore_file(io, root, ignores, &file_buffer)) |named| {
        const file_shown = scan_module.utf8_or(&.{ .bytes = named, .fallback = "<path>" });
        const limit = ignores.gitignore.text.capacity();

        workspace.log.line(
            "stopping the scan at {s}: ignore file {s} exceeded the {d} byte bound",
            .{ shown, file_shown, limit },
        );

        return;
    }

    if (ignores.gitignore.lines.full()) {
        workspace.log.line("stopping the scan at {s}: ignore rules exceeded the {d} line bound", .{
            shown,
            ignores.gitignore.lines.capacity(),
        });

        return;
    }

    workspace.log.line("stopping the scan at {s}: ignore rules exceeded the bound", .{shown});
}

fn overflowed_ignore_file(
    workspace: *const Workspace,
    io: std.Io,
    root: []const u8,
    ignores: *const Ignores,
    out: *[scylla.limits.path_bytes_max]u8,
) ?[]const u8 {
    assert(root.len > 0);

    const limit = ignores.gitignore.text.capacity();

    assert(limit > 0);

    const global = ignores.gitignore.excludes.const_slice();

    if (global.len > 0) {
        if (ignore_file_oversized(io, global, limit)) return global;
    }

    if (directory_ignore_oversized(io, root, limit, out)) |named| return named;

    var resolved_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;

    if (std.Io.Dir.cwd().realPathFile(io, root, &resolved_buffer)) |length| {
        var current: []const u8 = resolved_buffer[0..length];

        for (0..depth_max) |_| {
            const parent = scylla.path.directory_of(current);
            if (parent.len == 0) break;
            if (parent.len >= current.len) break;

            if (directory_ignore_oversized(io, parent, limit, out)) |named| return named;

            current = parent;
        }
    } else |err| switch (scylla.path.system_error_of(err)) {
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
    }

    const walked = workspace.walk.count();

    for (0..walked) |step| {
        const entry = workspace.walk.path_of(walked - 1 - @as(u32, @intCast(step)));
        if (!scylla.path.is_directory(io, entry)) continue;

        if (directory_ignore_oversized(io, entry, limit, out)) |named| return named;
    }

    return null;
}

fn directory_ignore_oversized(
    io: std.Io,
    directory: []const u8,
    limit: u32,
    out: *[scylla.limits.path_bytes_max]u8,
) ?[]const u8 {
    assert(directory.len > 0);
    assert(limit > 0);

    const names = [_][]const u8{ ".gitignore", ".git/info/exclude" };

    for (names) |name| {
        const length = scylla.path.join(
            out,
            &.{ .base = directory, .relative = name },
        ) catch |err| switch (err) {
            error.Overflow => continue,
        };

        if (ignore_file_oversized(io, out[0..length], limit)) return out[0..length];
    }

    switch (FileWalk.Excludes.local_of(io, &.{ .home = null, .repository = directory }, out)) {
        .disabled, .unset => {},
        .path => |local| {
            if (ignore_file_oversized(io, local, limit)) return local;
        },
    }

    return null;
}

fn ignore_file_oversized(io: std.Io, file_path: []const u8, limit: u32) bool {
    assert(file_path.len > 0);
    assert(limit > 0);

    const stat = scylla.path.stat_of(io, file_path) orelse return false;

    return stat.size >= limit;
}

fn directory_unreadable_report(
    workspace: *const Workspace,
    io: std.Io,
    directory: []const u8,
) void {
    assert(directory.len > 0);

    const shown = scan_module.utf8_or(&.{ .bytes = directory, .fallback = "<path>" });

    if (std.Io.Dir.cwd().openDir(io, directory, .{ .iterate = true })) |opened| {
        opened.close(io);
        workspace.log.line("error: cannot read {s}: directory could not be opened", .{shown});
    } else |open_error| {
        const system_error = scylla.path.system_error_of(open_error);

        const reason = scylla.path.error_text(
            system_error,
            scylla.path.platform_native,
        ) orelse @errorName(open_error);

        assert(reason.len > 0);

        workspace.log.line("error: cannot read {s}: {s}", .{ shown, reason });
    }
}

fn nested_find(workspace: *Workspace, io: std.Io, root: []const u8) void {
    assert(root.len > 0);

    const walked = workspace.walk.count();
    const trimmed = scylla.path.trimmed(root);
    var storage: [nested_count_max]u32 = undefined;
    var candidates: scylla.ArrayType(u32) = .init_storage(&storage);

    for (0..walked) |index| {
        const found = workspace.walk.path_of(@intCast(index));
        if (!is_configuration_name(scylla.path.file_name(found))) continue;
        if (!scylla.path.is_file(io, found)) continue;

        const directory = scylla.path.directory_of(found);

        assert(directory.len > 0);

        if (Discovery.paths_same(&.{ .first = directory, .second = trimmed })) continue;

        candidates.pushed(@intCast(index)) catch |err| switch (err) {
            error.Overflow => {
                workspace.nested_overflow_log();

                break;
            },
        };
    }

    for (candidates.const_slice(), 0..) |index, position| {
        const directory = scylla.path.directory_of(workspace.walk.path_of(index));
        if (workspace.candidate_covered(candidates.const_slice(), position)) continue;

        if (workspace.nested_pushed == nested_count_max) {
            workspace.nested_overflow_log();

            return;
        }

        const span = workspace.nested_text.intern(directory) catch |err| switch (err) {
            error.Overflow => {
                workspace.nested_overflow_log();

                return;
            },
        };

        workspace.nested.pushed(span) catch |err| switch (err) {
            error.Overflow => {
                workspace.nested_overflow_log();

                return;
            },
        };

        workspace.nested_pushed += 1;
    }
}

fn candidate_covered(workspace: *const Workspace, candidates: []const u32, position: usize) bool {
    assert(position < candidates.len);

    const directory = scylla.path.directory_of(workspace.walk.path_of(candidates[position]));

    for (candidates, 0..) |index, other| {
        if (other == position) continue;

        const outer = scylla.path.directory_of(workspace.walk.path_of(index));

        if (Discovery.paths_same(&.{ .first = outer, .second = directory })) {
            if (other < position) return true;

            continue;
        }

        if (scylla.path.contains(&.{ .directory = outer, .path = directory })) return true;
    }

    return false;
}

fn nested_overflow_log(workspace: *Workspace) void {
    if (workspace.nested_reported) return;

    settings_log.line("more than {d} nested configurations; the rest walk by their parent", .{
        nested_count_max,
    });

    workspace.nested_reported = true;
}

fn is_configuration_name(name: []const u8) bool {
    assert(name.len > 0);

    for (Configuration.file_names) |file_name| {
        if (std.mem.eql(u8, name, file_name)) return true;
    }

    return false;
}

fn nested_holds(workspace: *const Workspace, found: []const u8, nested_before: u32) bool {
    assert(found.len > 0);
    assert(nested_before <= workspace.nested.count());

    for (workspace.nested.const_slice()[nested_before..]) |span| {
        const directory = workspace.nested_text.slice_of(span);

        if (scylla.path.contains(&.{ .directory = directory, .path = found })) return true;
    }

    return false;
}

fn scan_record(workspace: *Workspace, io: std.Io, ignores: *Ignores, nested_before: u32) void {
    assert(nested_before <= workspace.nested.count());

    const walked = workspace.walk.count();

    for (0..walked) |index| {
        const found = workspace.walk.path_of(@intCast(index));
        if (workspace.nested_holds(found, nested_before)) continue;

        if (scylla.path.is_directory(io, found)) {
            workspace.directory_readable_check(io, found);

            continue;
        }

        const claimed = languages.of_path(found) != null;

        ignores.include_observe(found, claimed);

        if (!ignores.included(found)) continue;
        if (!claimed) continue;

        workspace.entries.record(found) catch |err| {
            workspace.record_failure_report(err);

            return;
        };
    }

    assert(workspace.walk.count() == walked);
}

fn directory_readable_check(workspace: *Workspace, io: std.Io, directory: []const u8) void {
    assert(directory.len > 0);
    assert(workspace.failures < std.math.maxInt(u32));

    if (std.Io.Dir.cwd().openDir(io, directory, .{ .iterate = true })) |opened| {
        opened.close(io);
    } else |open_error| {
        const shown = scan_module.utf8_or(&.{ .bytes = directory, .fallback = "<path>" });
        const system_error = scylla.path.system_error_of(open_error);

        const reason = scylla.path.error_text(
            system_error,
            scylla.path.platform_native,
        ) orelse @errorName(open_error);

        workspace.log.line("error: cannot read {s}: {s}", .{ shown, reason });

        workspace.failures += 1;
    }
}

fn record_failure_report(
    workspace: *Workspace,
    err: (FileWalk.CapacityError || FileWalk.InputError),
) void {
    workspace.failures += 1;

    switch (err) {
        error.ArenaExhausted => {
            workspace.log.line(
                "stopping the scan at {d} files: workspace path buffer exceeded the {d} byte bound",
                .{ workspace.entries.count(), workspace.entries.arena.capacity() },
            );
        },
        error.EntriesExhausted => {
            workspace.log.line(
                "stopping the scan at {d} files: workspace exceeded the {d} file bound",
                .{ workspace.entries.count(), workspace.entries.entries.capacity() },
            );
        },
        error.DepthExceeded,
        error.IgnoresExhausted,
        error.ListingExhausted,
        error.PathEmpty,
        error.PathTooLong,
        error.PendingExhausted,
        => workspace.log.line(
            "stopping the scan at {d} files: {t}",
            .{ workspace.entries.count(), err },
        ),
    }

    assert(workspace.failures > 0);
}

fn settle(workspace: *Workspace) void {
    const entry_count_before = workspace.count();

    workspace.entries.sort();
    workspace.entries.dedup();

    assert(workspace.count() <= entry_count_before);
}

fn name_skipped(names: []const []const u8, component: []const u8) bool {
    assert(component.len > 0);
    assert(names.len > 0);

    for (names) |name| {
        if (std.mem.eql(u8, name, component)) return true;
    }

    return false;
}

fn skipped_log(err: scylla.glob.Error, pattern: []const u8) void {
    assert(pattern.len > 0);

    const shown = scan_module.utf8_or(&.{ .bytes = pattern, .fallback = "<pattern>" });

    assert(shown.len > 0);

    settings_log.line("a pattern is skipped: {s} ({s})", .{ scylla.glob.message(err), shown });
}

fn scanned(ignore: []const u8, respected: bool) !u32 {
    assert(ignore.len > 0);

    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace: Workspace = try .init(gpa, &Limits.default.workspace());
    defer workspace.deinit(gpa);

    var ignores: Ignores = try .init(gpa, Limits.default.ignores());
    defer ignores.deinit(gpa);

    var temporary = std.testing.tmpDir(.{ .iterate = false });
    defer temporary.cleanup();

    try temporary.dir.createDirPath(io, "generated");
    try temporary.dir.writeFile(io, .{ .sub_path = "generated/keep.rs", .data = "fn main() {}\n" });
    try temporary.dir.writeFile(io, .{ .sub_path = "generated.rs", .data = "fn main() {}\n" });
    try temporary.dir.writeFile(io, .{ .sub_path = ".gitignore", .data = ignore });

    var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_length = try temporary.dir.realPath(io, &root_buffer);

    ignores.gitignore_respected = respected;

    workspace.scan(io, root_buffer[0..root_length], &ignores);
    workspace.settle();

    if (workspace.count() == 1) {
        try std.testing.expect(std.mem.endsWith(u8, workspace.path(0), "generated.rs"));
    }

    return workspace.count();
}

fn scanned_past(options: struct { note_count: u32, source_count: u32 }) !u32 {
    assert(options.source_count > 0);
    assert(options.note_count > 0);

    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var capacity = Limits.default.workspace();

    capacity.entry_count_max = 4;

    var workspace: Workspace = try .init(gpa, &capacity);
    defer workspace.deinit(gpa);

    var ignores: Ignores = try .init(gpa, Limits.default.ignores());
    defer ignores.deinit(gpa);

    var temporary = std.testing.tmpDir(.{ .iterate = false });
    defer temporary.cleanup();

    try temporary.dir.createDirPath(io, "nested");

    var name_buffer: [32]u8 = undefined;

    for (0..options.note_count) |index| {
        const name = try std.mem.print(&name_buffer, "note_{d}.txt", .{index});

        try temporary.dir.writeFile(io, .{ .sub_path = name, .data = "notes\n" });
    }

    for (0..options.source_count) |index| {
        const name = try std.mem.print(&name_buffer, "nested/source_{d}.rs", .{index});

        try temporary.dir.writeFile(io, .{ .sub_path = name, .data = "fn main() {}\n" });
    }

    var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_length = try temporary.dir.realPath(io, &root_buffer);

    workspace.scan(io, root_buffer[0..root_length], &ignores);

    return workspace.count();
}

test "files no language reads leave the workspace to the source files" {
    try std.testing.expectEqual(
        @as(u32, 3),
        try scanned_past(.{ .note_count = 12, .source_count = 3 }),
    );
}

test "source files past the workspace are refused" {
    try std.testing.expectEqual(
        @as(u32, 4),
        try scanned_past(.{ .note_count = 12, .source_count = 6 }),
    );
}

test "a negation reopens what an earlier pattern shut" {
    try std.testing.expectEqual(@as(u32, 2), try scanned("generated\n!generated\n", true));
    try std.testing.expectEqual(@as(u32, 1), try scanned("generated\n", true));
}

test "a directory pattern does not shut a file" {
    try std.testing.expectEqual(@as(u32, 1), try scanned("generated/\n", true));
}

test "an ignore file is read only when asked" {
    try std.testing.expectEqual(@as(u32, 2), try scanned("generated\n", false));
}

test record {
    var workspace: Workspace = try .init(std.testing.allocator, &Limits.default.workspace());
    defer workspace.deinit(std.testing.allocator);

    try workspace.record("/tmp/main.rs");
    try workspace.record("/tmp/other.py");
    try std.testing.expectEqual(@as(u32, 2), workspace.count());
    try std.testing.expectEqualStrings("/tmp/main.rs", workspace.path(0));
    try std.testing.expectEqualStrings("/tmp/other.py", workspace.path(1));
}

test "a long path is refused" {
    var capacity = Limits.default.workspace();

    capacity.path_bytes_max = 16;

    var workspace: Workspace = try .init(std.testing.allocator, &capacity);
    defer workspace.deinit(std.testing.allocator);

    const refused = workspace.record("/tmp/a-very-long-path/main.rs");

    try std.testing.expectError(error.PathTooLong, refused);
    try std.testing.expectEqual(@as(u32, 0), workspace.count());
}

test "a path tigerstyle lsp cannot spell is refused" {
    var workspace: Workspace = try .init(std.testing.allocator, &Limits.default.workspace());
    defer workspace.deinit(std.testing.allocator);

    try std.testing.expectError(error.PathInvalid, workspace.record("/tmp/\xed\xa0\x80a.rs"));
    try std.testing.expectEqual(@as(u32, 0), workspace.count());
}

test collect {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace: Workspace = try .init(gpa, &Limits.default.workspace());
    defer workspace.deinit(gpa);

    var ignores: Ignores = try .init(gpa, Limits.default.ignores());
    defer ignores.deinit(gpa);

    var draft: Draft = try .init(gpa, Limits.default.draft());
    defer draft.deinit(gpa);

    var temporary = std.testing.tmpDir(.{ .iterate = false });
    defer temporary.cleanup();

    try temporary.dir.createDirPath(io, "nested");
    try temporary.dir.createDirPath(io, "target");
    try temporary.dir.writeFile(io, .{ .sub_path = "main.rs", .data = "fn main() {}\n" });
    try temporary.dir.writeFile(io, .{ .sub_path = "nested/other.py", .data = "x = 1\n" });
    try temporary.dir.writeFile(io, .{ .sub_path = "nested/skip.py", .data = "x = 1\n" });
    try temporary.dir.writeFile(io, .{ .sub_path = "notes.txt", .data = "notes\n" });
    try temporary.dir.writeFile(io, .{ .sub_path = "target/build.rs", .data = "fn main() {}\n" });

    var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_length = try temporary.dir.realPath(io, &root_buffer);
    const discovered: ?*const Discovered = null;

    try draft.glob_add("**/skip.py", .exclude);
    ignores.apply(&draft, "");
    try workspace.collect(io, &.{root_buffer[0..root_length]}, &ignores, discovered);

    try std.testing.expectEqual(@as(u32, 2), workspace.count());
    try std.testing.expect(std.mem.endsWith(u8, workspace.path(0), "main.rs"));
    try std.testing.expect(std.mem.endsWith(u8, workspace.path(1), "other.py"));
}

const Tree = struct {
    root_buffer: [std.Io.Dir.max_path_bytes]u8,
    root_length: usize,
    temporary: std.testing.TmpDir,

    fn init(tree: *Tree) !void {
        const io = std.testing.io;

        tree.temporary = std.testing.tmpDir(.{ .iterate = false });
        errdefer tree.temporary.cleanup();

        const files = [_][]const u8{
            "node_modules/a.py",
            "orders/migrations/m.py",
            "src/m.py",
            "tests/m.py",
            "top.py",
        };

        for (files) |name| {
            try tree.temporary.dir.createDirPath(io, std.Io.Dir.path.dirname(name) orelse ".");
            try tree.temporary.dir.writeFile(io, .{ .sub_path = name, .data = "x = 1\n" });
        }

        tree.root_length = try tree.temporary.dir.realPath(io, &tree.root_buffer);

        assert(tree.root_length > 0);
    }

    fn root(tree: *const Tree) []const u8 {
        assert(tree.root_length > 0);

        return tree.root_buffer[0..tree.root_length];
    }

    fn collected(tree: *const Tree, draft: *const Draft, named: []const u8) !u32 {
        assert(named.len < std.Io.Dir.max_path_bytes);

        const gpa = std.testing.allocator;
        var workspace: Workspace = try .init(gpa, &Limits.default.workspace());
        defer workspace.deinit(gpa);

        var ignores: Ignores = try .init(gpa, Limits.default.ignores());
        defer ignores.deinit(gpa);

        var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const path_named = if (named.len == 0)
            tree.root()
        else
            try std.mem.print(&path_buffer, "{s}/{s}", .{ tree.root(), named });

        const discovered: ?*const Discovered = null;

        ignores.apply(draft, tree.root());
        try workspace.collect(std.testing.io, &.{path_named}, &ignores, discovered);

        return workspace.count();
    }
};

test "an exclude key replaces the skipped directories and an extend key keeps them" {
    const gpa = std.testing.allocator;
    var tree: Tree = undefined;

    try tree.init();
    defer tree.temporary.cleanup();

    var draft: Draft = try .init(gpa, Limits.default.draft());
    defer draft.deinit(gpa);

    try std.testing.expectEqual(@as(u32, 4), try tree.collected(&draft, ""));
    try draft.glob_add("**/migrations/**", .extend_exclude);
    try std.testing.expectEqual(@as(u32, 3), try tree.collected(&draft, ""));

    draft.exclude_replaced = true;

    try std.testing.expectEqual(@as(u32, 4), try tree.collected(&draft, ""));
}

test "an extend include adds to the include set without narrowing the walk" {
    const gpa = std.testing.allocator;
    var tree: Tree = undefined;

    try tree.init();
    defer tree.temporary.cleanup();

    var draft: Draft = try .init(gpa, Limits.default.draft());
    defer draft.deinit(gpa);

    try draft.glob_add("src/**", .extend_include);
    try std.testing.expectEqual(@as(u32, 4), try tree.collected(&draft, ""));
    try draft.glob_add("tests/**", .include);
    try std.testing.expectEqual(@as(u32, 2), try tree.collected(&draft, ""));

    draft.clear();
    draft.include_replaced = true;

    try std.testing.expectEqual(@as(u32, 0), try tree.collected(&draft, ""));
}

test "a forced exclusion applies to a path named on the command line" {
    const gpa = std.testing.allocator;

    const Case = struct {
        pattern: []const u8,
        neighbour_count: u32,
    };

    const cases = [_]Case{
        .{ .pattern = "**/migrations/**", .neighbour_count = 1 },
        .{ .pattern = "orders/migrations/m.py", .neighbour_count = 1 },
        .{ .pattern = "m.py", .neighbour_count = 0 },
        .{ .pattern = "migrations", .neighbour_count = 1 },
        .{ .pattern = "**/m.py", .neighbour_count = 0 },
    };

    var tree: Tree = undefined;

    try tree.init();
    defer tree.temporary.cleanup();

    var draft: Draft = try .init(gpa, Limits.default.draft());
    defer draft.deinit(gpa);

    const migration = "orders/migrations/m.py";

    for (cases) |case| {
        draft.clear();

        try draft.glob_add(case.pattern, .exclude);
        try std.testing.expectEqual(@as(u32, 1), try tree.collected(&draft, migration));
        try std.testing.expectEqual(@as(u32, 1), try tree.collected(&draft, "src/m.py"));

        draft.force_exclude = true;

        try std.testing.expectEqual(@as(u32, 0), try tree.collected(&draft, migration));
        try std.testing.expectEqual(case.neighbour_count, try tree.collected(&draft, "src/m.py"));
    }

    draft.clear();
    draft.force_exclude = true;

    try std.testing.expectEqual(@as(u32, 0), try tree.collected(&draft, "node_modules/a.py"));
    try std.testing.expectEqual(@as(u32, 0), try tree.collected(&draft, "node_modules"));
}

test "anchored exclusions with leading dot-slash or slash match only at the config root" {
    const gpa = std.testing.allocator;
    var tree: Tree = undefined;

    try tree.init();
    defer tree.temporary.cleanup();

    try tree.temporary.dir.writeFile(std.testing.io, .{
        .sub_path = "src/top.py",
        .data = "x = 1\n",
    });

    var draft: Draft = try .init(gpa, Limits.default.draft());
    defer draft.deinit(gpa);

    try draft.glob_add("./top.py", .extend_exclude);
    try std.testing.expectEqual(@as(u32, 4), try tree.collected(&draft, ""));

    draft.clear();
    try draft.glob_add("top.py", .extend_exclude);
    try std.testing.expectEqual(@as(u32, 3), try tree.collected(&draft, ""));

    draft.clear();
    try draft.glob_add("/src", .extend_exclude);
    try std.testing.expectEqual(@as(u32, 3), try tree.collected(&draft, ""));
}

test "workspace records failures when entry count or path byte bounds overflow" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{ .iterate = false });
    defer temporary.cleanup();

    for (0..6) |index| {
        var name_buffer: [32]u8 = undefined;
        const name = try std.mem.print(&name_buffer, "source_{d}.py", .{index});

        try temporary.dir.writeFile(io, .{ .sub_path = name, .data = "x = 1\n" });
    }

    var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_length = try temporary.dir.realPath(io, &root_buffer);
    const root = root_buffer[0..root_length];
    var ignores: Ignores = try .init(gpa, Limits.default.ignores());
    defer ignores.deinit(gpa);

    var entry_capacity = Limits.default.workspace();

    entry_capacity.entry_count_max = 3;

    var entry_workspace: Workspace = try .init(gpa, &entry_capacity);
    defer entry_workspace.deinit(gpa);

    entry_workspace.scan(io, root, &ignores);

    try std.testing.expectEqual(@as(u32, 3), entry_workspace.count());
    try std.testing.expect(entry_workspace.failure_count() > 0);

    var byte_capacity = Limits.default.workspace();
    const limit_bytes: u32 = @intCast(root.len + 32);

    byte_capacity.entry_bytes_max = limit_bytes;
    byte_capacity.path_bytes_max = limit_bytes;

    var byte_workspace: Workspace = try .init(gpa, &byte_capacity);
    defer byte_workspace.deinit(gpa);

    byte_workspace.scan(io, root, &ignores);

    try std.testing.expect(byte_workspace.count() < 6);
    try std.testing.expect(byte_workspace.failure_count() > 0);
}

test "a gitignore past 16 KiB walks cleanly and an oversized one identifies itself" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{ .iterate = false });
    defer temporary.cleanup();

    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(gpa);

    for (0..700) |index| {
        try body.print(gpa, "ignored_generated_path_{d:0>4}.tmp\n", .{index});
    }

    try std.testing.expect(body.items.len > 1 << 14);
    try temporary.dir.writeFile(io, .{ .sub_path = ".gitignore", .data = body.items });
    try temporary.dir.writeFile(io, .{ .sub_path = "keep.py", .data = "x = 1\n" });

    var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_length = try temporary.dir.realPath(io, &root_buffer);
    const root = root_buffer[0..root_length];
    var workspace: Workspace = try .init(gpa, &Limits.default.workspace());
    defer workspace.deinit(gpa);

    var ignores: Ignores = try .init(gpa, Limits.default.ignores());
    defer ignores.deinit(gpa);

    workspace.scan(io, root, &ignores);

    try std.testing.expectEqual(@as(u32, 1), workspace.count());
    try std.testing.expectEqual(@as(u32, 0), workspace.failure_count());

    var tight_capacity = Limits.default.ignores();

    tight_capacity.text_bytes_max = 1 << 10;

    var tight_ignores: Ignores = try .init(gpa, tight_capacity);
    defer tight_ignores.deinit(gpa);

    var path_buffer: [scylla.limits.path_bytes_max]u8 = undefined;
    const found = workspace.overflowed_ignore_file(io, root, &tight_ignores, &path_buffer);

    try std.testing.expect(found != null);
    try std.testing.expect(std.mem.endsWith(u8, found.?, "/.gitignore"));

    workspace.clear();
    workspace.scan(io, root, &tight_ignores);

    try std.testing.expect(workspace.failure_count() > 0);
}

test "a directory with over 4096 sibling subdirectories walks every file" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{ .iterate = false });
    defer temporary.cleanup();

    const sibling_count: u32 = 4_100;
    var name_buffer: [32]u8 = undefined;

    for (0..sibling_count) |index| {
        const directory_name = try std.mem.print(&name_buffer, "d{d:0>4}", .{index});

        try temporary.dir.createDir(io, directory_name, .default_dir);

        if (index < 8) {
            const file_name = try std.mem.print(&name_buffer, "d{d:0>4}/a.py", .{index});

            try temporary.dir.writeFile(io, .{ .sub_path = file_name, .data = "x = 1\n" });
        }
    }

    var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_length = try temporary.dir.realPath(io, &root_buffer);
    const root = root_buffer[0..root_length];
    var workspace: Workspace = try .init(gpa, &Limits.default.workspace());
    defer workspace.deinit(gpa);

    var ignores: Ignores = try .init(gpa, Limits.default.ignores());
    defer ignores.deinit(gpa);

    workspace.scan(io, root, &ignores);

    try std.testing.expectEqual(@as(u32, 8), workspace.count());
    try std.testing.expectEqual(@as(u32, 0), workspace.failure_count());
}

test "include tracking marks patterns matching only unclaimed extensions" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{ .iterate = false });
    defer temporary.cleanup();

    try temporary.dir.createDirPath(io, "src");
    try temporary.dir.writeFile(io, .{ .sub_path = "src/a.py", .data = "x = 1\n" });
    try temporary.dir.writeFile(io, .{ .sub_path = "src/readme.md", .data = "doc\n" });
    try temporary.dir.writeFile(io, .{ .sub_path = "c.pyx", .data = "x = 1\n" });

    var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_length = try temporary.dir.realPath(io, &root_buffer);
    const root = root_buffer[0..root_length];
    var draft: Draft = try .init(gpa, Limits.default.draft());
    defer draft.deinit(gpa);

    var ignores: Ignores = try .init(gpa, Limits.default.ignores());
    defer ignores.deinit(gpa);

    try draft.glob_add("*.pyx", .extend_include);
    try draft.glob_add("src/**", .include);
    ignores.apply(&draft, root);

    ignores.include_observe("src/a.py", true);
    ignores.include_observe("src/readme.md", false);
    ignores.include_observe("c.pyx", false);

    try std.testing.expectEqual(@as(u32, 2), ignores.include_tracked.count());
    try std.testing.expect(ignores.include_tracked.get(0).claimed);
    try std.testing.expect(ignores.include_tracked.get(0).unclaimed);
    try std.testing.expect(!ignores.include_tracked.get(1).claimed);
    try std.testing.expect(ignores.include_tracked.get(1).unclaimed);
}
