const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const Document = @import("../linter.zig").Document;
const Imports = @import("../linter.zig").Imports;
const Stat = scylla.path.Stat;
const StaticAllocator = scylla.StaticAllocator;
const View = Document.View;

entries: []Entry,
paths: []u8,
slots: []Slot,

const Dependencies = @This();

const Entry = struct {
    path_length: u16,
    path_offset: u32,
    stat: ?Stat,
};

const Search = struct {
    directory: []const u8,
    roots: [root_count_max]Root,
    root_count: u32,

    const Root = struct {
        length: u32,
        source: bool,
    };

    fn init(
        io: std.Io,
        options: *const struct { directory: []const u8, project_root: []const u8 },
    ) Search {
        assert(options.directory.len > 0);
        assert(options.directory.len <= path_buffer_bytes);

        var search: Search = .{
            .directory = options.directory,
            .roots = undefined,
            .root_count = 0,
        };

        var current = options.directory;

        for (0..@divExact(root_count_max, 2)) |_| {
            search.root_push(io, current);

            if (std.mem.eql(u8, current, options.project_root)) break;

            const parent = scylla.path.directory_of(current);
            if (parent.len == 0) break;
            if (parent.len == current.len) break;
            if (!std.mem.startsWith(u8, options.directory, parent)) break;

            current = parent;
        }

        assert(search.root_count > 0);

        return search;
    }

    fn root_push(search: *Search, io: std.Io, root: []const u8) void {
        assert(root.len > 0);
        assert(search.root_count + 2 <= search.roots.len);

        search.roots[search.root_count] = .{ .length = @intCast(root.len), .source = false };
        search.root_count += 1;

        var joined: [path_buffer_bytes]u8 = undefined;

        const source = path_joined(&joined, &.{
            .base = root,
            .relative = source_directory,
        }) orelse return;

        if (!scylla.path.is_directory(io, source)) return;

        search.roots[search.root_count] = .{ .length = @intCast(root.len), .source = true };
        search.root_count += 1;
    }

    fn root_of(search: *const Search, position: u32, out: *[path_buffer_bytes]u8) ?[]const u8 {
        assert(position < search.root_count);

        const root = search.roots[position];
        const base = search.directory[0..root.length];

        return if (root.source)
            path_joined(out, &.{ .base = base, .relative = source_directory })
        else
            base;
    }
};

const PythonStatement = struct {
    bytes: [python_statement_bytes_max]u8,
    is_open: bool,
    length: u32,

    const empty: PythonStatement = .{ .bytes = undefined, .is_open = false, .length = 0 };

    fn append(statement: *PythonStatement, line: []const u8) error{Overflow}!void {
        assert(statement.length <= statement.bytes.len);
        assert(line.len <= std.math.maxInt(u32));

        const kept = std.mem.trimEnd(u8, std.mem.cutSuffix(u8, line, "\\") orelse line, " \t");
        if (kept.len + 1 > statement.bytes.len - statement.length) return error.Overflow;

        @memcpy(statement.bytes[statement.length..][0..kept.len], kept);
        statement.bytes[statement.length + kept.len] = ' ';
        statement.length += @intCast(kept.len + 1);
        statement.is_open = std.mem.endsWith(u8, line, "\\") or statement.has_open_names();
    }

    fn has_open_names(statement: *const PythonStatement) bool {
        assert(statement.length <= statement.bytes.len);

        const clause = python_clause_of(statement.text()) orelse return false;
        const names = std.mem.trimStart(u8, clause.names, " \t");
        if (!std.mem.startsWith(u8, names, "(")) return false;
        return std.mem.findScalar(u8, names, ')') == null;
    }

    fn text(statement: *const PythonStatement) []const u8 {
        assert(statement.length <= statement.bytes.len);

        return statement.bytes[0..statement.length];
    }
};

const PythonClause = struct {
    module: []const u8,
    names: []const u8,
};

const Slot = struct {
    consulted_imports: bool,
    entry_count: u32,
    overflowed: bool,
    paths_used: u32,
    stale: bool,
};

const root_count_max: u32 = 32;
const entries_per_document_max: u32 = 256;
const path_buffer_bytes: u32 = scylla.limits.path_bytes_max;
const paths_bytes_per_document: u32 = 32_768;
const python_import_lines_max: u32 = 1 << 16;
const python_statement_bytes_max: u32 = 1 << 14;
const source_directory = "src";
const zig_import_marker = "@import(\"";

