const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const Chains = @import("../linter.zig").Chains;
const Front = scylla.Front;
const Span = scylla.Span;
const StaticAllocator = scylla.StaticAllocator;
const scan = scylla.scan;

count: u32,
entries: []Entry,
front: ?*const Front,
heads: []u32,
overflowed: bool,
slot_count: u32,
twins: []u32,

const ImportedNames = @This();

pub const Origin = struct {
    module: []const u8,
    name: []const u8,

    pub fn qualified(origin: *const Origin, rest: []const u8, buffer: []u8) ?[]const u8 {
        assert(origin.module.len > 0);
        assert(buffer.len > 0);

        const separator = if (origin.name.len > 0) "." else "";
        const parts = .{ origin.module, separator, origin.name, rest };

        return std.mem.print(buffer, "{s}{s}{s}{s}", parts) catch |err| switch (err) {
            error.NoSpaceLeft => null,
        };
    }
};

pub const Origins = union(enum) {
    indexed: Indexed,
    scanned: Scanned,

    const Indexed = struct {
        imported: *const ImportedNames,
        pending: u32,

        fn next(indexed: *Indexed) ?Origin {
            const source = indexed.imported.front.?.source;

            assert(!indexed.imported.overflowed);

            if (indexed.pending == absent) return null;

            const entry = &indexed.imported.entries[indexed.pending];

            assert(entry.next == absent or entry.next > indexed.pending);

            indexed.pending = entry.next;

            return .{ .module = entry.module.text(source), .name = entry.name.text(source) };
        }
    };

    const Scanned = struct {
        front: *const Front,
        name: []const u8,
        statements: []const u32,

        fn of(front: *const Front, name: []const u8) Scanned {
            assert(front.language == .python);
            assert(name.len > 0);

            return .{ .front = front, .name = name, .statements = front.nodes_of(.import) };
        }

        fn next(scanned: *Scanned) ?Origin {
            assert(scanned.name.len > 0);
            assert(scanned.statements.len <= scanned.front.node_count());

            for (0..scanned.statements.len) |_| {
                const statement = scanned.front.view(scanned.statements[0]).?;
                const text = statement.text(scanned.front.source);

                scanned.statements = scanned.statements[1..];

                var items = Items.of(text) orelse continue;

                for (0..text.len + 1) |_| {
                    const item = items.next() orelse break;
                    if (std.mem.eql(u8, item.bound, scanned.name)) return item.origin;
                }
            }

            return null;
        }
    };

    pub fn next(origins: *Origins) ?Origin {
        const found = switch (origins.*) {
            .indexed => |*indexed| indexed.next(),
            .scanned => |*scanned| scanned.next(),
        };

        if (found) |origin| assert(origin.module.len > 0);

        return found;
    }
};

const Entry = struct {
    bound: Span,
    collided: u32,
    module: Span,
    name: Span,
    next: u32,
    statement: u32,
    tail: u32,
    twin: u32,
};

const Item = struct {
    bound: []const u8,
    origin: Origin,

    fn of(options: *const struct { module: []const u8, written: []const u8 }) ?Item {
        assert(options.written.len <= std.math.maxInt(u32));
        assert(options.module.len <= std.math.maxInt(u32));

        const text = scan.trim_ascii(options.written);
        if (text.len == 0) return null;

        const split = std.mem.find(u8, text, alias_word) orelse {
            if (options.module.len == 0) return null;

            return .{ .bound = text, .origin = .{ .module = options.module, .name = text } };
        };

        const name = scan.trim_ascii(text[0..split]);
        const alias = scan.trim_ascii(text[split + alias_word.len ..]);
        if (name.len == 0) return null;
        if (alias.len == 0) return null;

        return .{
            .bound = alias,
            .origin = if (options.module.len == 0)
                .{ .module = name, .name = "" }
            else
                .{ .module = options.module, .name = name },
        };
    }
};

