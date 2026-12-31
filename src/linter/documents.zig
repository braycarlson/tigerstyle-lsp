const std = @import("std");
const assert = std.debug.assert;
const json = @import("json");
const scylla = @import("scylla");
const Document = @import("document.zig");
const Encoding = scylla.LineIndex.Encoding;
const Fixes = scylla.Fixes;
const Handle = scylla.Documents.Handle;
const StaticAllocator = scylla.StaticAllocator;

fixes: []Fixes,
states: []Document.State,
texts: scylla.Documents,

const Documents = @This();

pub const Capacity = struct {
    fixes: Fixes.Capacity,
    state: Document.State.Capacity,
    texts: scylla.Documents.Capacity,
};

pub const Error = scylla.Documents.Error;

pub fn init(gpa: std.mem.Allocator, capacity: *const Capacity) std.mem.Allocator.Error!Documents {
    const document_count_max = capacity.texts.document_count_max;

    assert(document_count_max > 0);

    const states = try gpa.alloc(Document.State, document_count_max);
    errdefer gpa.free(states);

    var initialised: u32 = 0;
    errdefer for (states[0..initialised]) |*state| state.deinit(gpa);

    for (states) |*state| {
        state.* = try .init(gpa, capacity.state);
        initialised += 1;
    }

    const fixes = try gpa.alloc(Fixes, document_count_max);
    errdefer gpa.free(fixes);

    var fixes_initialised: u32 = 0;
    errdefer for (fixes[0..fixes_initialised]) |*table| table.deinit(gpa);

    for (fixes) |*table| {
        table.* = try .init(gpa, capacity.fixes);
        fixes_initialised += 1;
    }

    const texts: scylla.Documents = try .init(gpa, &capacity.texts);

    assert(initialised == document_count_max);
    assert(fixes_initialised == document_count_max);
    assert(texts.count() == 0);

    return .{ .fixes = fixes, .states = states, .texts = texts };
}

pub fn deinit(documents: *Documents, gpa: std.mem.Allocator) void {
    assert(documents.texts.count() <= documents.states.len);
    assert(documents.fixes.len == documents.states.len);

    for (documents.fixes) |*table| table.deinit(gpa);
    for (documents.states) |*state| state.deinit(gpa);

    gpa.free(documents.fixes);
    gpa.free(documents.states);
    documents.texts.deinit(gpa);
    documents.* = undefined;
}

pub fn close(documents: *Documents, handle: Handle) void {
    assert(handle.slot < documents.states.len);

    const index = documents.texts.index_of(handle);

    documents.states[index].reset();
    documents.fixes[index].clear();
    documents.texts.close(handle);

    assert(documents.states[index].diagnostics.empty());
    assert(documents.states[index].language == null);
    assert(documents.fixes[index].count() == 0);
}

pub fn count(documents: *const Documents) u32 {
    const held = documents.texts.count();

    assert(held <= documents.states.len);

    return held;
}

pub fn encoding_set(documents: *Documents, encoding: Encoding) void {
    documents.texts.encoding_set(encoding);

    assert(documents.texts.encoding_get() == encoding);
}

pub fn find(documents: *const Documents, uri: []const u8) ?Handle {
    assert(uri.len <= std.math.maxInt(u32));

    const found = documents.texts.find(uri) orelse return null;

    assert(found.slot < documents.states.len);

    return found;
}

pub fn find_text(documents: *Documents, message: *const json.Document, uri: json.Node) ?Handle {
    assert(@backingInt(uri) < message.node_count);

    const found = documents.texts.find_text(message, uri) orelse return null;

    assert(found.slot < documents.states.len);

    return found;
}

pub fn fixes_of(documents: *const Documents, handle: Handle) *const Fixes {
    assert(handle.slot < documents.fixes.len);

    const index = documents.texts.index_of(handle);

    assert(index < documents.fixes.len);

    return &documents.fixes[index];
}

pub fn fixes_of_mut(documents: *Documents, handle: Handle) *Fixes {
    assert(handle.slot < documents.fixes.len);

    const index = documents.texts.index_of(handle);

    assert(index < documents.fixes.len);

    return &documents.fixes[index];
}

pub fn get(documents: *const Documents, handle: Handle) Document.View {
    assert(handle.slot < documents.states.len);

    const index = documents.texts.index_of(handle);

    assert(index < documents.states.len);

    return .{ .file = documents.texts.get(handle), .state = &documents.states[index] };
}

pub fn get_mut(documents: *Documents, handle: Handle) Document.Entry {
    assert(handle.slot < documents.states.len);

    const index = documents.texts.index_of(handle);

    assert(index < documents.states.len);

    return .{ .file = documents.texts.get_mut(handle), .state = &documents.states[index] };
}

pub fn handles(documents: *const Documents) scylla.Documents.Handles {
    assert(documents.states.len > 0);

    return documents.texts.handles();
}

pub fn open_text(
    documents: *Documents,
    message: *const json.Document,
    uri: json.Node,
) Error!Handle {
    assert(@backingInt(uri) < message.node_count);

    const handle = try documents.texts.open_text(message, uri);

    assert(handle.slot < documents.states.len);

    return handle;
}