comptime {
    assert(entries_per_document_max > 0);
    assert(paths_bytes_per_document >= path_buffer_bytes);
}

pub fn init(
    gpa: std.mem.Allocator,
    document_count_max: u32,
) std.mem.Allocator.Error!Dependencies {
    assert(document_count_max > 0);

    const slots = try gpa.alloc(Slot, document_count_max);
    errdefer gpa.free(slots);

    const entries = try gpa.alloc(Entry, @as(usize, document_count_max) * entries_per_document_max);
    errdefer gpa.free(entries);

    const paths = try gpa.alloc(u8, @as(usize, document_count_max) * paths_bytes_per_document);

    for (slots) |*slot| {
        slot.* = .{
            .consulted_imports = false,
            .entry_count = 0,
            .overflowed = false,
            .paths_used = 0,
            .stale = false,
        };
    }

    assert(slots.len == document_count_max);

    return .{ .entries = entries, .paths = paths, .slots = slots };
}

pub fn deinit(dependencies: *Dependencies, gpa: std.mem.Allocator) void {
    assert(dependencies.slots.len > 0);
    assert(dependencies.entries.len == dependencies.slots.len * entries_per_document_max);

    gpa.free(dependencies.paths);
    gpa.free(dependencies.entries);
    gpa.free(dependencies.slots);
    dependencies.* = undefined;
}

pub fn clear(dependencies: *Dependencies, slot_index: u32) void {
    assert(slot_index < dependencies.slots.len);

    dependencies.slots[slot_index] = .{
        .consulted_imports = false,
        .entry_count = 0,
        .overflowed = false,
        .paths_used = 0,
        .stale = false,
    };

    assert(!dependencies.slots[slot_index].stale);
}

pub fn invalidate_importers(dependencies: *Dependencies, except_slot: u32) void {
    assert(except_slot < dependencies.slots.len);

    for (dependencies.slots, 0..) |*slot, index| {
        if (index == except_slot) continue;
        if (!slot.consulted_imports) continue;

        slot.stale = true;
    }

    assert(!dependencies.slots[except_slot].stale);
}

pub fn is_stale(dependencies: *const Dependencies, slot_index: u32, io: std.Io) bool {
    assert(slot_index < dependencies.slots.len);

    const slot = &dependencies.slots[slot_index];

    assert(slot.entry_count <= entries_per_document_max);

    if (slot.stale) return true;
    if (!slot.consulted_imports) return false;
    if (slot.overflowed) return true;

    const entries = dependencies.slot_entries(slot_index)[0..slot.entry_count];
    const paths = dependencies.slot_paths(slot_index);

    for (entries) |entry| {
        const path = paths[entry.path_offset..][0..entry.path_length];
        const current = scylla.path.stat_of(io, path);

        if (!std.meta.eql(current, entry.stat)) return true;
    }

    return false;
}

pub fn record(
    dependencies: *Dependencies,
    slot_index: u32,
    io: std.Io,
    document: View,
    imports: *const Imports,
    project_root: []const u8,
) void {
    assert(project_root.len <= std.math.maxInt(u32));
    assert(slot_index < dependencies.slots.len);
    assert(document.file.uri().len > 0);

    dependencies.clear(slot_index);

    dependencies.opened_add(slot_index, io, &imports.opened);
    dependencies.hops_add(slot_index, io, imports);
    dependencies.document_imports_add(slot_index, io, document, project_root);

    const slot = &dependencies.slots[slot_index];

    slot.consulted_imports = imports.consulted or slot.entry_count > 0 or slot.overflowed;

    if (slot.entry_count > 0) assert(slot.consulted_imports);
}

