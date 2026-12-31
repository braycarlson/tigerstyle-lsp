const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const Imports = @import("../linter.zig").Imports;

pub const Query = struct {
    from_file: []const u8,
    level: u32,
    module: []const u8,
};

pub const path_bytes_max: u32 = 1_024;
const ancestor_depth_max: u32 = 16;
const package_file = "__init__.py";
const source_directory = "src";
const source_extension = ".py";

pub fn path_absolute(io: std.Io, path: []const u8, out: []u8) ?[]const u8 {
    assert(path.len > 0);
    assert(out.len > 0);

    if (scylla.path.is_absolute(path)) {
        if (path[0] != '/') return joined(out, .{ .base = path, .relative = "." });
        return joined(out, .{ .base = "/", .relative = path[1..] });
    }

    var working_buffer: [scylla.path.platform.path_bytes_max]u8 = undefined;
    const working = scylla.path.working_directory(io, &working_buffer) orelse return null;

    return joined(out, .{ .base = working, .relative = path });
}

pub fn file_consulted(imports: *Imports, query: *const Query, out: []u8) ?[]const u8 {
    assert(query.from_file.len > 0);
    assert(out.len > 0);

    imports.consulted = true;

    const found = file_of(imports.io, query, out) orelse return null;

    imports.path_note(found);

    return found;
}

fn file_of(io: std.Io, query: *const Query, out: []u8) ?[]const u8 {
    assert(query.from_file.len > 0);
    assert(out.len > 0);

    var file_buffer: [path_bytes_max]u8 = undefined;
    const file = path_absolute(io, query.from_file, &file_buffer) orelse return null;
    const directory = scylla.path.directory_of(file);

    assert(directory.len > 0);

    if (query.level > 0) return relative_file_of(io, query, directory, out);
    if (query.module.len == 0) return null;
    return absolute_file_of(io, &.{ .module = query.module, .start = directory }, out);
}

fn relative_file_of(
    io: std.Io,
    query: *const Query,
    start: []const u8,
    out: []u8,
) ?[]const u8 {
    assert(query.level > 0);
    assert(start.len > 0);
    assert(out.len > 0);

    var directory = start;

    for (0..path_bytes_max) |step| {
        if (step + 1 == query.level) break;

        const parent = scylla.path.directory_of(directory);
        if (parent.len == directory.len) return null;

        directory = parent;
    } else return null;

    return module_file_at(io, &.{ .directory = directory, .module = query.module }, out);
}

fn absolute_file_of(
    io: std.Io,
    options: *const struct { module: []const u8, start: []const u8 },
    out: []u8,
) ?[]const u8 {
    assert(options.module.len > 0);
    assert(options.start.len > 0);
    assert(out.len > 0);

    var directory = options.start;

    for (0..ancestor_depth_max) |_| {
        var source_buffer: [path_bytes_max]u8 = undefined;

        if (module_file_at(
            io,
            &.{ .directory = directory, .module = options.module },
            out,
        )) |found| return found;

        if (joined(&source_buffer, .{ .base = directory, .relative = source_directory })) |root| {
            if (module_file_at(
                io,
                &.{ .directory = root, .module = options.module },
                out,
            )) |found| return found;
        }

        const parent = scylla.path.directory_of(directory);
        if (parent.len == directory.len) return null;

        directory = parent;
    }

    return null;
}

fn module_file_at(
    io: std.Io,
    options: *const struct { directory: []const u8, module: []const u8 },
    out: []u8,
) ?[]const u8 {
    assert(options.directory.len > 0);
    assert(options.module.len <= std.math.maxInt(u32));
    assert(out.len > 0);

    var name_buffer: [path_bytes_max]u8 = undefined;
    if (options.module.len + 1 + package_file.len > name_buffer.len) return null;

    @memcpy(name_buffer[0..options.module.len], options.module);
    std.mem.replaceScalar(u8, name_buffer[0..options.module.len], '.', '/');

    var length = options.module.len;

    if (length > 0) {
        @memcpy(name_buffer[length..][0..source_extension.len], source_extension);

        const name = name_buffer[0 .. length + source_extension.len];

        if (joined(out, .{ .base = options.directory, .relative = name })) |path| {
            if (scylla.path.is_file(io, path)) return path;
        }

        name_buffer[length] = '/';
        length += 1;
    }

    @memcpy(name_buffer[length..][0..package_file.len], package_file);

    const name = name_buffer[0 .. length + package_file.len];
    const path = joined(out, .{ .base = options.directory, .relative = name }) orelse return null;

    return if (scylla.path.is_file(io, path)) path else null;
}

fn joined(out: []u8, parts: scylla.path.Join) ?[]const u8 {
    assert(out.len > 0);
    assert(parts.base.len > 0);

    const length = scylla.path.join(out, &parts) catch |err| switch (err) {
        error.Overflow => return null,
    };

    assert(length <= out.len);

    return out[0..length];
}

