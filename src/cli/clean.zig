const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const cache = @import("cache.zig");
const catalog = @import("../rules.zig").catalog;
const cli = @import("../config.zig").options;
const log = scylla.log;
const Buffer = scylla.Buffer;
const Configuration = @import("../config.zig").Configuration;
const Environment = std.process.Environ.Map;
const Limits = @import("../limits.zig");
const Options = cli.Options;
const Resolver = scylla.config.Resolver;
const Span = scylla.Span;

directories: Buffer,
io: std.Io,
removed: u32,
roots: scylla.ArrayType(Span),

const Clean = @This();
pub const Error = std.mem.Allocator.Error || Configuration.LoadError;
const entry_count_max: u32 = 1 << 16;
const record_name = "clean.bin";
const record_temporary = record_name ++ ".tmp";
const report_bytes_max: u32 = 64;
const report_format = "removed {d} cache directories\n";
const tag_bytes_max: u32 = 512;
const tag_creator = "created by " ++ cache.creator ++ ".";
const tag_name = "CACHEDIR.TAG";
const version_name = "1";

comptime {
    assert(report_bytes_max >= report_format.len + std.fmt.count("{d}", .{std.math.maxInt(u32)}));
}

pub fn init(
    clean: *Clean,
    gpa: std.mem.Allocator,
    io: std.Io,
    options: *const Options,
    limits: *const Limits,
    environment: *const Environment,
) Error!void {
    assert(options.mode == .clean);
    assert(limits.path_bytes_max <= scylla.limits.path_bytes_max);

    clean.io = io;
    clean.removed = 0;
    clean.directories = try .init(gpa, limits.workspace_bytes_max);
    clean.roots = try .init(gpa, limits.glob_count_max);

    const registry = try catalog.registry_initialize(gpa);
    var configuration: Configuration = try .init(gpa, &limits.configuration());
    const named = options.isolated or options.config != null;

    if (named) try configuration.load(io, &registry, options);

    if (options.paths.empty()) {
        if (!named) try configuration.load_discovered(io, &registry, ".", .directory);

        clean.caches_record(&configuration, options, limits, environment, "");
    }

    for (options.paths.const_slice()) |path| {
        const is_directory = scylla.path.is_directory(io, path);
        const origin: Resolver.Origin = if (is_directory) .directory else .file;
        const fallback_base = if (is_directory) path else scylla.path.directory_of(path);

        if (!named) try configuration.load_discovered(io, &registry, path, origin);

        clean.caches_record(&configuration, options, limits, environment, fallback_base);
    }

    assert(clean.roots.count() <= clean.roots.capacity());
}

fn caches_record(
    clean: *Clean,
    configuration: *const Configuration,
    options: *const Options,
    limits: *const Limits,
    environment: *const Environment,
    fallback_base: []const u8,
) void {
    assert(limits.path_bytes_max <= scylla.limits.path_bytes_max);
    assert(fallback_base.len <= std.math.maxInt(u32));

    const written: cache.DirectoryOptions = .{
        .cache_directory_flag = options.cache_directory,
        .config_cache_directory = configuration.draft.cache_directory_path(),
        .config_root = configuration.root(),
        .environment = environment,
    };

    const beside_the_path: cache.DirectoryOptions = .{
        .cache_directory_flag = options.cache_directory,
        .config_cache_directory = null,
        .config_root = "",
        .environment = environment,
        .fallback_base = fallback_base,
    };

    for ([_]*const cache.DirectoryOptions{ &written, &beside_the_path }) |choice| {
        var buffer: [scylla.limits.path_bytes_max]u8 = undefined;

        const directory = cache.resolve_directory(
            buffer[0..limits.path_bytes_max],
            choice,
        ) orelse continue;

        clean.root_record(directory, limits);
    }
}