const Items = struct {
    module: []const u8,
    names: std.mem.SplitIterator(u8, .scalar),

    fn of(statement: []const u8) ?Items {
        assert(statement.len <= std.math.maxInt(u32));

        const text = scan.trim_ascii(statement);

        if (std.mem.cutPrefix(u8, text, "from ")) |from| {
            const split = std.mem.find(u8, from, import_word) orelse return null;
            const module = scan.trim_ascii(from[0..split]);
            const names = std.mem.trim(u8, from[split + import_word.len ..], " \t\r\n()");
            if (module.len == 0) return null;

            return .{ .module = module, .names = std.mem.splitScalar(u8, names, ',') };
        }

        const modules = std.mem.cutPrefix(u8, text, "import ") orelse return null;

        return .{ .module = "", .names = std.mem.splitScalar(u8, modules, ',') };
    }

    fn next(items: *Items) ?Item {
        assert(items.names.buffer.len <= std.math.maxInt(u32));

        for (0..items.names.buffer.len + 1) |_| {
            const written = items.names.next() orelse return null;
            if (Item.of(&.{ .module = items.module, .written = written })) |item| return item;
        }

        return null;
    }
};

const absent = Chains.absent;
const alias_word = " as ";
const import_word = " import ";
const part_separator = "\x00";

pub fn init(gpa: std.mem.Allocator, name_count_max: u32) std.mem.Allocator.Error!ImportedNames {
    assert(name_count_max > 0);
    assert(name_count_max < absent);

    const entries = try StaticAllocator.reserve(Entry, gpa, name_count_max);
    errdefer StaticAllocator.release(Entry, gpa, entries);

    const heads = try StaticAllocator.reserve(u32, gpa, Chains.head_count);
    errdefer StaticAllocator.release(u32, gpa, heads);

    const twins = try StaticAllocator.reserve(u32, gpa, Chains.head_count);

    assert(entries.len == name_count_max);

    return .{
        .count = 0,
        .entries = entries,
        .front = null,
        .heads = heads,
        .overflowed = false,
        .slot_count = Chains.heads_for(0),
        .twins = twins,
    };
}

pub fn deinit(imported: *ImportedNames, gpa: std.mem.Allocator) void {
    assert(imported.count <= imported.entries.len);
    assert(imported.heads.len == Chains.head_count);

    StaticAllocator.release(u32, gpa, imported.twins);
    StaticAllocator.release(u32, gpa, imported.heads);
    StaticAllocator.release(Entry, gpa, imported.entries);
    imported.* = undefined;
}

pub fn reset(imported: *ImportedNames) void {
    imported.front = null;

    assert(imported.heads.len == Chains.head_count);
}

pub fn ensure(imported: *ImportedNames, front: *const Front) void {
    assert(front.language == .python);

    if (imported.front) |held| {
        assert(held == front);

        return;
    }

    const statements = front.nodes_of(.import);

    imported.count = 0;
    imported.front = front;
    imported.overflowed = false;
    imported.slot_count = Chains.heads_for(@intCast(statements.len));

    @memset(imported.heads[0..imported.slot_count], absent);
    @memset(imported.twins[0..imported.slot_count], absent);

    for (statements) |statement| {
        const text = front.view(statement).?.text(front.source);
        var items = Items.of(text) orelse continue;

        for (0..text.len + 1) |_| {
            const item = items.next() orelse break;

            imported.push(statement, &item);

            if (imported.overflowed) return;
        }
    }

    assert(imported.count <= imported.entries.len);
}

fn push(imported: *ImportedNames, statement: u32, item: *const Item) void {
    assert(item.bound.len > 0);
    assert(!imported.overflowed);

    const first = imported.bound_first(item.bound);

    if (first) |position| {
        const head = &imported.entries[position];
        if (head.statement == statement) return;

        head.statement = statement;

        if (imported.holds(item)) return;
    }

    if (imported.count == imported.entries.len) {
        imported.overflowed = true;

        return;
    }

    imported.append(statement, item, first);
}

