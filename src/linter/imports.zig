const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const Buffer = scylla.Buffer;
const CodeTokens = @import("code_tokens.zig");
const DomainIndex = @import("domain_index.zig");
const Front = scylla.Front;
const Fronts = scylla.Fronts;
const NamedNodes = @import("named_nodes.zig");
const Pairs = scylla.Brackets;
const Token = scylla.Token;
const TokenIndex = scylla.TokenIndex;

code_tokens: CodeTokens,
consulted: bool,
domain_index: DomainIndex,
fronts: Fronts,
hops: Hops,
io: std.Io,
joined: []u8,
located: Buffer,
named_nodes: NamedNodes,
opened: Opened,
pairs: Pairs,
parsed: Buffer,
source: []u8,
source_length: u32,
token_index: TokenIndex,

const Imports = @This();

pub const Capacity = struct {
    front: Front.Capacity,
    path_bytes_max: u32,
    source_bytes_max: u32,
};

pub const File = struct {
    code_tokens: []const Token,
    domain_index: *DomainIndex,
    front: *const Front,
    named_nodes: *NamedNodes,
    pairs: *const Pairs,
    path: []const u8,
    source: []const u8,
    token_index: *const TokenIndex,

    pub fn nodes(file: *const File) *const NamedNodes {
        assert(file.front.node_count() > 0);
        assert(file.path.len > 0);

        file.named_nodes.ensure(file.front);

        return file.named_nodes;
    }
};

pub const Hop = struct {
    specifier: []const u8,
    suffix: []const u8,
};

pub const HopKey = struct {
    member: []const u8,
    path: []const u8,
};

pub const Opening = struct {
    from: []const u8,
    specifier: []const u8,
};

const Hops = struct {
    bytes: [hop_bytes_max]u8,
    slots: [hop_slot_count]Slot,
    used: u32,

    const Slot = struct {
        file_length: u16,
        file_offset: u16,
        member_length: u8,
        member_offset: u16,
        occupied: bool,
        specifier_length: u8,
        specifier_offset: u16,
        suffix_length: u8,
        suffix_offset: u16,
    };

    fn clear(hops: *Hops) void {
        hops.used = 0;

        for (&hops.slots) |*slot| slot.occupied = false;

        assert(hops.used == 0);
        assert(!hops.slots[0].occupied);
    }

    fn hash_of(key: *const HopKey) u64 {
        assert(key.path.len > 0);
        assert(key.member.len > 0);

        var hasher = std.hash.Fnv1a_64.init();

        hasher.update(key.path);
        hasher.update(&.{0});
        hasher.update(key.member);

        return hasher.final();
    }

    fn slice_of(hops: *const Hops, offset: u16, length: usize) []const u8 {
        const start: usize = offset;

        assert(start + length <= hops.used);
        assert(hops.used <= hop_bytes_max);

        return hops.bytes[start .. start + length];
    }

    fn matches(hops: *const Hops, slot: *const Slot, key: *const HopKey) bool {
        assert(slot.occupied);
        assert(key.member.len > 0);

        if (slot.file_length != key.path.len) return false;
        if (slot.member_length != key.member.len) return false;

        const stored_file = hops.slice_of(slot.file_offset, slot.file_length);
        if (!std.mem.eql(u8, stored_file, key.path)) return false;

        const stored_member = hops.slice_of(slot.member_offset, slot.member_length);

        return std.mem.eql(u8, stored_member, key.member);
    }

    fn get(hops: *const Hops, key: *const HopKey) ?Hop {
        assert(hops.used <= hop_bytes_max);
        assert(key.path.len > 0);
        assert(key.member.len > 0);

        if (key.path.len > std.math.maxInt(u16)) return null;
        if (key.member.len > std.math.maxInt(u8)) return null;

        const base: u32 = @intCast(hash_of(key) % hop_slot_count);

        for (0..hop_probe_max) |step| {
            const index: u32 = (base + @as(u32, @intCast(step))) % hop_slot_count;
            const slot = &hops.slots[index];
            if (!slot.occupied) return null;
            if (!hops.matches(slot, key)) continue;

            return .{
                .specifier = hops.slice_of(slot.specifier_offset, slot.specifier_length),
                .suffix = hops.slice_of(slot.suffix_offset, slot.suffix_length),
            };
        }

        return null;
    }

    fn put(hops: *Hops, key: *const HopKey, hop: *const Hop) void {
        assert(hops.used <= hop_bytes_max);
        assert(key.path.len > 0);
        assert(key.member.len > 0);
        assert(hop.specifier.len > 0);

        if (key.path.len > std.math.maxInt(u16)) return;
        if (key.member.len > std.math.maxInt(u8)) return;
        if (hop.specifier.len > std.math.maxInt(u8)) return;
        if (hop.suffix.len > std.math.maxInt(u8)) return;

        const needed = key.path.len + key.member.len + hop.specifier.len + hop.suffix.len;
        if (hops.used + needed > hop_bytes_max) return;

        const base: u32 = @intCast(hash_of(key) % hop_slot_count);

        for (0..hop_probe_max) |step| {
            const index: u32 = (base + @as(u32, @intCast(step))) % hop_slot_count;
            const slot = &hops.slots[index];

            if (slot.occupied) {
                if (hops.matches(slot, key)) return;

                continue;
            }

            const file_offset = hops.append_bytes(key.path);
            const member_offset = hops.append_bytes(key.member);
            const specifier_offset = hops.append_bytes(hop.specifier);
            const suffix_offset = hops.append_bytes(hop.suffix);

            slot.* = .{
                .file_length = @intCast(key.path.len),
                .file_offset = file_offset,
                .member_length = @intCast(key.member.len),
                .member_offset = member_offset,
                .occupied = true,
                .specifier_length = @intCast(hop.specifier.len),
                .specifier_offset = specifier_offset,
                .suffix_length = @intCast(hop.suffix.len),
                .suffix_offset = suffix_offset,
            };

            return;
        }
    }

    fn append_bytes(hops: *Hops, text: []const u8) u16 {
        assert(hops.used + text.len <= hop_bytes_max);

        const offset: u16 = @intCast(hops.used);

        @memcpy(hops.bytes[hops.used .. hops.used + text.len], text);
        hops.used += @intCast(text.len);

        assert(hops.used <= hop_bytes_max);
        assert(offset + text.len == hops.used);

        return offset;
    }
};