fn document_imports_add(
    dependencies: *Dependencies,
    slot_index: u32,
    io: std.Io,
    document: View,
    project_root: []const u8,
) void {
    assert(project_root.len <= std.math.maxInt(u32));
    assert(slot_index < dependencies.slots.len);
    assert(document.file.uri().len > 0);

    var path_storage: [path_buffer_bytes]u8 = undefined;
    const document_path = uri_path(document.file.uri(), &path_storage) orelse return;
    const language = document.state.language orelse return;

    switch (language) {
        .zig => dependencies.zig_imports_add(slot_index, io, &.{
            .document_path = document_path,
            .source = document.file.text_bytes(),
        }),
        .python => {
            const directory = scylla.path.directory_of(document_path);
            if (directory.len == 0) return;

            const search: Search = .init(io, &.{
                .directory = directory,
                .project_root = project_root,
            });

            dependencies.python_imports_add(slot_index, io, document.file.text_bytes(), &search);
        },
        else => {},
    }
}

fn opened_add(
    dependencies: *Dependencies,
    slot_index: u32,
    io: std.Io,
    opened: *const Imports.Opened,
) void {
    assert(slot_index < dependencies.slots.len);
    assert(!dependencies.slots[slot_index].overflowed);

    const held = opened.paths();
    var paths = std.mem.splitScalar(u8, held, 0);

    for (0..held.len + 1) |_| {
        const path = paths.next() orelse break;

        dependencies.path_add(slot_index, io, path);
    }

    if (opened.overflowed) dependencies.slots[slot_index].overflowed = true;
}

fn hops_add(
    dependencies: *Dependencies,
    slot_index: u32,
    io: std.Io,
    imports: *const Imports,
) void {
    assert(slot_index < dependencies.slots.len);

    const hops = &imports.hops;

    assert(hops.used <= hops.bytes.len);

    for (hops.slots) |hop| {
        if (!hop.occupied) continue;

        const file = hops.bytes[hop.file_offset..][0..hop.file_length];

        dependencies.path_add(slot_index, io, file);

        const specifier = hops.bytes[hop.specifier_offset..][0..hop.specifier_length];
        if (!std.mem.endsWith(u8, specifier, ".zig")) continue;

        var joined: [path_buffer_bytes]u8 = undefined;

        const length = scylla.path.join(&joined, &.{
            .base = scylla.path.directory_of(file),
            .relative = specifier,
        }) catch |err| switch (err) {
            error.Overflow => continue,
        };

        dependencies.path_add(slot_index, io, joined[0..length]);
    }
}

fn zig_imports_add(
    dependencies: *Dependencies,
    slot_index: u32,
    io: std.Io,
    options: *const struct { document_path: []const u8, source: []const u8 },
) void {
    assert(slot_index < dependencies.slots.len);
    assert(options.document_path.len > 0);
    assert(options.source.len <= std.math.maxInt(u32));

    const directory = scylla.path.directory_of(options.document_path);
    var offset: u32 = 0;

    for (0..options.source.len + 1) |_| {
        const found = std.mem.findPos(u8, options.source, offset, zig_import_marker) orelse break;
        const start = found + zig_import_marker.len;
        const end = std.mem.findScalarPos(u8, options.source, start, '"') orelse break;

        offset = @intCast(end + 1);

        const specifier = options.source[start..end];
        if (!std.mem.endsWith(u8, specifier, ".zig")) continue;

        var joined: [path_buffer_bytes]u8 = undefined;

        const length = scylla.path.join(&joined, &.{
            .base = directory,
            .relative = specifier,
        }) catch |err| switch (err) {
            error.Overflow => continue,
        };

        dependencies.path_add(slot_index, io, joined[0..length]);
    } else unreachable;
}

fn python_imports_add(
    dependencies: *Dependencies,
    slot_index: u32,
    io: std.Io,
    source: []const u8,
    search: *const Search,
) void {
    assert(slot_index < dependencies.slots.len);
    assert(search.directory.len > 0);

    var lines = std.mem.splitScalar(u8, source, '\n');
    var statement: PythonStatement = .empty;

    for (0..python_import_lines_max) |_| {
        const raw = lines.next() orelse break;
        const uncommented = if (std.mem.findScalar(u8, raw, '#')) |hash| raw[0..hash] else raw;
        const line = std.mem.trim(u8, uncommented, " \t\r");

        if (is_python_import(line)) {
            dependencies.python_statement_add(slot_index, io, search, &statement);
        } else {
            if (!statement.is_open) continue;
        }

        statement.append(line) catch |err| switch (err) {
            error.Overflow => {
                dependencies.slots[slot_index].overflowed = true;
                statement.is_open = false;
            },
        };
    }

    dependencies.python_statement_add(slot_index, io, search, &statement);

    if (dependencies.slots[slot_index].entry_count == 0) return;

    for (0..search.root_count) |position| {
        var storage: [path_buffer_bytes]u8 = undefined;
        const root = search.root_of(@intCast(position), &storage) orelse continue;

        dependencies.path_add(slot_index, io, root);
    }
}

