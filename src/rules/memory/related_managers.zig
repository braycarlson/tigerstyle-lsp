const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const no_dynamic_alloc = @import("no_dynamic_alloc.zig");
const scan = scylla.scan;
const Context = @import("../context.zig");
const Front = scylla.Front;
const Imports = @import("../../linter.zig").Imports;
const Name = @import("../recent.zig").Name;
const NamePostings = @import("../../linter.zig").NamePostings;
const PythonImport = scylla.python.Import;
const RecentType = @import("../recent.zig").RecentType;
const Span = scylla.Span;

front: ?*const Front,
marks: Marks,
recent: RecentType(Name, bool),

const Marks = std.bit_set.Static(mark_count);
const RelatedManagers = @This();

const Lines = struct {
    source: []const u8,
    start: u32 = 0,

    fn next(lines: *Lines) ?u32 {
        assert(lines.start <= lines.source.len);

        if (lines.start == lines.source.len) return null;

        const start = lines.start;
        const end = std.mem.findScalarPos(u8, lines.source, start, '\n') orelse lines.source.len;

        lines.start = @intCast(@min(end + 1, lines.source.len));

        assert(lines.start > start);

        return start;
    }
};

const Mentions = struct {
    position: u32 = 0,
    source: []const u8,

    fn next(mentions: *Mentions) ?u32 {
        assert(mentions.position <= mentions.source.len);

        const start = mentions.position;
        const hit = std.mem.findPos(u8, mentions.source, start, related_name_word) orelse {
            return null;
        };

        const found: u32 = @intCast(hit);

        mentions.position = @intCast(hit + related_name_word.len);

        assert(found >= start);
        assert(mentions.position > start);

        return found;
    }
};

const Search = struct {
    context: *const Context,
    from_path: []const u8,
    imports: *Imports,
    managers: *RelatedManagers,
    name: ?[]const u8,
    read_count: u32 = 0,

    fn finds(search: *Search) bool {
        assert(search.from_path.len > 0);
        assert(search.read_count == 0);

        for (search.context.front.nodes_of(.import)) |position| {
            if (search.read_count >= file_count_max) return false;

            const statement = search.context.view(position).python.as_import() orelse continue;
            if (search.finds_through(&statement)) return true;
        }

        return false;
    }

    fn finds_beside(search: *Search, level: u32, segments: []const Span) bool {
        assert(level <= search.context.source.len);
        assert(segments.len > 0);
        assert(segments.len <= segment_count_max);

        const steps: u32 = if (level > 0) 1 else parent_count_max;
        var directory = std.Io.Dir.path.dirname(search.from_path) orelse return false;

        for (1..@max(level, 1)) |_| {
            directory = std.Io.Dir.path.dirname(directory) orelse return false;
        }

        for (0..steps) |_| {
            if (search.finds_in(directory, segments)) return true;

            const parent = std.Io.Dir.path.dirname(directory) orelse return false;
            if (parent.len == directory.len) return false;

            directory = parent;
        }

        return false;
    }

    fn finds_in(search: *Search, directory: []const u8, segments: []const Span) bool {
        assert(directory.len > 0);
        assert(segments.len > 0);

        var buffer: [path_length_max]u8 = undefined;
        if (directory.len >= buffer.len) return false;

        @memcpy(buffer[0..directory.len], directory);

        var length = directory.len;

        for (segments) |segment| {
            const piece = segment.text(search.context.source);
            if (length + 1 + piece.len + suffixes[1].len >= buffer.len) return false;

            buffer[length] = '/';
            length += 1;
            @memcpy(buffer[length .. length + piece.len], piece);
            length += piece.len;
        }

        for (suffixes) |suffix| {
            if (length + suffix.len > buffer.len) continue;

            @memcpy(buffer[length .. length + suffix.len], suffix);

            const body = search.read(buffer[0 .. length + suffix.len]) orelse continue;

            return search.takes(body);
        }

        return false;
    }

    fn finds_through(search: *Search, statement: *const PythonImport) bool {
        const level = statement.level();
        var storage: [segment_count_max]Span = undefined;
        var segments: scylla.ArrayType(Span) = .init_storage(&storage);

        assert(search.read_count < file_count_max);

        statement.module_segments(&segments) catch |err| switch (err) {
            error.Truncated => return false,
        };

        if (segments.count() > 0) return search.finds_beside(level, segments.const_slice());

        var aliases = statement.aliases();

        for (0..aliases.remaining) |_| {
            if (search.read_count >= file_count_max) return false;

            const alias = aliases.next() orelse return false;
            if (alias.is_wildcard()) continue;

            segments.clear();

            alias.name_segments(&segments) catch |err| switch (err) {
                error.Truncated => continue,
            };

            if (segments.count() == 0) continue;
            if (search.finds_beside(level, segments.const_slice())) return true;
        }

        return false;
    }

    fn read(search: *Search, path: []const u8) ?[]const u8 {
        const imports = search.imports;

        assert(path.len > 0);
        assert(path.len <= path_length_max);

        imports.parsed.clear();
        imports.source_length = 0;
        imports.consulted = true;

        const body = std.Io.Dir.cwd().readFile(imports.io, path, imports.source) catch |err| {
            switch (scylla.path.system_error_of(err)) {
                error.AccessDenied,
                error.FileNotFound,
                error.IsDirectory,
                error.NameTooLong,
                error.NotDirectory,
                error.PathNotFound,
                error.PermissionDenied,
                error.SymlinkLoop,
                error.Unexpected,
                => return null,
            }
        };

        search.read_count += 1;

        return body;
    }

    fn takes(search: *Search, body: []const u8) bool {
        assert(body.len <= search.imports.source.len);
        assert(search.read_count > 0);

        if (body.len == search.imports.source.len) return false;
        if (search.name) |name| return source_declares(&.{ .name = name, .source = body });

        search.managers.mark_declared(body);

        return false;
    }
};