pub const Opened = struct {
    bytes: [opened_bytes_max]u8,
    overflowed: bool,
    used: u32,

    const terminator = 0;

    fn clear(opened: *Opened) void {
        opened.overflowed = false;
        opened.used = 0;

        assert(opened.paths().len == 0);
    }

    fn contains(opened: *const Opened, path: []const u8) bool {
        assert(path.len > 0);

        var held = std.mem.splitScalar(u8, opened.paths(), terminator);

        for (0..opened.used + 1) |_| {
            const entry = held.next() orelse return false;
            if (std.mem.eql(u8, entry, path)) return true;
        }

        return false;
    }

    pub fn paths(opened: *const Opened) []const u8 {
        assert(opened.used <= opened_bytes_max);

        return opened.bytes[0..opened.used];
    }

    fn push(opened: *Opened, path: []const u8) void {
        assert(path.len > 0);
        assert(std.mem.findScalar(u8, path, terminator) == null);

        if (opened.contains(path)) return;

        if (path.len + 1 > opened_bytes_max - opened.used) {
            opened.overflowed = true;

            return;
        }

        @memcpy(opened.bytes[opened.used..][0..path.len], path);
        opened.bytes[opened.used + path.len] = terminator;
        opened.used += @intCast(path.len + 1);

        assert(opened.contains(path));
    }
};

const extension = ".zig";
const hop_bytes_max: u32 = 16_384;
const hop_probe_max: u32 = 8;
const hop_slot_count: u32 = 256;
const opened_bytes_max: u32 = 16_384;
const test_kind_source = "pub const Kind = enum { a, b };\n";

pub const test_capacity: Capacity = .{
    .front = .{
        .diagnostic_count_max = 64,
        .event_count_max = 1 << 12,
        .node_count_max = 1 << 10,
        .semantic = null,
        .tag_count_max = 64,
        .token_count_max = 1 << 11,
    },
    .path_bytes_max = 512,
    .source_bytes_max = 1 << 14,
};

pub fn init(
    imports: *Imports,
    gpa: std.mem.Allocator,
    io: std.Io,
    capacity: *const Capacity,
) std.mem.Allocator.Error!void {
    assert(capacity.front.semantic == null);
    assert(capacity.path_bytes_max > 0);
    assert(capacity.source_bytes_max > 0);

    imports.consulted = false;
    imports.hops.clear();
    imports.io = io;
    imports.opened.clear();
    imports.source_length = 0;

    imports.code_tokens = try .init(gpa, capacity.front.token_count_max);
    errdefer imports.code_tokens.deinit(gpa);

    imports.domain_index = try .init(gpa, &capacity.front);
    errdefer imports.domain_index.deinit(gpa);

    try imports.fronts.init(gpa, &capacity.front, .initOne(.zig), &.{});
    errdefer imports.fronts.deinit(gpa);

    imports.joined = try gpa.alloc(u8, capacity.path_bytes_max);
    errdefer gpa.free(imports.joined);

    imports.located = try .init(gpa, capacity.path_bytes_max);
    errdefer imports.located.deinit(gpa);

    imports.named_nodes = try .init(gpa, capacity.front.node_count_max);
    errdefer imports.named_nodes.deinit(gpa);

    imports.pairs = try .init(gpa, capacity.front.token_count_max);
    errdefer imports.pairs.deinit(gpa);

    imports.parsed = try .init(gpa, capacity.path_bytes_max);
    errdefer imports.parsed.deinit(gpa);

    imports.token_index = try .init(gpa, capacity.front.token_count_max);
    errdefer imports.token_index.deinit(gpa);

    imports.source = try gpa.alloc(u8, capacity.source_bytes_max);

    assert(imports.parsed.empty());
    assert(imports.source.len == capacity.source_bytes_max);
}

