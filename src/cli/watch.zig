const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const cli = @import("../config.zig").options;
const languages = @import("../linter.zig").languages;
const Facts = scylla.path.Stat;
const FileWalk = scylla.FileWalk;
const Lint = @import("check.zig");
const Resolver = scylla.config.Resolver;
const Stamps = scylla.watch.Stamps;

configs: Stamps,
stamps: Stamps,

const Watch = @This();

pub const Capacity = struct {
    config_count_max: u32,
    file_count_max: u32,
};

const Digest = struct {
    high: u64,
    low: u64,

    fn eql(left: Digest, right: Digest) bool {
        return left.low == right.low and left.high == right.high;
    }
};

const Hasher = struct {
    high: std.hash.Fnv1a_64,
    low: std.hash.Fnv1a_64,

    fn init() Hasher {
        var high = std.hash.Fnv1a_64.init();
        var low = std.hash.Fnv1a_64.init();

        high.update("watch-high");
        low.update("watch-low");

        return .{ .high = high, .low = low };
    }

    fn update_bytes(hasher: *Hasher, bytes: []const u8) void {
        assert(bytes.len <= std.math.maxInt(u32));

        var length_bytes: [@sizeOf(u32)]u8 = undefined;

        std.mem.writeInt(u32, &length_bytes, @intCast(bytes.len), .little);
        hasher.low.update(&length_bytes);
        hasher.low.update(bytes);
        hasher.high.update(bytes);
        hasher.high.update(&length_bytes);
    }

    fn update_stat(hasher: *Hasher, stamp: ?Facts) void {
        if (stamp) |held| {
            assert(held.nanoseconds >= 0);
            assert(held.nanoseconds < std.time.ns_per_s);

            var fields: [32]u8 = undefined;

            std.mem.writeInt(u32, fields[0..4], held.mode, .little);
            std.mem.writeInt(u32, fields[4..8], 1, .little);
            std.mem.writeInt(i64, fields[8..16], held.seconds, .little);
            std.mem.writeInt(i64, fields[16..24], held.nanoseconds, .little);
            std.mem.writeInt(u64, fields[24..32], held.size, .little);
            hasher.low.update(&fields);
            hasher.high.update(&fields);

            return;
        }

        const absent = [_]u8{0};

        hasher.low.update(&absent);
        hasher.high.update(&absent);
    }

    fn final(hasher: *Hasher) Digest {
        return .{ .high = hasher.high.final(), .low = hasher.low.final() };
    }
};

const Scope = struct {
    config: Digest,
    list: Digest,

    fn eql(left: *const Scope, right: *const Scope) bool {
        return left.config.eql(right.config) and left.list.eql(right.list);
    }
};

const Snapshot = struct {
    files: Digest,
    scope: Scope,

    fn eql(left: *const Snapshot, right: *const Snapshot) bool {
        return left.scope.eql(&right.scope) and left.files.eql(right.files);
    }
};

const Watched = struct {
    lint: *Lint,

    fn rescan(watched: *const Watched, reload_configs: bool) void {
        assert(watched.lint.options.watch);

        watched.lint.rescan(reload_configs);
    }

    fn snapshot(watched: *const Watched) Snapshot {
        assert(!watched.lint.options.paths.empty());

        return snapshot_of(watched.lint.io, watched.lint);
    }
};

const screen_clear = "\x1b[2J\x1b[H";
const sweep_count_max: u64 = 1 << 48;

const watch_kept = [_][]const u8{
    ".gitignore",
    ".tigerstyle.toml",
    "pyproject.toml",
    "tigerstyle.toml",
};

pub fn init(gpa: std.mem.Allocator, capacity: Capacity) std.mem.Allocator.Error!Watch {
    assert(capacity.config_count_max > 0);
    assert(capacity.file_count_max > 0);

    var configs: Stamps = try .init(gpa, capacity.config_count_max);
    errdefer configs.deinit(gpa);

    const stamps: Stamps = try .init(gpa, capacity.file_count_max);

    return .{ .configs = configs, .stamps = stamps };
}