fn python_statement_add(
    dependencies: *Dependencies,
    slot_index: u32,
    io: std.Io,
    search: *const Search,
    statement: *PythonStatement,
) void {
    assert(slot_index < dependencies.slots.len);
    assert(statement.length <= statement.bytes.len);

    const text = statement.text();

    if (std.mem.cutPrefix(u8, text, "import ")) |names| {
        dependencies.python_names_add(slot_index, io, search, names);
    } else if (python_clause_of(text)) |clause| {
        dependencies.python_from_add(slot_index, io, search, &clause);
    } else {
        assert(statement.length == 0 or std.mem.startsWith(u8, text, "from"));
    }

    statement.is_open = false;
    statement.length = 0;
}

fn is_python_import(line: []const u8) bool {
    assert(line.len <= std.math.maxInt(u32));

    if (std.mem.startsWith(u8, line, "import ")) return true;

    const rest = std.mem.cutPrefix(u8, line, "from") orelse return false;
    if (rest.len == 0) return false;
    return std.mem.findScalar(u8, " \t.\\", rest[0]) != null;
}

fn python_clause_of(text: []const u8) ?PythonClause {
    assert(text.len <= std.math.maxInt(u32));

    const rest = std.mem.cutPrefix(u8, text, "from") orelse return null;

    for ([_][]const u8{ " import ", " import(" }) |keyword| {
        const start = std.mem.find(u8, rest, keyword) orelse continue;

        return .{
            .module = std.mem.trim(u8, rest[0..start], " \t"),
            .names = rest[start + " import".len ..],
        };
    }

    return null;
}

fn python_from_add(
    dependencies: *Dependencies,
    slot_index: u32,
    io: std.Io,
    search: *const Search,
    clause: *const PythonClause,
) void {
    assert(slot_index < dependencies.slots.len);
    assert(clause.names.len <= python_statement_bytes_max);

    const module_specification = clause.module;
    if (module_specification.len == 0) return;

    var dots: u32 = 0;

    for (module_specification) |byte| {
        if (byte != '.') break;

        dots += 1;
    }

    const module_name = module_specification[dots..];
    if (dots == 0) return dependencies.python_names_add(slot_index, io, search, module_name);

    const base = parent_climb(search.directory, dots - 1) orelse return;

    dependencies.path_add(slot_index, io, base);

    if (module_name.len > 0) {
        _ = dependencies.python_candidate_add(slot_index, io, &.{
            .base = base,
            .module_name = module_name,
        });
    } else {
        const beside: Search = .{ .directory = base, .roots = undefined, .root_count = 0 };

        dependencies.python_names_add(slot_index, io, &beside, clause.names);
    }
}

fn python_names_add(
    dependencies: *Dependencies,
    slot_index: u32,
    io: std.Io,
    search: *const Search,
    rest: []const u8,
) void {
    assert(slot_index < dependencies.slots.len);
    assert(rest.len <= std.math.maxInt(u32));

    var parts = std.mem.splitScalar(u8, rest, ',');

    for (0..entries_per_document_max) |_| {
        const part = parts.next() orelse break;
        const trimmed = std.mem.trim(u8, part, " \t()");
        const space = std.mem.findAny(u8, trimmed, " \t") orelse trimmed.len;
        const name = trimmed[0..space];
        if (name.len == 0) continue;

        if (search.root_count == 0) {
            _ = dependencies.python_candidate_add(slot_index, io, &.{
                .base = search.directory,
                .module_name = name,
            });
        } else {
            dependencies.python_absolute_add(slot_index, io, search, name);
        }
    }
}

