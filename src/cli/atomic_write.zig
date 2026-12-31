const builtin = @import("builtin");
const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const Log = @import("log.zig");

pub const Error = error{
    AccessDenied,
    DiskQuota,
    FileBusy,
    FileNotFound,
    FileTooBig,
    InputOutput,
    IsDirectory,
    NameTooLong,
    NoSpaceLeft,
    NotDirectory,
    PathNotFound,
    PermissionDenied,
    ReadOnlyFileSystem,
    SymlinkLoop,
    Unexpected,
};

const Access = struct {
    owner: ?Owner,
    permissions: std.Io.File.Permissions,
    restored: bool,
    shared: bool,
};

const Owner = struct {
    group: u32,
    user: u32,
};

const owner_unchanged: u32 = std.math.maxInt(u32);
const stat_requires_read = builtin.target.os.tag == .windows;
const temporary_attempts_max: u32 = 16;
const temporary_path_bytes_max: u32 = scylla.limits.path_bytes_max + 64;

pub fn replace(
    io: std.Io,
    log: Log,
    options: *const struct { content: []const u8, target: []const u8 },
) Error!void {
    assert(options.target.len > 0);
    assert(options.content.len <= std.math.maxInt(u32));

    const held = scylla.path.path_of(options.target) orelse return error.NameTooLong;
    const cwd = std.Io.Dir.cwd();
    const access = try access_of(io, cwd, held);

    if (access.shared) {
        return write_in_place(io, log, cwd, &.{ .content = options.content, .target = held });
    }

    var resolved_buffer: [scylla.limits.path_bytes_max]u8 = undefined;

    const resolved = resolved_of(io, cwd, held, &resolved_buffer) orelse {
        return write_in_place(io, log, cwd, &.{ .content = options.content, .target = held });
    };

    rename_over(
        io,
        log,
        cwd,
        &.{ .content = options.content, .target = resolved },
        access,
    ) catch |err| {
        if (!is_directory_limited(err)) return err;

        return write_in_place(io, log, cwd, &.{ .content = options.content, .target = held });
    };
}

fn is_directory_limited(err: Error) bool {
    return switch (err) {
        error.AccessDenied,
        error.FileBusy,
        error.NameTooLong,
        error.PermissionDenied,
        error.ReadOnlyFileSystem,
        => true,
        error.DiskQuota,
        error.FileNotFound,
        error.FileTooBig,
        error.InputOutput,
        error.IsDirectory,
        error.NoSpaceLeft,
        error.NotDirectory,
        error.PathNotFound,
        error.SymlinkLoop,
        error.Unexpected,
        => false,
    };
}

fn resolved_of(
    io: std.Io,
    cwd: std.Io.Dir,
    target: []const u8,
    buffer: *[scylla.limits.path_bytes_max]u8,
) ?[]const u8 {
    assert(target.len > 0);
    assert(target.len <= buffer.len);

    const stat = cwd.statFile(io, target, .{ .follow_symlinks = false }) catch return target;

    if (stat.kind != .sym_link) return target;
    return scylla.path.real_path(io, target, buffer);
}

fn rename_over(
    io: std.Io,
    log: Log,
    cwd: std.Io.Dir,
    options: *const struct { content: []const u8, target: []const u8 },
    access: Access,
) Error!void {
    assert(options.target.len > 0);
    assert(options.content.len <= std.math.maxInt(u32));
    assert(!access.shared);

    var temporary_buffer: [temporary_path_bytes_max]u8 = undefined;
    var temporary_file: std.Io.File = undefined;

    const temporary_path = try temporary_create(
        io,
        cwd,
        options.target,
        access,
        &temporary_buffer,
        &temporary_file,
    );

    var committed = false;
    defer if (!committed) temporary_remove(io, log, cwd, temporary_path);

    try temporary_write_and_close(io, log, temporary_file, options.content, access);

    std.Io.Dir.rename(cwd, temporary_path, cwd, options.target, io) catch |err| {
        return error_of(err);
    };

    committed = true;

    assert(committed);
}