pub fn run(clean: *Clean) u8 {
    assert(clean.removed == 0);

    for (clean.roots.const_slice()) |root| {
        if (clean.root_removed(root)) clean.removed += 1;
    }

    assert(clean.removed <= clean.roots.count());

    var buffer: [report_bytes_max]u8 = undefined;
    const report = std.mem.print(&buffer, report_format, .{clean.removed}) catch unreachable;

    std.Io.File.stdout().writeStreamingAll(clean.io, report) catch return cli.exit_failure;

    return cli.exit_success;
}

fn root_record(clean: *Clean, directory: []const u8, limits: *const Limits) void {
    assert(directory.len > 0);
    if (directory.len > limits.path_bytes_max) return;
    if (scylla.path.stat_of(clean.io, directory) == null) return;
    if (clean.root_recorded(directory)) return;
    if (clean.roots.full()) return;

    const offset = clean.directories.count();

    clean.directories.push(directory) catch |err| switch (err) {
        error.Overflow => return,
    };

    clean.roots.push(.{ .offset = offset, .length = @intCast(directory.len) });

    assert(clean.directories.count() == offset + directory.len);
}

fn root_recorded(clean: *const Clean, candidate: []const u8) bool {
    assert(candidate.len > 0);
    assert(clean.roots.count() <= clean.roots.capacity());

    var candidate_buffer: [scylla.limits.path_bytes_max]u8 = undefined;

    const candidate_length = scylla.path.normalised_into(
        &candidate_buffer,
        candidate,
    ) catch |err| switch (err) {
        error.Overflow => return false,
    };

    const wanted = candidate_buffer[0..candidate_length];
    var held_buffer: [scylla.limits.path_bytes_max]u8 = undefined;

    for (clean.roots.const_slice()) |span| {
        const existing = span.text(clean.directories.const_slice());

        const existing_length = scylla.path.normalised_into(
            &held_buffer,
            existing,
        ) catch {
            if (std.mem.eql(u8, existing, candidate)) return true;

            continue;
        };

        if (std.mem.eql(u8, held_buffer[0..existing_length], wanted)) return true;
    }

    return false;
}

fn root_removed(clean: *Clean, root: Span) bool {
    assert(root.end() <= clean.directories.const_slice().len);

    const directory = root.text(clean.directories.const_slice());

    assert(directory.len > 0);

    const name = scylla.path.file_name(directory);

    if (std.mem.eql(u8, name, cache.directory_default)) {
        scylla.path.remove_tree(clean.io, directory) catch |err| {
            removal_failed(err, directory);

            return false;
        };

        return true;
    }

    return clean.files_removed(directory);
}

fn files_removed(clean: *Clean, directory: []const u8) bool {
    assert(directory.len > 0);
    assert(directory.len <= scylla.limits.path_bytes_max);

    var removed = false;
    var version_buffer: [scylla.limits.path_bytes_max]u8 = undefined;

    const version = path_joined(&version_buffer, &.{
        .base = directory,
        .relative = version_name,
    }) orelse return false;

    if (clean.records_removed(version)) removed = true;
    if (clean.tag_removed(directory)) removed = true;
    if (!removed) return false;

    clean.directory_removed(version);
    clean.directory_removed(directory);

    return true;
}

fn records_removed(clean: *Clean, version: []const u8) bool {
    assert(version.len > version_name.len);
    assert(version.len <= scylla.limits.path_bytes_max);

    var held = std.Io.Dir.cwd().openDir(clean.io, version, .{ .iterate = true }) catch |err| {
        reading_failed(scylla.path.system_error_of(err), version);

        return false;
    };

    defer held.close(clean.io);

    var entries = held.iterate();
    var removed = false;

    for (0..entry_count_max) |_| {
        const listed = entries.next(clean.io) catch |err| {
            reading_failed(scylla.path.system_error_of(err), version);

            break;
        };

        const entry = listed orelse break;
        if (!is_record_name(entry.name)) continue;

        var buffer: [scylla.limits.path_bytes_max]u8 = undefined;

        const path = path_joined(&buffer, &.{
            .base = version,
            .relative = entry.name,
        }) orelse continue;

        if (clean.file_removed(path)) removed = true;
    }

    return removed;
}