fn append(imported: *ImportedNames, statement: u32, item: *const Item, first: ?u32) void {
    if (first) |head| assert(head < imported.count);

    const position = imported.count;
    const source = imported.front.?.source;
    const twins = &imported.twins[imported.slot_of_twins(item)];

    assert(position < imported.entries.len);
    assert(!imported.overflowed);

    imported.entries[position] = .{
        .bound = span_of(&.{ .source = source, .text = item.bound }),
        .collided = absent,
        .module = span_of(&.{ .source = source, .text = item.origin.module }),
        .name = span_of(&.{ .source = source, .text = item.origin.name }),
        .next = absent,
        .statement = statement,
        .tail = position,
        .twin = twins.*,
    };

    twins.* = position;
    imported.count += 1;

    if (first) |head| {
        imported.entries[imported.entries[head].tail].next = position;
        imported.entries[head].tail = position;
    } else {
        const slot = &imported.heads[imported.slot_of(item.bound)];

        imported.entries[position].collided = slot.*;
        slot.* = position;
    }
}

fn bound_first(imported: *const ImportedNames, name: []const u8) ?u32 {
    assert(name.len > 0);
    assert(!imported.overflowed);

    const source = imported.front.?.source;
    var pending = imported.heads[imported.slot_of(name)];

    for (0..imported.count + 1) |_| {
        if (pending == absent) return null;

        const entry = &imported.entries[pending];
        if (std.mem.eql(u8, entry.bound.text(source), name)) return pending;

        pending = entry.collided;
    }

    unreachable;
}

fn holds(imported: *const ImportedNames, item: *const Item) bool {
    assert(item.bound.len > 0);
    assert(!imported.overflowed);

    const source = imported.front.?.source;
    var pending = imported.twins[imported.slot_of_twins(item)];

    for (0..imported.count + 1) |_| {
        if (pending == absent) return false;

        const entry = &imported.entries[pending];

        pending = entry.twin;

        if (!std.mem.eql(u8, entry.bound.text(source), item.bound)) continue;
        if (!std.mem.eql(u8, entry.module.text(source), item.origin.module)) continue;
        if (std.mem.eql(u8, entry.name.text(source), item.origin.name)) return true;
    }

    unreachable;
}

pub fn origins_of(imported: *const ImportedNames, name: []const u8) Origins {
    const front = imported.front.?;

    assert(front.language == .python);
    assert(name.len > 0);

    if (imported.overflowed) return .{ .scanned = .of(front, name) };

    return .{
        .indexed = .{
            .imported = imported,
            .pending = imported.bound_first(name) orelse absent,
        },
    };
}

fn slot_of(imported: *const ImportedNames, name: []const u8) u32 {
    assert(imported.slot_count <= imported.heads.len);
    assert(name.len > 0);

    return std.hash.Fnv1a_32.hash(name) % imported.slot_count;
}

fn slot_of_twins(imported: *const ImportedNames, item: *const Item) u32 {
    assert(imported.slot_count <= imported.twins.len);
    assert(item.bound.len > 0);
    assert(item.origin.module.len > 0);

    var hash: std.hash.Fnv1a_32 = .init();

    for ([_][]const u8{ item.bound, item.origin.module, item.origin.name }) |part| {
        hash.update(part);
        hash.update(part_separator);
    }

    const slot = hash.final() % imported.slot_count;

    assert(slot < imported.twins.len);

    return slot;
}

fn span_of(options: *const struct { source: []const u8, text: []const u8 }) Span {
    assert(options.text.len <= options.source.len);

    if (options.text.len == 0) return .empty;

    const offset = @intFromPtr(options.text.ptr) - @intFromPtr(options.source.ptr);

    assert(offset + options.text.len <= options.source.len);

    return .{ .length = @intCast(options.text.len), .offset = @intCast(offset) };
}