test Documents {
    var static_allocator: StaticAllocator = .init(std.testing.allocator);
    defer static_allocator.deinit();

    const gpa = static_allocator.allocator();
    var documents: Documents = try .init(gpa, &capacity_test);
    defer documents.deinit(gpa);

    var first: URI = undefined;

    try first.init("\"file:///a.rs\"");

    var again: URI = undefined;

    try again.init("\"file:///a.rs\"");

    var scope = static_allocator.freeze_scope();
    defer scope.leave();

    const handle = try first.opened(&documents);

    try std.testing.expectEqual(handle, try again.opened(&documents));
    try std.testing.expectEqual(@as(u32, 1), documents.count());
    try std.testing.expectEqual(handle, first.found(&documents).?);
    try std.testing.expectEqual(handle, documents.find("file:///a.rs").?);
    try std.testing.expectEqual(@as(?Handle, null), documents.find("file:///missing.rs"));
}

const capacity_test: Capacity = .{
    .fixes = .{ .edit_count_max = 8, .fix_count_max = 8, .text_bytes_max = 64 },
    .state = .{
        .diagnostic_bytes_max = 1 << 12,
        .diagnostic_count_max = 64,
        .directive_count_max = 8,
        .line_count_max = 8,
    },
    .texts = .{
        .document_count_max = 2,
        .line_count_max = 8,
        .pool_bytes_max = 2 * 4_096,
        .text_bytes_max = 4_096,
        .text_bytes_min = 4_096,
        .uri_bytes_max = 256,
    },
};

const URI = struct {
    parsed: json.DocumentType(.{ .node_count_max = 4, .text_bytes_max = 64 }),

    fn init(uri: *URI, source: []const u8) !void {
        assert(source.len > 0);

        try uri.parsed.parse(source);
    }

    fn opened(uri: *const URI, documents: *Documents) Error!Handle {
        return documents.open_text(&uri.parsed.base, uri.parsed.root());
    }

    fn found(uri: *const URI, documents: *Documents) ?Handle {
        return documents.find_text(&uri.parsed.base, uri.parsed.root());
    }
};

test "slots are reused after a close with their state reset" {
    var static_allocator: StaticAllocator = .init(std.testing.allocator);
    defer static_allocator.deinit();

    const gpa = static_allocator.allocator();
    var documents: Documents = try .init(gpa, &capacity_test);
    defer documents.deinit(gpa);

    var first: URI = undefined;

    try first.init("\"file:///a.rs\"");

    var second: URI = undefined;

    try second.init("\"file:///b.rs\"");

    var third: URI = undefined;

    try third.init("\"file:///c.rs\"");

    var scope = static_allocator.freeze_scope();
    defer scope.leave();

    const handle = try first.opened(&documents);

    _ = try second.opened(&documents);

    documents.get_mut(handle).state.language = .rust;
    documents.get_mut(handle).state.desynced = true;

    try std.testing.expectEqual(@as(u32, 2), documents.count());
    try std.testing.expectError(error.DocumentsExhausted, third.opened(&documents));
    try std.testing.expectEqual(scylla.Language.rust, documents.get(handle).state.language.?);
    try std.testing.expect(documents.get(handle).state.desynced);

    documents.close(handle);

    try std.testing.expectEqual(@as(u32, 1), documents.count());

    const reused = try third.opened(&documents);

    try std.testing.expectEqualStrings("file:///c.rs", documents.get(reused).file.uri());
    try std.testing.expectEqual(null, documents.get(reused).state.language);
    try std.testing.expect(!documents.get(reused).state.desynced);
    try std.testing.expectEqual(@as(u32, 2), documents.count());
}

test "each slot keeps its own fixes and a close drops them" {
    var static_allocator: StaticAllocator = .init(std.testing.allocator);
    defer static_allocator.deinit();

    const gpa = static_allocator.allocator();
    var documents: Documents = try .init(gpa, &capacity_test);
    defer documents.deinit(gpa);

    var first: URI = undefined;

    try first.init("\"file:///a.py\"");

    var second: URI = undefined;

    try second.init("\"file:///b.py\"");

    var third: URI = undefined;

    try third.init("\"file:///c.py\"");

    var scope = static_allocator.freeze_scope();
    defer scope.leave();

    const handle = try first.opened(&documents);
    const other = try second.opened(&documents);
    const fixes = documents.fixes_of_mut(handle);

    fixes.open("Insert a space", .safe, null);
    try fixes.edit(.{ .offset = 1, .length = 0 }, " ");

    try std.testing.expectEqual(@as(?u32, 0), fixes.close());
    try std.testing.expectEqual(@as(u32, 1), documents.fixes_of(handle).count());
    try std.testing.expectEqual(@as(u32, 0), documents.fixes_of(other).count());

    documents.close(handle);

    const reused = try third.opened(&documents);

    try std.testing.expectEqual(handle.slot, reused.slot);
    try std.testing.expectEqual(@as(u32, 0), documents.fixes_of(reused).count());
}