fn expect_module(
    level: u32,
    options: *const struct { from_file: []const u8, module: []const u8 },
    expected: ?[]const u8,
) !void {
    assert(options.from_file.len > 0);
    assert(level <= path_bytes_max);
    if (expected) |suffix| assert(suffix.len > 0);

    var buffer: [path_bytes_max]u8 = undefined;

    const query: Query = .{
        .from_file = options.from_file,
        .level = level,
        .module = options.module,
    };

    const found = file_of(std.testing.io, &query, &buffer);

    if (expected) |suffix| {
        try std.testing.expect(scylla.path.is_absolute(found.?));
        try std.testing.expect(std.mem.endsWith(u8, found.?, suffix));
    } else {
        try std.testing.expectEqual(@as(?[]const u8, null), found);
    }
}

test "a module resolves the same however its importer is spelled" {
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{ .iterate = false });
    defer temporary.cleanup();

    try temporary.dir.createDirPath(io, "shop/deep");
    try temporary.dir.createDirPath(io, "src/billing");
    try temporary.dir.writeFile(io, .{ .sub_path = "shop/models.py", .data = "" });
    try temporary.dir.writeFile(io, .{ .sub_path = "shop/__init__.py", .data = "" });
    try temporary.dir.writeFile(io, .{ .sub_path = "src/billing/__init__.py", .data = "" });

    var working_buffer: [scylla.path.platform.path_bytes_max]u8 = undefined;
    const working = scylla.path.working_directory(io, &working_buffer).?;
    const gpa = std.testing.allocator;

    const relative = try std.Io.Dir.path.join(gpa, &.{
        std.testing.TmpDir.parent_dir_path,
        &temporary.sub_path,
        "shop/deep/views.py",
    });

    defer gpa.free(relative);

    const absolute = try std.Io.Dir.path.join(gpa, &.{ working, relative });
    defer gpa.free(absolute);

    const dotted = try std.Io.Dir.path.join(gpa, &.{ ".", "src", "..", relative });
    defer gpa.free(dotted);

    for ([_][]const u8{ absolute, dotted, relative }) |from_file| {
        try expect_module(
            0,
            &.{ .from_file = from_file, .module = "shop.models" },
            "shop/models.py",
        );

        try expect_module(0, &.{ .from_file = from_file, .module = "shop" }, "shop/__init__.py");

        try expect_module(
            0,
            &.{ .from_file = from_file, .module = "billing" },
            "src/billing/__init__.py",
        );

        try expect_module(2, &.{ .from_file = from_file, .module = "models" }, "shop/models.py");
        try expect_module(2, &.{ .from_file = from_file, .module = "" }, "shop/__init__.py");

        try expect_module(
            3,
            &.{ .from_file = from_file, .module = "shop.models" },
            "shop/models.py",
        );

        try expect_module(1, &.{ .from_file = from_file, .module = "models" }, null);
        try expect_module(0, &.{ .from_file = from_file, .module = "shop.missing" }, null);
    }
}

test "a consulted module is recorded among the opened files" {
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{ .iterate = false });
    defer temporary.cleanup();

    try temporary.dir.createDirPath(io, "shop");
    try temporary.dir.writeFile(io, .{ .sub_path = "shop/scopes.py", .data = "" });

    const gpa = std.testing.allocator;
    const root = try temporary.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    const from_file = try std.Io.Dir.path.join(gpa, &.{ root, "shop/views.py" });
    defer gpa.free(from_file);

    var imports: Imports = undefined;

    try Imports.init(&imports, gpa, io, &Imports.test_capacity);
    defer imports.deinit(gpa);

    var buffer: [path_bytes_max]u8 = undefined;
    const missing = file_consulted(
        &imports,
        &.{ .from_file = from_file, .level = 1, .module = "absent" },
        &buffer,
    );

    try std.testing.expectEqual(null, missing);
    try std.testing.expectEqualStrings("", imports.opened.paths());

    const found = file_consulted(
        &imports,
        &.{ .from_file = from_file, .level = 1, .module = "scopes" },
        &buffer,
    ).?;

    try std.testing.expect(std.mem.endsWith(u8, found, "shop/scopes.py"));
    try std.testing.expect(std.mem.startsWith(u8, imports.opened.paths(), found));
}

test "a relative import that climbs past the root resolves to nothing" {
    try expect_module(40, &.{ .from_file = "sub/valid.py", .module = "models" }, null);
    try expect_module(path_bytes_max, &.{ .from_file = "valid.py", .module = "" }, null);
    try expect_module(2, &.{ .from_file = "/valid.py", .module = "models" }, null);
    try expect_module(4, &.{ .from_file = "/a/b/valid.py", .module = "models" }, null);
}