pub fn deinit(imports: *Imports, gpa: std.mem.Allocator) void {
    assert(imports.source_length < imports.source.len);

    gpa.free(imports.source);
    imports.token_index.deinit(gpa);
    imports.parsed.deinit(gpa);
    imports.pairs.deinit(gpa);
    imports.named_nodes.deinit(gpa);
    imports.located.deinit(gpa);
    gpa.free(imports.joined);
    imports.fronts.deinit(gpa);
    imports.domain_index.deinit(gpa);
    imports.code_tokens.deinit(gpa);
    imports.* = undefined;
}

pub fn reset(imports: *Imports) void {
    imports.consulted = false;
    imports.hops.clear();
    imports.opened.clear();
    imports.parsed.clear();

    assert(imports.parsed.empty());
    assert(!imports.consulted);
}

pub fn hop_get(imports: *const Imports, key: *const HopKey) ?Hop {
    assert(key.path.len > 0);
    assert(key.member.len > 0);

    const found = imports.hops.get(key) orelse return null;

    assert(imports.consulted);

    return found;
}

pub fn hop_put(imports: *Imports, key: *const HopKey, hop: *const Hop) void {
    assert(key.path.len > 0);
    assert(key.member.len > 0);
    assert(hop.specifier.len > 0);
    assert(imports.consulted);

    imports.hops.put(key, hop);
}

pub fn is_same_file(imports: *Imports, opening: *const Opening, local_path: []const u8) bool {
    assert(opening.specifier.len > 0);

    const joined = imports.path_resolve(opening) orelse return false;
    const local = imports.located_of(local_path) orelse return false;

    assert(joined.len > 0);

    return std.mem.eql(u8, joined, local);
}

pub fn path_resolve(imports: *Imports, opening: *const Opening) ?[]const u8 {
    assert(opening.specifier.len > 0);

    if (!std.mem.endsWith(u8, opening.specifier, extension)) return null;

    const base = imports.located_of(opening.from) orelse return null;

    const length = scylla.path.join(imports.joined, &.{
        .base = scylla.path.directory_of(base),
        .relative = opening.specifier,
    }) catch |err| switch (err) {
        error.Overflow => return null,
    };

    assert(length > 0);

    return imports.joined[0..length];
}

pub fn open(imports: *Imports, opening: *const Opening) ?File {
    assert(opening.specifier.len > 0);

    const joined = imports.path_resolve(opening) orelse return null;

    assert(joined.len > 0);

    if (std.mem.eql(u8, joined, imports.parsed.const_slice())) return imports.current();

    imports.parsed.clear();
    imports.path_note(joined);

    const body = std.Io.Dir.cwd().readFile(
        imports.io,
        joined,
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
        => return null,
    };

    if (body.len == imports.source.len) return null;

    _ = imports.fronts.parse(.of(.zig), body) catch |err| switch (err) {
        error.BindingsExhausted,
        error.ChecksExhausted,
        error.DepthExceeded,
        error.DiagnosticsExhausted,
        error.EventsExhausted,
        error.FactsExhausted,
        error.NodesExhausted,
        error.ReferencesExhausted,
        error.ScopesExhausted,
        error.TagsExhausted,
        error.TokensExhausted,
        => return null,
    };

    imports.parsed.push(joined) catch |err| switch (err) {
        error.Overflow => return null,
    };

    imports.domain_index.reset();
    imports.named_nodes.reset();
    imports.source_length = @intCast(body.len);
    imports.index_tokens() catch |err| switch (err) {
        error.DepthExceeded => return null,
    };

    return imports.current();
}

pub fn path_note(imports: *Imports, path: []const u8) void {
    assert(path.len > 0);

    imports.consulted = true;
    imports.opened.push(path);

    assert(imports.opened.used > 0);
}

pub fn directory_open(imports: *Imports, path: []const u8) ?std.Io.Dir {
    assert(path.len <= scylla.limits.path_bytes_max);

    const handle = std.Io.Dir.cwd().openDir(
        imports.io,
        path,
        .{ .iterate = true },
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
        => return null,
    };

    imports.consulted = true;

    return handle;
}