fn write_in_place(
    io: std.Io,
    log: Log,
    cwd: std.Io.Dir,
    options: *const struct { content: []const u8, target: []const u8 },
) Error!void {
    assert(options.target.len > 0);
    assert(options.content.len <= std.math.maxInt(u32));

    const file = cwd.createFile(io, options.target, .{
        .read = stat_requires_read,
        .truncate = false,
    }) catch |err| {
        return error_of(err);
    };

    defer file.close(io);

    const stat = file.stat(io) catch |err| return error_of(err);

    if (stat.kind != .file) {
        file.writeStreamingAll(io, options.content) catch |err| return error_of(err);

        return;
    }

    const kept: usize = @intCast(@min(stat.size, options.content.len));

    file.writePositionalAll(io, options.content[kept..], kept) catch |err| {
        file.setLength(io, stat.size) catch |restore_error| {
            log.line("error: the length of a file could not be restored: {t}", .{restore_error});
        };

        return error_of(err);
    };

    file.writePositionalAll(io, options.content[0..kept], 0) catch |err| return error_of(err);
    file.setLength(io, options.content.len) catch |err| return error_of(err);
}

fn temporary_remove(io: std.Io, log: Log, cwd: std.Io.Dir, temporary_path: []const u8) void {
    assert(temporary_path.len > 0);
    assert(temporary_path.len <= temporary_path_bytes_max);

    cwd.deleteFile(io, temporary_path) catch |err| {
        const shown = scylla.scan.utf8_or(&.{ .bytes = temporary_path, .fallback = "<path>" });

        log.line("error: cannot remove the temporary file {s}: {t}", .{ shown, err });
    };
}

pub fn error_reason(err: Error) []const u8 {
    const reason: []const u8 = switch (err) {
        error.AccessDenied => scylla.path.error_text(
            error.AccessDenied,
            scylla.path.platform_native,
        ) orelse "permission denied",
        error.DiskQuota => "disk quota exceeded",
        error.FileBusy => "text file busy",
        error.FileNotFound => scylla.path.error_text(
            error.FileNotFound,
            scylla.path.platform_native,
        ) orelse "no such file or directory",
        error.FileTooBig => "file too large",
        error.InputOutput => "input/output error",
        error.IsDirectory => scylla.path.error_text(
            error.IsDirectory,
            scylla.path.platform_native,
        ) orelse "is a directory",
        error.NameTooLong => scylla.path.error_text(
            error.NameTooLong,
            scylla.path.platform_native,
        ) orelse "file name too long",
        error.NoSpaceLeft => "no space left on device",
        error.NotDirectory => scylla.path.error_text(
            error.NotDirectory,
            scylla.path.platform_native,
        ) orelse "not a directory",
        error.PathNotFound => scylla.path.error_text(
            error.PathNotFound,
            scylla.path.platform_native,
        ) orelse "no such file or directory",
        error.PermissionDenied => scylla.path.error_text(
            error.PermissionDenied,
            scylla.path.platform_native,
        ) orelse "operation not permitted",
        error.ReadOnlyFileSystem => "read-only file system",
        error.SymlinkLoop => scylla.path.error_text(
            error.SymlinkLoop,
            scylla.path.platform_native,
        ) orelse "too many levels of symbolic links",
        error.Unexpected => "unexpected write error",
    };

    assert(reason.len > 0);

    return reason;
}

fn access_of(io: std.Io, cwd: std.Io.Dir, target: []const u8) Error!Access {
    assert(target.len > 0);
    assert(target.len <= scylla.limits.path_bytes_max);

    const created: Access = .{
        .owner = null,
        .permissions = .default_file,
        .restored = false,
        .shared = false,
    };

    const mode: std.Io.Dir.OpenFileOptions.Mode = if (stat_requires_read)
        .read_write
    else
        .write_only;

    const existing = cwd.openFile(io, target, .{ .mode = mode }) catch |err| switch (err) {
        error.FileNotFound => return created,
        else => return error_of(err),
    };

    defer existing.close(io);

    const stat = existing.stat(io) catch |err| return error_of(err);

    return .{
        .owner = owner_of(existing),
        .permissions = stat.permissions,
        .restored = true,
        .shared = stat.kind != .file or stat.nlink > 1,
    };
}

fn owner_of(file: std.Io.File) ?Owner {
    switch (builtin.target.os.tag) {
        .linux => {
            const linux = std.os.linux;
            var stat = std.mem.zeroes(linux.Statx);
            const flags = linux.AT.EMPTY_PATH;
            const wanted: linux.STATX = .{ .GID = true, .UID = true };
            const result = linux.statx(file.handle, "", flags, wanted, &stat);

            if (linux.errno(result) != .SUCCESS) return null;

            return .{ .group = stat.gid, .user = stat.uid };
        },
        .macos => {
            var stat = std.mem.zeroes(std.posix.Stat);
            const result = std.posix.system.fstat(file.handle, &stat);

            if (std.posix.errno(result) != .SUCCESS) return null;

            return .{ .group = stat.gid, .user = stat.uid };
        },
        else => return null,
    }
}