const class_opener = "class ";
const file_count_max: u32 = 16;
const horizontal_space = " \t";
const key_length_max: u32 = 64;
const key_other = "\x80";
const mark_count: u32 = 1 << 16;
const parent_count_max: u32 = 8;
const path_length_max: u32 = no_dynamic_alloc.python_import_path_max;
const relation_words = [_][]const u8{ "ForeignKey", "GenericRelation", "ManyToManyField" };
const segment_count_max: u32 = 8;
const related_name_word = "related_name";
const set_suffix = "_set";
const suffixes = [_][]const u8{ ".py", "/__init__.py" };
pub const unbuilt: RelatedManagers = .{ .front = null, .marks = undefined, .recent = undefined };

pub fn collect_lines(source: []const u8, postings: *NamePostings) void {
    assert(source.len <= std.math.maxInt(u32));
    assert(!postings.is_settled());

    if (!has_a_relation_field(source)) return;

    var buffer: [key_length_max]u8 = undefined;
    var lines: Lines = .{ .source = source };

    for (0..source.len + 1) |_| {
        const start = lines.next() orelse return;

        if (key_of_line(&buffer, line_at(source, start))) |key| postings.push(key, start);
    }
}

pub fn collect_names(source: []const u8, postings: *NamePostings) void {
    assert(source.len <= std.math.maxInt(u32));
    assert(!postings.is_settled());

    if (!has_a_relation_field(source)) return;

    var mentions: Mentions = .{ .source = source };

    for (0..source.len) |_| {
        const position = mentions.next() orelse return;
        const name = name_quoted_after(source, position) orelse continue;

        if (name.len > 0) postings.push(name, position);
    }
}