pub fn entry_next(imports: *const Imports, iterator: *std.Io.Dir.Iterator) ?std.Io.Dir.Entry {
    assert(imports.consulted);

    return iterator.next(imports.io) catch |err| switch (scylla.path.system_error_of(err)) {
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

fn index_tokens(imports: *Imports) error{DepthExceeded}!void {
    assert(!imports.parsed.empty());
    assert(imports.source_length < imports.source.len);

    const tokens = imports.fronts.front(.zig).tokens();

    imports.code_tokens.build(tokens);
    imports.token_index.build(tokens);

    try imports.pairs.build(.zig, imports.source[0..imports.source_length], tokens);
}

fn located_of(imports: *Imports, from: []const u8) ?[]const u8 {
    if (from.len == 0) return null;

    scylla.uri.decode(&imports.located, from) catch |err| switch (err) {
        error.Overflow => return null,
        error.SchemeNotFile => return from,
    };

    if (imports.located.empty()) return null;
    return imports.located.const_slice();
}

pub fn current(imports: *Imports) ?File {
    assert(imports.source_length < imports.source.len);

    if (imports.parsed.empty()) return null;

    return .{
        .code_tokens = imports.code_tokens.slice(),
        .domain_index = &imports.domain_index,
        .front = imports.fronts.front(.zig),
        .named_nodes = &imports.named_nodes,
        .pairs = &imports.pairs,
        .path = imports.parsed.const_slice(),
        .source = imports.source[0..imports.source_length],
        .token_index = &imports.token_index,
    };
}

test "an import resolves beside the file that names it" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{ .iterate = false });
    defer temporary.cleanup();

    try temporary.dir.writeFile(io, .{ .sub_path = "kind.zig", .data = test_kind_source });
    try temporary.dir.writeFile(io, .{ .sub_path = "main.zig", .data = "" });

    const from = try std.Io.Dir.path.join(gpa, &.{
        std.testing.TmpDir.parent_dir_path,
        &temporary.sub_path,
        "main.zig",
    });

    defer gpa.free(from);

    var imports: Imports = undefined;

    try imports.init(gpa, io, &test_capacity);
    defer imports.deinit(gpa);

    const standard = imports.open(&.{ .from = from, .specifier = "std" });
    const absent = imports.open(&.{ .from = from, .specifier = "absent.zig" });
    const detached = imports.open(&.{ .from = "", .specifier = "kind.zig" });

    try std.testing.expect(standard == null);
    try std.testing.expect(absent == null);
    try std.testing.expect(detached == null);
    try std.testing.expect(imports.consulted);
    try std.testing.expect(std.mem.endsWith(u8, imports.opened.paths(), "absent.zig\x00"));

    const file = imports.open(&.{ .from = from, .specifier = "kind.zig" }).?;

    try std.testing.expect(imports.consulted);
    try std.testing.expect(std.mem.endsWith(u8, file.path, "kind.zig"));
    try std.testing.expectEqualStrings(test_kind_source, file.source);
    try std.testing.expect(file.front.node_count() > 1);

    const again = imports.open(&.{ .from = from, .specifier = "./kind.zig" }).?;

    try std.testing.expectEqual(file.front, again.front);
    try std.testing.expectEqualStrings(file.path, again.path);

    imports.reset();

    try std.testing.expect(!imports.consulted);
    try std.testing.expect(imports.parsed.empty());
}

test "an import resolves beside a file named by its uri" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{ .iterate = false });
    defer temporary.cleanup();

    try temporary.dir.writeFile(io, .{ .sub_path = "kind.zig", .data = test_kind_source });
    try temporary.dir.writeFile(io, .{ .sub_path = "main.zig", .data = "" });

    const absolute = try temporary.dir.realPathFileAlloc(io, "main.zig", gpa);
    defer gpa.free(absolute);

    var uri: Buffer = try .init(gpa, 1024);
    defer uri.deinit(gpa);

    try scylla.uri.encode(&uri, absolute);

    var imports: Imports = undefined;

    try imports.init(gpa, io, &test_capacity);
    defer imports.deinit(gpa);

    const file = imports.open(&.{ .from = uri.const_slice(), .specifier = "kind.zig" }).?;

    try std.testing.expectEqualStrings(test_kind_source, file.source);
    try std.testing.expect(scylla.path.is_absolute(file.path));
    try std.testing.expect(imports.is_same_file(
        &.{
            .from = file.path,
            .specifier = "main.zig",
        },
        uri.const_slice(),
    ));

    imports.hop_put(
        &.{ .member = "sub", .path = file.path },
        &.{ .specifier = "sub.zig", .suffix = "Kind" },
    );

    const hop = imports.hop_get(&.{ .member = "sub", .path = file.path }).?;

    try std.testing.expectEqualStrings("sub.zig", hop.specifier);
    try std.testing.expectEqualStrings("Kind", hop.suffix);

    imports.reset();

    try std.testing.expectEqual(null, imports.hop_get(&.{ .member = "sub", .path = file.path }));
}