pub fn run(watch: *Watch, lint: *Lint) u8 {
    assert(watch.configs.count() == 0);
    assert(watch.stamps.count() == 0);

    const watched: Watched = .{ .lint = lint };

    clear_screen(lint);

    const started = watched.snapshot();
    var previous = settled(Watched, &watched, &started.scope, .{ .reload_configs = true });

    _ = lint.sweep();

    for (0..sweep_count_max) |_| {
        scylla.watch.rest(lint.io) catch |err| switch (err) {
            error.Canceled => return cli.exit_success,
        };

        const current = watched.snapshot();
        if (current.eql(&previous)) continue;

        clear_screen(lint);

        const reload_configs = !current.scope.config.eql(previous.scope.config);

        previous = if (current.scope.eql(&previous.scope))
            current
        else
            settled(Watched, &watched, &current.scope, .{ .reload_configs = reload_configs });

        _ = lint.sweep();
    } else unreachable;
}

fn settled(
    comptime Source: type,
    source: *const Source,
    known: *const Scope,
    options: struct { reload_configs: bool },
) Snapshot {
    source.rescan(options.reload_configs);

    const loaded = source.snapshot();
    if (loaded.scope.eql(known)) return loaded;

    source.rescan(options.reload_configs or !loaded.scope.config.eql(known.config));

    const confirmed = source.snapshot();

    return if (confirmed.scope.eql(&loaded.scope)) confirmed else loaded;
}

fn clear_screen(lint: *Lint) void {
    assert(lint.options.watch);
    assert(lint.watch != null);

    if (!should_clear_screen(lint.output.format, &lint.output.terminal.target)) return;

    lint.output.bytes(screen_clear ++ "\n");
    lint.output.flush();
}

fn should_clear_screen(
    format: scylla.report.Format,
    target: *const scylla.Terminal.Target,
) bool {
    assert(@backingInt(format) < @typeInfo(scylla.report.Format).@"enum".field_names.len);

    if (!format.colors()) return false;

    const stdout_target = switch (target.*) {
        .stdout => true,
        .file, .memory, .stderr => false,
    };

    if (!stdout_target) return false;
    return target.is_tty();
}

fn snapshot_of(io: std.Io, lint: *Lint) Snapshot {
    assert(!lint.options.paths.empty());

    var config_hash = Hasher.init();
    var list_hash = Hasher.init();
    var files_hash = Hasher.init();

    if (!lint.options.isolated) {
        chain_hash(io, &lint.configuration.resolver, &config_hash);
        chain_hash(io, &lint.configuration.pyproject, &config_hash);

        for (lint.discovery.configurations.const_slice()) |*held| {
            chain_hash(io, &held.resolver, &config_hash);
            chain_hash(io, &held.pyproject, &config_hash);
        }
    }

    for (lint.options.paths.const_slice()) |argument| {
        if (std.mem.eql(u8, argument, "-")) continue;

        if (scylla.path.is_directory(io, argument)) {
            directory_hash(io, lint, argument, &.{
                .config_hash = &config_hash,
                .files_hash = &files_hash,
                .list_hash = &list_hash,
            });

            continue;
        }

        const stamp = scylla.path.stat_of(io, argument);

        list_hash.update_bytes(argument);
        files_hash.update_bytes(argument);
        files_hash.update_stat(stamp);
    }

    return .{
        .files = files_hash.final(),
        .scope = .{ .config = config_hash.final(), .list = list_hash.final() },
    };
}

fn chain_hash(io: std.Io, resolver: *const Resolver, target: *Hasher) void {
    const count = resolver.chain_count();

    assert(count <= scylla.limits.config_directory_depth_max);

    for (0..count) |index| {
        const file_path = resolver.chain_at(@intCast(index));
        const stamp = scylla.path.stat_of(io, file_path);

        target.update_bytes(file_path);
        target.update_stat(stamp);
    }
}