pub fn declares(
    managers: *RelatedManagers,
    context: *const Context,
    name: []const u8,
) bool {
    assert(context.front.language == .python);
    assert(name.len > 0);

    if (file_declares(context, name)) return true;

    const imports = context.imports orelse return false;
    if (context.path.len == 0) return false;

    var buffer: [path_length_max]u8 = undefined;
    const from_path = no_dynamic_alloc.python_import_from_path(context, imports, &buffer) orelse {
        return false;
    };

    var search: Search = .{
        .context = context,
        .from_path = from_path,
        .imports = imports,
        .managers = managers,
        .name = null,
    };

    if (managers.front) |held| {
        assert(held == context.front);
    } else {
        managers.* = .{ .front = context.front, .marks = .empty, .recent = .empty };

        const is_found = search.finds();

        assert(!is_found);
    }

    const key: Name = .{ .text = name };
    if (managers.recent.find(key)) |held| return held.*;
    if (!managers.may_import(name)) return false;

    search.name = name;
    search.read_count = 0;

    return managers.recent.insert(key, search.finds()).*;
}

pub fn file_declares(context: *const Context, name: []const u8) bool {
    assert(context.front.language == .python);
    assert(name.len > 0);

    const source = context.source;
    var mentions = context.listed(&.{ .name = name, .role = .related_name });

    for (0..mentions.remaining()) |_| {
        const position = mentions.next() orelse break;
        const held = name_quoted_after(source, position) orelse continue;
        if (std.mem.eql(u8, held, name)) return true;
    }

    if (line_listed_declares(context, &.{ .key = name, .name = name })) return true;

    const stem = std.mem.cutSuffix(u8, name, set_suffix) orelse return false;
    if (stem.len == 0) return false;

    var buffer: [key_length_max]u8 = undefined;

    return line_listed_declares(context, &.{ .key = key_of_class(&buffer, stem), .name = name });
}

pub fn source_declares(options: *const struct { name: []const u8, source: []const u8 }) bool {
    assert(options.name.len > 0);
    assert(options.source.len <= std.math.maxInt(u32));

    if (!has_a_relation_field(options.source)) return false;

    var mentions: Mentions = .{ .source = options.source };

    for (0..options.source.len) |_| {
        const position = mentions.next() orelse break;
        const held = name_quoted_after(options.source, position) orelse continue;
        if (std.mem.eql(u8, held, options.name)) return true;
    }

    var lines: Lines = .{ .source = options.source };

    for (0..options.source.len + 1) |_| {
        const start = lines.next() orelse return false;

        if (line_declares(&.{ .line = line_at(options.source, start), .name = options.name })) {
            return true;
        }
    }

    return false;
}

pub fn reset(managers: *RelatedManagers) void {
    managers.front = null;

    assert(managers.front == null);
}

fn has_a_relation_field(source: []const u8) bool {
    assert(source.len <= std.math.maxInt(u32));

    for (relation_words) |word| {
        assert(word.len > 0);

        if (std.mem.find(u8, source, word) != null) return true;
    }

    return false;
}

fn key_of_class(buffer: *[key_length_max]u8, name: []const u8) []const u8 {
    assert(name.len <= std.math.maxInt(u32));

    const length = for (name[0..@min(name.len, buffer.len)], 0..) |byte, position| {
        if (!scan.is_identifier_part(byte)) break position;

        buffer[position] = std.ascii.toLower(byte);
    } else @min(name.len, buffer.len);

    assert(length <= buffer.len);

    if (length == 0) return key_other;
    return buffer[0..length];
}

fn key_of_line(buffer: *[key_length_max]u8, line: []const u8) ?[]const u8 {
    assert(line.len <= std.math.maxInt(u32));

    if (std.mem.cutPrefix(u8, line, class_opener)) |name| return key_of_class(buffer, name);

    const length = for (line, 0..) |byte, position| {
        const is_a_part = byte >= 0x80 or scan.is_identifier_part(byte);
        if (!is_a_part) break position;
    } else return null;

    assert(length < line.len);

    if (length == 0) return null;

    const rest = scan.trim_ascii(line[length..]);
    if (rest.len == 0) return null;
    if (rest[0] != '=') return null;
    return line[0..length];
}

fn line_at(source: []const u8, start: u32) []const u8 {
    assert(start < source.len);

    const end = std.mem.findScalarPos(u8, source, start, '\n') orelse source.len;

    assert(end >= start);

    return scan.trim_ascii(source[start..end]);
}

