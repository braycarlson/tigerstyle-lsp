const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const python_text = @import("python_text.zig");
const scan = scylla.scan;
const Imports = @import("../linter.zig").Imports;
const LogicalLine = python_text.LogicalLine;
const PyLexer = python_text.PyLexer;
const PyLines = python_text.PyLines;
const PyToken = python_text.PyToken;

pub const Query = struct {
    path: []const u8,
    roots: []const []const u8,
};

const Module = struct {
    name: []const u8,
    package: []const u8,
};

const directory_entries_max: u32 = 4_096;
const extension = ".py";
const module_files_max: u32 = 256;
const path_bytes_max: u32 = 1_024;
const walk_max: u32 = 16;

pub fn is_imported(imports: *Imports, query: *const Query) bool {
    assert(query.path.len > 0);
    assert(query.roots.len > 0);

    const base = scylla.path.file_name(query.path);
    if (!std.mem.endsWith(u8, base, extension)) return false;

    var directory = scylla.path.directory_of(query.path);

    const module: Module = .{
        .name = base[0 .. base.len - extension.len],
        .package = scylla.path.file_name(directory),
    };

    if (module.name.len == 0) return false;

    var is_last = false;

    for (0..walk_max) |_| {
        if (directory.len == 0) return false;
        if (directory_imports(imports, directory, &module)) return true;
        if (is_last) return false;

        is_last = scan.word_listed(query.roots, scylla.path.file_name(directory));

        const parent = scylla.path.directory_of(directory);
        if (parent.len == directory.len) return false;

        directory = parent;
    }

    return false;
}

fn directory_imports(imports: *Imports, directory: []const u8, module: *const Module) bool {
    assert(directory.len > 0);
    assert(module.name.len > 0);

    var handle = imports.directory_open(directory) orelse return false;
    defer handle.close(imports.io);

    if (module_files_count(imports, handle) > module_files_max) return false;

    var iterator = handle.iterate();

    for (0..directory_entries_max) |_| {
        const entry = imports.entry_next(&iterator) orelse return false;
        if (!std.mem.endsWith(u8, entry.name, extension)) continue;
        if (is_module_file(&.{ .file_name = entry.name, .module_name = module.name })) continue;

        const source = source_read(imports, &.{
            .directory = directory,
            .name = entry.name,
        }) orelse continue;

        if (source_imports(source, module)) return true;
    }

    return false;
}

fn module_files_count(imports: *const Imports, handle: std.Io.Dir) u32 {
    assert(module_files_max < directory_entries_max);

    var count: u32 = 0;
    var iterator = handle.iterate();

    for (0..directory_entries_max) |_| {
        const entry = imports.entry_next(&iterator) orelse return count;
        if (std.mem.endsWith(u8, entry.name, extension)) count += 1;
    }

    return directory_entries_max;
}

fn is_module_file(options: *const struct { file_name: []const u8, module_name: []const u8 }) bool {
    assert(std.mem.endsWith(u8, options.file_name, extension));
    assert(options.module_name.len > 0);

    return std.mem.eql(
        u8,
        options.file_name[0 .. options.file_name.len - extension.len],
        options.module_name,
    );
}

fn source_read(
    imports: *Imports,
    options: *const struct { directory: []const u8, name: []const u8 },
) ?[]const u8 {
    assert(options.directory.len > 0);
    assert(options.name.len > 0);

    var path: [path_bytes_max]u8 = undefined;

    const length = scylla.path.join(&path, &.{
        .base = options.directory,
        .relative = options.name,
    }) catch |err| switch (err) {
        error.Overflow => return null,
    };

    imports.parsed.clear();
    imports.source_length = 0;

    return std.Io.Dir.cwd().readFile(
        imports.io,
        path[0..length],
        imports.source,
    ) catch |err| switch (scylla.path.system_error_of(err)) {
        error.AccessDenied,
        error.FileNotFound,
        error.IsDirectory,
        error.NameTooLong,
        error.NotDirectory,
        error.PathNotFound,
        error.PermissionDenied,
        error.SymlinkLoop,
        error.Unexpected,
        => null,
    };
}

fn source_imports(source: []const u8, module: *const Module) bool {
    assert(source.len <= std.math.maxInt(u32));
    assert(module.name.len > 0);

    if (scan.find(&.{ .haystack = source, .needle = module.name }) == null) return false;

    var lines: PyLines = .init(source);

    for (0..source.len + 1) |_| {
        const line = lines.next() orelse return false;
        if (line_imports(source, line, module)) return true;
    }

    return false;
}

fn line_imports(source: []const u8, line: LogicalLine, module: *const Module) bool {
    assert(line.end <= source.len);
    assert(module.name.len > 0);

    var lexer: PyLexer = .init(source, .{ .end = line.end, .start = line.start });
    const first = lexer.next();

    if (first.is_word(&.{ .source = source, .word = "import" })) {
        return list_names(&lexer, &.{ .name = module.name, .source = source });
    }

    if (!first.is_word(&.{ .source = source, .word = "from" })) return false;

    var package: []const u8 = "";
    var is_relative = false;

    for (0..line.end - line.start) |_| {
        const token = lexer.next();
        if (token.kind == .eof) return false;
        if (token.is_word(&.{ .source = source, .word = "import" })) break;

        if (token.kind == .identifier) {
            package = token.text(source);
        } else if (package.len == 0) {
            is_relative = true;
        } else {}
    } else return false;

    if (std.mem.eql(u8, package, module.name)) return true;

    const holds_module = if (package.len == 0)
        is_relative
    else
        std.mem.eql(u8, package, module.package);

    if (!holds_module) return false;
    return list_names(&lexer, &.{ .name = module.name, .source = source });
}

fn list_names(
    lexer: *PyLexer,
    options: *const struct { name: []const u8, source: []const u8 },
) bool {
    assert(lexer.end <= options.source.len);
    assert(options.name.len > 0);

    var last: ?PyToken = null;
    var is_renamed = false;

    for (0..lexer.end - lexer.offset + 1) |_| {
        const token = lexer.next();

        switch (token.kind) {
            .comma, .eof, .paren_close, .semicolon => {
                if (last) |held| {
                    if (held.is_word(&.{ .source = options.source, .word = options.name })) {
                        return true;
                    }
                }

                if (token.kind == .eof) return false;

                last = null;
                is_renamed = false;
            },
            .identifier => {
                if (token.is_word(&.{ .source = options.source, .word = "as" })) is_renamed = true;
                if (!is_renamed) last = token;
            },
            else => {},
        }
    }

    return false;
}

test "an import statement names a module in each of its forms" {
    const module: Module = .{ .name = "factories", .package = "tests" };

    for ([_][]const u8{
        "import factories\n",
        "import os, factories as made\n",
        "import tests.factories\n",
        "from factories import make_order\n",
        "from .factories import make_order\n",
        "from tests.factories import make_order\n",
        "from . import factories\n",
        "from tests import (\n    conftest,\n    factories as made,\n)\n",
        "def work():\n    from factories import make_order\n",
    }) |source| {
        try std.testing.expect(source_imports(source, &module));
    }

    for ([_][]const u8{
        "factories = 1\n",
        "import factories_old\n",
        "import os as factories\n",
        "from shop import factories\n",
        "from shop import work as factories\n",
        "text = \"import factories\"\n",
        "# import factories\n",
        "\"\"\"\nimport factories\n\"\"\"\n",
    }) |source| {
        try std.testing.expect(!source_imports(source, &module));
    }
}