fn python_absolute_add(
    dependencies: *Dependencies,
    slot_index: u32,
    io: std.Io,
    search: *const Search,
    module_name: []const u8,
) void {
    assert(slot_index < dependencies.slots.len);
    assert(search.root_count > 0);
    assert(module_name.len > 0);

    dependencies.path_add(slot_index, io, search.directory);

    for (0..search.root_count) |position| {
        var storage: [path_buffer_bytes]u8 = undefined;
        const root = search.root_of(@intCast(position), &storage) orelse continue;

        if (dependencies.python_candidate_add(slot_index, io, &.{
            .base = root,
            .module_name = module_name,
        })) return;
    }
}

fn python_candidate_add(
    dependencies: *Dependencies,
    slot_index: u32,
    io: std.Io,
    options: *const struct { base: []const u8, module_name: []const u8 },
) bool {
    assert(slot_index < dependencies.slots.len);
    assert(options.module_name.len > 0);

    if (options.base.len == 0) return false;

    var relative: [path_buffer_bytes]u8 = undefined;
    if (options.module_name.len >= relative.len) return false;

    @memcpy(relative[0..options.module_name.len], options.module_name);
    std.mem.replaceScalar(u8, relative[0..options.module_name.len], '.', '/');

    for ([_][]const u8{ ".py", "/__init__.py" }) |suffix| {
        if (options.module_name.len + suffix.len > relative.len) continue;

        @memcpy(relative[options.module_name.len..][0..suffix.len], suffix);

        const name = relative[0 .. options.module_name.len + suffix.len];
        var joined: [path_buffer_bytes]u8 = undefined;

        const path = path_joined(&joined, &.{
            .base = options.base,
            .relative = name,
        }) orelse continue;

        if (scylla.path.stat_of(io, path) != null) {
            dependencies.path_add(slot_index, io, path);

            return true;
        }
    }

    dependencies.python_package_add(slot_index, io, &.{
        .base = options.base,
        .relative = relative[0..options.module_name.len],
    });

    return false;
}

fn python_package_add(
    dependencies: *Dependencies,
    slot_index: u32,
    io: std.Io,
    options: *const struct { base: []const u8, relative: []const u8 },
) void {
    assert(slot_index < dependencies.slots.len);
    assert(options.base.len > 0);
    assert(options.relative.len <= std.math.maxInt(u32));

    var end: usize = 0;

    for (0..options.relative.len) |_| {
        var joined: [path_buffer_bytes]u8 = undefined;

        end = std.mem.findScalarPos(u8, options.relative, end + 1, '/') orelse options.relative.len;

        const path = path_joined(&joined, &.{
            .base = options.base,
            .relative = options.relative[0..end],
        }) orelse return;

        if (!scylla.path.is_directory(io, path)) return;

        dependencies.path_add(slot_index, io, path);

        if (end == options.relative.len) return;
    }
}

fn path_joined(
    joined: *[path_buffer_bytes]u8,
    options: *const struct { base: []const u8, relative: []const u8 },
) ?[]const u8 {
    assert(options.base.len > 0);
    assert(options.relative.len > 0);

    const length = scylla.path.join(joined, &.{
        .base = options.base,
        .relative = options.relative,
    }) catch |err| switch (err) {
        error.Overflow => return null,
    };

    return joined[0..length];
}

fn parent_climb(directory: []const u8, levels: u32) ?[]const u8 {
    assert(directory.len <= std.math.maxInt(u32));
    assert(levels <= path_buffer_bytes);

    var current = directory;

    for (0..levels) |_| {
        const parent = std.Io.Dir.path.dirname(current) orelse return null;
        if (std.mem.eql(u8, parent, current)) return null;

        current = parent;
    }

    if (current.len == 0) return null;
    return current;
}

fn uri_path(uri: []const u8, storage: *[path_buffer_bytes]u8) ?[]const u8 {
    assert(uri.len > 0);

    var buffer: scylla.Buffer = .{ .allocated = false, .bytes = storage, .length = 0 };

    scylla.uri.decode(&buffer, uri) catch |err| switch (err) {
        error.Overflow, error.SchemeNotFile => return null,
    };

    const result = buffer.const_slice();
    if (result.len == 0) return null;

    assert(result.len <= storage.len);

    return result;
}