fn line_declares(options: *const struct { line: []const u8, name: []const u8 }) bool {
    assert(options.name.len > 0);
    assert(options.line.len <= std.math.maxInt(u32));

    if (std.mem.cutPrefix(u8, options.line, options.name)) |after| {
        const rest = scan.trim_ascii(after);

        if (rest.len > 0) {
            if (rest[0] == '=') {
                if (std.mem.find(u8, rest, "ManyToManyField") != null) return true;
                if (std.mem.find(u8, rest, "GenericRelation") != null) return true;
            }
        }
    }

    const stem = std.mem.cutSuffix(u8, options.name, set_suffix) orelse return false;
    if (stem.len == 0) return false;

    const declared = std.mem.cutPrefix(u8, options.line, class_opener) orelse return false;
    if (declared.len <= stem.len) return false;
    if (scan.is_identifier_part(declared[stem.len])) return false;

    for (declared[0..stem.len], stem) |byte, wanted| {
        if (std.ascii.toLower(byte) != wanted) return false;
    }

    return true;
}

fn line_listed_declares(
    context: *const Context,
    options: *const struct { key: []const u8, name: []const u8 },
) bool {
    assert(options.key.len > 0);
    assert(options.name.len > 0);

    var lines = context.listed(&.{ .name = options.key, .role = .related_line });

    for (0..lines.remaining()) |_| {
        const start = lines.next() orelse return false;

        if (line_declares(&.{ .line = line_at(context.source, start), .name = options.name })) {
            return true;
        }
    }

    return false;
}

fn mark_declared(managers: *RelatedManagers, source: []const u8) void {
    assert(managers.front != null);
    assert(source.len <= std.math.maxInt(u32));

    if (!has_a_relation_field(source)) return;

    var mentions: Mentions = .{ .source = source };

    for (0..source.len) |_| {
        const position = mentions.next() orelse break;
        const name = name_quoted_after(source, position) orelse continue;

        managers.marks.set(mark_of(name));
    }

    var buffer: [key_length_max]u8 = undefined;
    var lines: Lines = .{ .source = source };

    for (0..source.len + 1) |_| {
        const start = lines.next() orelse return;
        const key = key_of_line(&buffer, line_at(source, start)) orelse continue;

        managers.marks.set(mark_of(key));
    }
}

fn mark_of(name: []const u8) u32 {
    assert(name.len <= std.math.maxInt(u32));

    const mark = std.hash.Fnv1a_32.hash(name) % mark_count;

    assert(mark < mark_count);

    return mark;
}

fn may_import(managers: *const RelatedManagers, name: []const u8) bool {
    assert(managers.front != null);
    assert(name.len > 0);

    if (managers.marks.isSet(mark_of(name))) return true;

    const stem = std.mem.cutSuffix(u8, name, set_suffix) orelse return false;
    if (stem.len == 0) return false;

    var buffer: [key_length_max]u8 = undefined;

    return managers.marks.isSet(mark_of(key_of_class(&buffer, stem)));
}

fn name_quoted_after(source: []const u8, position: u32) ?[]const u8 {
    assert(position < source.len);
    assert(std.mem.startsWith(u8, source[position..], related_name_word));

    if (position > 0) {
        if (scan.is_identifier_part(source[position - 1])) return null;
    }

    const after = source[position + related_name_word.len ..];
    const rest = std.mem.trimStart(u8, after, horizontal_space);
    if (rest.len == 0) return null;
    if (rest[0] != '=') return null;

    const quoted = std.mem.trimStart(u8, rest[1..], horizontal_space);
    if (quoted.len < 2) return null;

    const closers: []const u8 = switch (quoted[0]) {
        '"' => "\"\n",
        '\'' => "'\n",
        else => return null,
    };

    const end = std.mem.findAnyPos(u8, quoted, 1, closers) orelse return null;
    if (quoted[end] != quoted[0]) return null;
    return quoted[1..end];
}