fn owner_keep(io: std.Io, file: std.Io.File, owner: Owner) Error!void {
    assert(owner.group != owner_unchanged);
    assert(owner.user != owner_unchanged);

    const held = owner_of(file) orelse return;

    if (std.meta.eql(held, owner)) return;

    file.setOwner(io, owner.user, owner.group) catch |err| return error_of(err);
}

fn temporary_create(
    io: std.Io,
    cwd: std.Io.Dir,
    target: []const u8,
    access: Access,
    buffer: *[temporary_path_bytes_max]u8,
    out_file: *std.Io.File,
) Error![]const u8 {
    assert(target.len > 0);
    assert(target.len <= scylla.limits.path_bytes_max);

    const pid = process_id();
    const directory = std.Io.Dir.path.dirname(target);

    for (0..temporary_attempts_max) |_| {
        var nonce_bytes: [@sizeOf(u32)]u8 = undefined;

        io.random(&nonce_bytes);

        const nonce = std.mem.readInt(u32, &nonce_bytes, .little);

        const temporary_path = temporary_path_format(buffer, directory, .{
            .nonce = nonce,
            .pid = pid,
        }) orelse {
            return error.NameTooLong;
        };

        const file = cwd.createFile(io, temporary_path, .{
            .exclusive = true,
            .permissions = access.permissions,
            .truncate = true,
        }) catch |err| switch (err) {
            error.PathAlreadyExists => continue,
            else => return error_of(err),
        };

        out_file.* = file;

        return temporary_path;
    }

    return error.Unexpected;
}

fn temporary_write_and_close(
    io: std.Io,
    log: Log,
    file: std.Io.File,
    content: []const u8,
    access: Access,
) Error!void {
    assert(content.len <= std.math.maxInt(u32));
    if (!access.restored) assert(access.permissions == .default_file);

    defer file.close(io);

    if (access.owner) |owner| try owner_keep(io, file, owner);

    file.writeStreamingAll(io, content) catch |err| return error_of(err);

    if (!access.restored) return;

    file.setPermissions(io, access.permissions) catch |err| {
        log.line("the permissions of a rewritten file could not be restored: {t}", .{err});
    };
}

fn temporary_path_format(
    buffer: *[temporary_path_bytes_max]u8,
    directory: ?[]const u8,
    options: struct { nonce: u32, pid: u32 },
) ?[]const u8 {
    assert(buffer.len == temporary_path_bytes_max);

    if (directory) |parent| {
        assert(parent.len > 0);

        const separated = parent[parent.len - 1] == '/' or parent[parent.len - 1] == '\\';
        const separator: []const u8 = if (separated)
            ""
        else
            "/";

        return std.mem.print(buffer, "{s}{s}.tigerstyle-{d}-{d}.tmp", .{
            parent,
            separator,
            options.pid,
            options.nonce,
        }) catch |err| switch (err) {
            error.NoSpaceLeft => null,
        };
    }

    return std.mem.print(buffer, ".tigerstyle-{d}-{d}.tmp", .{
        options.pid,
        options.nonce,
    }) catch |err| {
        return switch (err) {
            error.NoSpaceLeft => null,
        };
    };
}

fn process_id() u32 {
    const id: u32 = switch (builtin.target.os.tag) {
        .linux => @intCast(std.os.linux.getpid()),
        .windows => std.os.windows.GetCurrentProcessId(),
        else => 0,
    };

    if (builtin.target.os.tag == .linux) assert(id > 0);

    return id;
}

fn error_of(err: anyerror) Error {
    return switch (err) {
        error.AccessDenied => error.AccessDenied,
        error.DiskQuota => error.DiskQuota,
        error.FileBusy => error.FileBusy,
        error.FileNotFound => error.FileNotFound,
        error.FileTooBig => error.FileTooBig,
        error.InputOutput => error.InputOutput,
        error.IsDir, error.IsDirectory => error.IsDirectory,
        error.NameTooLong => error.NameTooLong,
        error.NoSpaceLeft => error.NoSpaceLeft,
        error.NotDir, error.NotDirectory => error.NotDirectory,
        error.PathNotFound => error.PathNotFound,
        error.PermissionDenied => error.PermissionDenied,
        error.ReadOnlyFileSystem => error.ReadOnlyFileSystem,
        error.SymLinkLoop, error.SymlinkLoop => error.SymlinkLoop,
        else => error.Unexpected,
    };
}