fn path_add(dependencies: *Dependencies, slot_index: u32, io: std.Io, path: []const u8) void {
    assert(slot_index < dependencies.slots.len);
    assert(path.len <= std.math.maxInt(u32));

    if (path.len == 0) return;
    if (path.len > std.math.maxInt(u16)) {
        dependencies.slots[slot_index].overflowed = true;

        return;
    }

    const slot = &dependencies.slots[slot_index];
    const entries = dependencies.slot_entries(slot_index);
    const paths = dependencies.slot_paths(slot_index);

    for (entries[0..slot.entry_count]) |entry| {
        const held = paths[entry.path_offset..][0..entry.path_length];
        if (std.mem.eql(u8, held, path)) return;
    }

    if (slot.entry_count >= entries_per_document_max) {
        slot.overflowed = true;

        return;
    }

    if (slot.paths_used + path.len > paths_bytes_per_document) {
        slot.overflowed = true;

        return;
    }

    const offset = slot.paths_used;

    @memcpy(paths[offset..][0..path.len], path);
    slot.paths_used += @intCast(path.len);

    entries[slot.entry_count] = .{
        .path_length = @intCast(path.len),
        .path_offset = offset,
        .stat = scylla.path.stat_of(io, path),
    };

    slot.entry_count += 1;

    assert(slot.entry_count <= entries_per_document_max);
    assert(slot.paths_used <= paths_bytes_per_document);
}

fn slot_entries(dependencies: *const Dependencies, slot_index: u32) []Entry {
    assert(slot_index < dependencies.slots.len);

    const start: usize = @as(usize, slot_index) * entries_per_document_max;

    assert(start + entries_per_document_max <= dependencies.entries.len);

    return dependencies.entries[start..][0..entries_per_document_max];
}

fn slot_paths(dependencies: *const Dependencies, slot_index: u32) []u8 {
    assert(slot_index < dependencies.slots.len);

    const start: usize = @as(usize, slot_index) * paths_bytes_per_document;

    assert(start + paths_bytes_per_document <= dependencies.paths.len);

    return dependencies.paths[start..][0..paths_bytes_per_document];
}

test "dependencies track imported zig files and detect disk changes" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{ .iterate = false });
    defer temporary.cleanup();

    try temporary.dir.writeFile(io, .{ .sub_path = "kind.zig", .data = "pub const a = 1;\n" });
    try temporary.dir.writeFile(io, .{
        .sub_path = "main.zig",
        .data = "const kind = @import(\"kind.zig\");\n",
    });

    const main_path = try temporary.dir.realPathFileAlloc(io, "main.zig", gpa);
    defer gpa.free(main_path);

    var uri_buffer: scylla.Buffer = try .init(gpa, 1024);
    defer uri_buffer.deinit(gpa);

    try scylla.uri.encode(&uri_buffer, main_path);

    var static_allocator: StaticAllocator = .init(gpa);
    defer static_allocator.deinit();

    const frozen = static_allocator.allocator();
    var dependencies: Dependencies = try .init(frozen, 2);
    defer dependencies.deinit(frozen);

    var imports: Imports = undefined;

    try imports.init(frozen, io, &Imports.test_capacity);
    defer imports.deinit(frozen);

    var document: Document = try .init(frozen, &.{
        .diagnostic_bytes_max = 1024,
        .diagnostic_count_max = 8,
        .directive_count_max = 8,
        .line_count_max = 8,
        .text_bytes_max = 1024,
        .uri_bytes_max = 1024,
    });

    defer document.deinit(frozen);

    try document.file.uri_set(uri_buffer.const_slice());
    try document.file.text_replace("const kind = @import(\"kind.zig\");\n");
    document.state.language = .zig;

    {
        var scope = static_allocator.freeze_scope();
        defer scope.leave();

        dependencies.record(0, io, document.view(), &imports, "");
        try std.testing.expect(!dependencies.is_stale(0, io));

        _ = imports.open(&.{ .from = uri_buffer.const_slice(), .specifier = "kind.zig" }).?;
        dependencies.record(0, io, document.view(), &imports, "");
        try std.testing.expect(!dependencies.is_stale(0, io));
    }

    try temporary.dir.writeFile(io, .{
        .sub_path = "kind.zig",
        .data = "pub const a = 1;\npub const b = 2;\n",
    });

    {
        var scope = static_allocator.freeze_scope();
        defer scope.leave();

        try std.testing.expect(dependencies.is_stale(0, io));
        dependencies.record(0, io, document.view(), &imports, "");
        try std.testing.expect(!dependencies.is_stale(0, io));

        dependencies.invalidate_importers(1);
        try std.testing.expect(dependencies.is_stale(0, io));
        try std.testing.expect(!dependencies.is_stale(1, io));
    }
}