fn directory_hash(
    io: std.Io,
    lint: *Lint,
    root: []const u8,
    pair: *const struct { config_hash: *Hasher, files_hash: *Hasher, list_hash: *Hasher },
) void {
    assert(root.len > 0);
    assert(lint.workspace.walk.entries.capacity() > 0);

    const options: FileWalk.Options = .{
        .excludes = null,
        .ignores = if (lint.ignores.gitignore_respected) &lint.ignores.gitignore else null,
        .kept = &watch_kept,
        .skipped = lint.ignores.skipped,
    };

    lint.workspace.walk.run(io, root, &options) catch |err| switch (err) {
        error.ArenaExhausted,
        error.DepthExceeded,
        error.EntriesExhausted,
        error.IgnoresExhausted,
        error.ListingExhausted,
        error.PathTooLong,
        error.PendingExhausted,
        error.Unopenable,
        => pair.files_hash.update_bytes(@errorName(err)),
    };

    lint.workspace.walk.sort();

    for (0..lint.workspace.walk.count()) |index| {
        const found = lint.workspace.walk.path_of(@intCast(index));
        const name = scylla.path.file_name(found);

        if (is_watch_config(name)) {
            const watched = !lint.options.isolated or std.mem.eql(u8, name, ".gitignore");

            if (watched) {
                pair.config_hash.update_bytes(found);
                pair.config_hash.update_stat(scylla.path.stat_of(io, found));
            }

            continue;
        }

        if (languages.of_path(found) == null) continue;

        pair.list_hash.update_bytes(found);
        pair.files_hash.update_bytes(found);
        pair.files_hash.update_stat(scylla.path.stat_of(io, found));
    }
}

fn is_watch_config(name: []const u8) bool {
    assert(name.len <= std.math.maxInt(u32));

    for (watch_kept) |held| {
        if (std.mem.eql(u8, name, held)) return true;
    }

    return false;
}

test "watch screen clear requires both a human format and a stdout tty" {
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{ .iterate = false });
    defer temporary.cleanup();

    const regular = try temporary.dir.createFile(io, "out.txt", .{ .truncate = true });
    defer regular.close(io);

    const file_target: scylla.Terminal.Target = .{ .file = .{ .handle = regular, .io = io } };
    const memory_target: scylla.Terminal.Target = .memory;
    const stderr_target: scylla.Terminal.Target = .{ .stderr = io };
    const stdout_target: scylla.Terminal.Target = .{ .stdout = io };

    try std.testing.expect(!should_clear_screen(.full, &file_target));
    try std.testing.expect(!should_clear_screen(.full, &memory_target));
    try std.testing.expect(!should_clear_screen(.full, &stderr_target));
    try std.testing.expect(!should_clear_screen(.json, &stdout_target));
    try std.testing.expect(!should_clear_screen(.sarif, &stdout_target));

    const stdout_tty = try std.Io.File.stdout().isTty(io);

    try std.testing.expectEqual(stdout_tty, should_clear_screen(.full, &stdout_target));
    try std.testing.expectEqual(stdout_tty, should_clear_screen(.concise, &stdout_target));
}

const Contents = struct {
    config: u32,
    list: u32,
};

const Edited = struct {
    disk: *Contents,
    edits: *u32,
    loaded: *Contents,

    fn rescan(edited: *const Edited, reload_configs: bool) void {
        if (reload_configs) edited.loaded.config = edited.disk.config;

        edited.loaded.list = edited.disk.list;
        edited.disk.config += edited.edits.* & 1;
        edited.disk.list += edited.edits.* >> 1 & 1;
        edited.edits.* >>= 2;
    }

    fn snapshot(edited: *const Edited) Snapshot {
        var config: Hasher = .init();
        var list: Hasher = .init();

        config.update_bytes(std.mem.asBytes(&edited.disk.config));
        list.update_bytes(std.mem.asBytes(&edited.disk.list));

        return .{
            .files = .{ .high = 0, .low = 0 },
            .scope = .{ .config = config.final(), .list = list.final() },
        };
    }
};

test "an edit that lands during a reload is loaded or still counts as new" {
    var noticed_count: u32 = 0;

    for (0..128) |script| {
        const reload_configs = script >> 6 == 1;
        var edits: u32 = @intCast(script & 63);
        var disk: Contents = .{ .config = 1, .list = 1 };
        var loaded: Contents = .{ .config = if (reload_configs) 0 else 1, .list = 0 };
        const edited: Edited = .{ .disk = &disk, .edits = &edits, .loaded = &loaded };
        const known = edited.snapshot().scope;
        const previous = settled(Edited, &edited, &known, .{ .reload_configs = reload_configs });
        const current = edited.snapshot().scope;

        if (previous.scope.eql(&current)) {
            try std.testing.expectEqual(disk, loaded);
        } else {
            noticed_count += 1;
        }
    }

    try std.testing.expectEqual(2 * 3 * 3 * 4, noticed_count);
}