fn is_record_name(name: []const u8) bool {
    assert(record_name.len > 0);
    assert(name.len <= std.math.maxInt(u32));

    if (std.mem.eql(u8, name, record_name)) return true;
    if (!std.mem.startsWith(u8, name, record_temporary)) return false;

    const process = name[record_temporary.len..];
    if (process.len == 0) return false;

    for (process) |byte| {
        if (!std.ascii.isDigit(byte)) return false;
    }

    return true;
}

fn tag_removed(clean: *Clean, directory: []const u8) bool {
    assert(directory.len > 0);
    assert(tag_creator.len < tag_bytes_max);

    var buffer: [scylla.limits.path_bytes_max]u8 = undefined;

    const path = path_joined(&buffer, &.{
        .base = directory,
        .relative = tag_name,
    }) orelse return false;

    const file = scylla.path.open(clean.io, path) catch |err| {
        reading_failed(err, path);

        return false;
    };

    defer file.close(clean.io);

    var bytes: [tag_bytes_max]u8 = undefined;

    const length = file.readPositionalAll(clean.io, &bytes, 0) catch |err| {
        reading_failed(scylla.path.system_error_of(err), path);

        return false;
    };

    assert(length <= bytes.len);

    if (std.mem.find(u8, bytes[0..length], tag_creator) == null) return false;
    return clean.file_removed(path);
}

fn file_removed(clean: *Clean, path: []const u8) bool {
    assert(path.len > 0);
    assert(path.len <= scylla.limits.path_bytes_max);

    scylla.path.remove(clean.io, path) catch |err| {
        removal_failed(err, path);

        return false;
    };

    return true;
}

fn directory_removed(clean: *Clean, directory: []const u8) void {
    assert(directory.len > 0);
    assert(directory.len <= scylla.limits.path_bytes_max);

    const name = scylla.path.file_name(directory);
    if (name.len == 0) return;
    if (std.mem.eql(u8, name, ".")) return;
    if (std.mem.eql(u8, name, "..")) return;

    scylla.path.remove_directory(clean.io, directory) catch |err| switch (err) {
        error.Unexpected => {},
        else => |failure| removal_failed(failure, directory),
    };
}

fn path_joined(
    buffer: []u8,
    options: *const struct { base: []const u8, relative: []const u8 },
) ?[]const u8 {
    assert(options.base.len > 0);
    assert(buffer.len > 0);
    assert(options.relative.len > 0);

    const length = scylla.path.join(buffer, &.{
        .base = options.base,
        .relative = options.relative,
    }) catch |err| switch (err) {
        error.Overflow => return null,
    };

    return buffer[0..length];
}

fn reading_failed(err: scylla.path.SystemError, path: []const u8) void {
    assert(path.len > 0);
    assert(path.len <= scylla.limits.path_bytes_max);

    switch (err) {
        error.FileNotFound, error.NotDirectory, error.PathNotFound => return,
        else => {},
    }

    const shown = scylla.scan.utf8_or(&.{ .bytes = path, .fallback = "<path>" });
    const platform = scylla.path.platform_native;
    const reason = scylla.path.error_text(err, platform) orelse @errorName(err);

    log.line("error: cannot read {s}: {s}", .{ shown, reason });
}

fn removal_failed(err: scylla.path.SystemError, path: []const u8) void {
    assert(path.len > 0);
    assert(path.len <= scylla.limits.path_bytes_max);

    const shown = scylla.scan.utf8_or(&.{ .bytes = path, .fallback = "<path>" });
    const platform = scylla.path.platform_native;
    const reason = scylla.path.error_text(err, platform) orelse @errorName(err);

    log.line("error: cannot remove cache directory {s}: {s}", .{ shown, reason });
}