test "dependencies go stale when an import that was missing appears" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{ .iterate = false });
    defer temporary.cleanup();

    try temporary.dir.createDirPath(io, "app/views");
    try temporary.dir.createDirPath(io, "src");
    try temporary.dir.writeFile(io, .{ .sub_path = "app/__init__.py", .data = "" });

    const root = try temporary.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    const cases = [_]struct { appears: []const u8, path: []const u8, source: []const u8 }{
        .{
            .appears = "app/views/later.zig",
            .path = "app/views/main.zig",
            .source = "const later = @import(\"later.zig\");\n",
        },
        .{
            .appears = "app/views/helper.py",
            .path = "app/views/page.py",
            .source = "from helper import gamma\n",
        },
        .{
            .appears = "app/names.py",
            .path = "app/views/page.py",
            .source = "from app.names import gamma\n",
        },
        .{
            .appears = "app/sibling.py",
            .path = "app/views/page.py",
            .source = "from ..sibling import gamma\n",
        },
        .{
            .appears = "src/billing.py",
            .path = "app/views/page.py",
            .source = "import os, billing\n",
        },
    };

    const file_time_step_milliseconds = 40;

    for (cases) |case| {
        try io.sleep(.fromMilliseconds(file_time_step_milliseconds), .awake);

        const path = try std.Io.Dir.path.join(gpa, &.{ root, case.path });
        defer gpa.free(path);

        var dependencies: Dependencies = try .init(gpa, 1);
        defer dependencies.deinit(gpa);

        dependencies.clear(0);

        if (std.mem.endsWith(u8, path, ".zig")) {
            dependencies.zig_imports_add(0, io, &.{ .document_path = path, .source = case.source });
        } else {
            const search: Search = .init(io, &.{
                .directory = scylla.path.directory_of(path),
                .project_root = root,
            });

            dependencies.python_imports_add(0, io, case.source, &search);
        }

        dependencies.slots[0].consulted_imports = true;

        try std.testing.expect(!dependencies.is_stale(0, io));
        try temporary.dir.writeFile(io, .{ .sub_path = case.appears, .data = "value = 1\n" });
        try std.testing.expect(dependencies.is_stale(0, io));
    }
}

test "dependencies track every module of a python import spread over lines" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{ .iterate = false });
    defer temporary.cleanup();

    try temporary.dir.createDirPath(io, "app");

    const root = try temporary.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    const directory = try std.Io.Dir.path.join(gpa, &.{ root, "app" });
    defer gpa.free(directory);

    const sources = [_][]const u8{
        "from . import scopes\n",
        "from . import(scopes)\n",
        "from. import scopes\n",
        "from . import (\n    scopes,\n)\n",
        "from . import (  # noqa\n    # first ) here\n    other,\n\n    scopes as held,\n)\n",
        "from . import (other,\r\n    scopes)\r\n",
        "from . import \\\n    other, \\\n    scopes\nvalue = 1\n",
        "from \\\n    .scopes import value\n",
        "import other, \\\n    scopes\n",
        "\"\"\"Taken\nfrom the client (see\n\"\"\"\nfrom . import scopes\n",
        "from . import (\n    other,\nfrom . import scopes\n",
        "from . import (\n    scopes",
    };

    for (sources) |source| {
        try temporary.dir.writeFile(io, .{ .sub_path = "app/other.py", .data = "" });
        try temporary.dir.writeFile(io, .{ .sub_path = "app/scopes.py", .data = "value = 1\n" });

        var dependencies: Dependencies = try .init(gpa, 1);
        defer dependencies.deinit(gpa);

        dependencies.clear(0);

        const search: Search = .init(io, &.{ .directory = directory, .project_root = root });

        dependencies.python_imports_add(0, io, source, &search);
        dependencies.slots[0].consulted_imports = true;

        try std.testing.expect(!dependencies.is_stale(0, io));
        try temporary.dir.writeFile(io, .{ .sub_path = "app/scopes.py", .data = "value = 200\n" });
        try std.testing.expect(dependencies.is_stale(0, io));
    }
}
