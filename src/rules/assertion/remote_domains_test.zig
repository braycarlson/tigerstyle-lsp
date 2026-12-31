const std = @import("std");
const assert = std.debug.assert;
const testing = @import("../testing.zig");
const assert_parameters = @import("assert_parameters.zig");
const Imports = @import("../../linter.zig").Imports;

const Source = struct {
    data: []const u8,
    name: []const u8,
};

const imported_code = "pub const Code = enum(u32) { _ };\n";

const imported_queue = "const Code = @import(\"code.zig\").Code;\n\n" ++
    "const Slot = struct {\n    code: Code,\n};\n\n" ++
    "var slot: Slot = undefined;\n\n" ++
    "pub fn post(code: Code) bool {\n    if (!enqueue(code)) return false;\n\n" ++
    "    return true;\n}\n\n" ++
    "fn enqueue(code: Code) bool {\n    slot.code = code;\n\n    return true;\n}\n";

const imported_fake_loop = "const Code = @import(\"code.zig\").Code;\n\n" ++
    "const Event = struct {\n    code: Code,\n};\n\n" ++
    "var queue: Event = undefined;\n\n" ++
    "pub fn post(code: Code) bool {\n    queue = .{ .code = code };\n\n    return true;\n}\n";

const imported_native_loop = "const Code = @import(\"code.zig\").Code;\n" ++
    "const queue = @import(\"queue.zig\");\n\n" ++
    "pub fn post(code: Code) bool {\n    return queue.post(code);\n}\n";

const imported_platform = "pub const backend = if (options.fake)\n    @import(\"fake.zig\")\n" ++
    "else switch (target.os) {\n    .linux => @import(\"native.zig\"),\n" ++
    "    else => @compileError(\"unsupported\"),\n};\n";

const imported_posting = "const Code = @import(\"code.zig\").Code;\n" ++
    "const platform = @import(\"platform.zig\");\n\n" ++
    "const backend = platform.backend.loop;\n\n" ++
    "pub fn post(code: Code) bool {\n    return backend.post(code);\n}\n";

const imported_wire = "pub const Writer = struct {\n    buffer: [8]u8,\n\n" ++
    "    pub fn put_u32(writer: *Writer, value: u32) void {\n" ++
    "        writer.put_raw(u32, value);\n    }\n\n" ++
    "    pub fn put_narrow(writer: *Writer, value: u32) void {\n" ++
    "        assert(value < 10);\n\n        writer.put_raw(u32, value);\n    }\n\n" ++
    "    fn put_raw(writer: *Writer, comptime T: type, value: T) void {\n" ++
    "        std.mem.writeInt(T, writer.buffer[0..@sizeOf(T)], value, .little);\n    }\n};\n";

const imported_writing = "const wire = @import(\"wire.zig\");\n\n" ++
    "const Writer = wire.Writer;\n\n" ++
    "pub fn put(writer: *Writer, value: u32) void {\n    writer.put_u32(value);\n}\n\n" ++
    "pub fn narrow(writer: *Writer, value: u32) void {\n    writer.put_narrow(value);\n}\n";

const imported_native = "pub const loop = @import(\"native_loop.zig\");\n";
const imported_fake = "pub const loop = @import(\"fake_loop.zig\");\n";

const imported_system = "pub const LRESULT = isize;\n" ++
    "pub extern \"user32\" fn PostMessageW(message: u32, wparam: usize) " ++
    "callconv(.winapi) LRESULT;\n\n" ++
    "pub fn deliver(slot: u64) bool {\n    if (slot >= 4) return false;\n\n" ++
    "    const index: u32 = @intCast(slot);\n\n    return index < 4;\n}\n\n" ++
    "const Count = struct {\n    total: u32,\n\n" ++
    "    fn checked(held: Count) bool {\n        assert(held.total > 0);\n\n" ++
    "        return held.total == 1;\n    }\n};\n\nvar count: Count = undefined;\n\n" ++
    "pub fn store(total: u32) void {\n    count.total = total;\n}\n";

const imported_calling = "const system = @import(\"system.zig\");\n\n" ++
    "pub fn post(message: u32, wparam: usize) isize {\n" ++
    "    return system.PostMessageW(message, wparam);\n}\n\n" ++
    "pub fn deliver(wparam: u64) bool {\n    return system.deliver(wparam);\n}\n\n" ++
    "pub fn store(total: u32) void {\n    system.store(total);\n}\n";

const imported_timers = "const TimerTable = @This();\n\n" ++
    "ids: [4]u32,\ncolor: u32,\n\n" ++
    "pub fn stop(table: *TimerTable, id: u32) bool {\n" ++
    "    for (table.ids) |held| {\n        if (held == id) return true;\n    }\n\n" ++
    "    return false;\n}\n\n" ++
    "pub fn recolor(table: *TimerTable, color: u32) void {\n    table.color = color;\n}\n\n" ++
    "pub fn checked(table: *const TimerTable) bool {\n    assert(table.color > 0);\n\n" ++
    "    return table.color == 1;\n}\n";

const imported_owning = "const TimerTable = @import(\"timers.zig\");\n\n" ++
    "const Owner = @This();\n\n" ++
    "inner: Inner,\ntimers: TimerTable,\n\n" ++
    "const Inner = struct {\n    timers: TimerTable,\n};\n\n" ++
    "pub fn stop(owner: *Owner, id: u32) bool {\n    return owner.timers.stop(id);\n}\n\n" ++
    "pub fn stop_inner(owner: *Owner, id: u32) bool {\n" ++
    "    return owner.inner.timers.stop(id);\n}\n\n" ++
    "pub fn stop_held(inner: *Inner, id: u32) bool {\n    return inner.timers.stop(id);\n}\n\n" ++
    "pub fn recolor(owner: *Owner, color: u32) void {\n    owner.timers.recolor(color);\n}\n";

const imported_ledger = "const Ledger = @This();\n\nids: [4]u32,\n\n" ++
    "pub fn stop(ledger: *Ledger, id: u32) bool {\n" ++
    "    for (ledger.ids) |held| {\n        if (held == id) return true;\n    }\n\n" ++
    "    return false;\n}\n\n" ++
    "pub fn find(ledger: *const Ledger, id: u32) bool {\n" ++
    "    for (ledger.ids) |held| {\n        if (held == id) return true;\n    }\n\n" ++
    "    return false;\n}\n";

const imported_settling = "const Ledger = @import(\"ledger.zig\");\n\n" ++
    "const Owner = @This();\n\nledger: Ledger,\n\n" ++
    "pub fn stop(owner: *Owner, id: u32) bool {\n" ++
    "    const stopped = owner.ledger.stop(id);\n\n" ++
    "    assert(!owner.ledger.find(id));\n\n    return stopped;\n}\n\n" ++
    "pub fn find(owner: *Owner, slot: u32) bool {\n" ++
    "    const found = owner.ledger.find(slot);\n\n" ++
    "    assert(owner.ledger.find(slot));\n\n    return found;\n}\n";

const imported_path = "pub fn PathType(comptime flavor: u8) type {\n    return struct {\n" ++
    "        pub fn is_separator(byte: u8) bool {\n" ++
    "            if (byte == '/') return true;\n\n" ++
    "            return flavor == 1 and byte == '\\\\';\n        }\n    };\n}\n";

const imported_matching = "const path = @import(\"path.zig\");\n\n" ++
    "const separators = path.PathType(0);\n\n" ++
    "pub fn matches(byte: u8) bool {\n    return separators.is_separator(byte);\n}\n";

const imported_buffer = "const Buffer = @This();\n\nbytes: [16]u8,\nlength: u32,\n\n" ++
    "pub fn push_byte(buffer: *Buffer, byte: u8) error{Overflow}!void {\n" ++
    "    if (buffer.length == buffer.bytes.len) return error.Overflow;\n\n" ++
    "    buffer.bytes[buffer.length] = byte;\n    buffer.length += 1;\n}\n\n" ++
    "pub fn push_word(buffer: *Buffer, word: u32) void {\n    buffer.length = word;\n}\n";

const imported_pushing = "const Buffer = @import(\"buffer.zig\");\n\n" ++
    "const Stream = struct {\n    out: *Buffer,\n};\n\n" ++
    "pub fn pushed(stream: *Stream, byte: u8) error{Overflow}!void {\n" ++
    "    try stream.out.push_byte(byte);\n}\n\n" ++
    "pub fn worded(stream: *Stream, word: u32) void {\n    stream.out.push_word(word);\n}\n";

const imported_lines = "pub const Lines = struct {\n    count: u32,\n\n" ++
    "    pub const Point = struct {\n        line: u32,\n        character: u32,\n    };\n\n" ++
    "    pub const Range = struct {\n        start: Point,\n        end: Point,\n    };\n\n" ++
    "    pub fn offset_of(lines: *const Lines, point: Point) ?u32 {\n" ++
    "        if (point.line >= lines.count) return null;\n\n" ++
    "        return lines.start_of(point.line) + point.character;\n    }\n};\n";

const imported_document = "const Lines = @import(\"lines.zig\").Lines;\n" ++
    "const Point = Lines.Point;\nconst Range = Lines.Range;\n\n" ++
    "const Document = struct {\n    lines: Lines,\n\n" ++
    "    pub fn offset_in(document: *const Document, point: Point) ?u32 {\n" ++
    "        return document.lines.offset_of(point);\n    }\n\n" ++
    "    pub fn start_in(document: *const Document, range: Range) ?u32 {\n" ++
    "        return document.offset_in(range.start);\n    }\n};\n";

const imported_set = "const Set = @This();\n\nbits: u128,\n\n" ++
    "pub fn is_empty(set: Set) bool {\n    return set.bits == 0;\n}\n\n" ++
    "pub fn first(set: Set) u32 {\n    assert(set.bits != 0);\n\n" ++
    "    return @ctz(set.bits);\n}\n\n" ++
    "pub fn intersect_with(set: Set, other: Set) Set {\n" ++
    "    const result: Set = .{ .bits = set.bits & other.bits };\n\n" ++
    "    assert(result.bits <= other.bits);\n\n    return result;\n}\n\n" ++
    "pub fn narrow_with(set: Set, other: Set) Set {\n" ++
    "    const result: Set = .{ .bits = set.bits & other.bits };\n\n" ++
    "    assert(other.bits != 0);\n\n    return result;\n}\n\n" ++
    "pub fn loop_with(set: Set, other: Set) Set {\n" ++
    "    const result: Set = .{ .bits = set.bits & other.bits };\n\n" ++
    "    while (result.bits == 0) {\n        assert(other.bits != 0);\n    }\n\n" ++
    "    return result;\n}\n";

const imported_slots = "const Set = @This();\n\nbits: u128,\n\n" ++
    "pub fn computed(set: Set, slot: u32) ?u32 {\n    if (slot >= 4) return null;\n\n" ++
    "    const result: u32 = @popCount(set.bits) + slot;\n\n" ++
    "    assert(result >= slot);\n\n    return result;\n}\n\n" ++
    "pub fn contracted(set: Set, slot: u32) ?u32 {\n    if (slot >= 4) return null;\n\n" ++
    "    const result: u32 = @popCount(set.bits) + slot;\n\n" ++
    "    assert(slot != 2);\n\n    return result;\n}\n";

const imported_slotting = "const Set = @import(\"set.zig\");\n\n" ++
    "pub fn slotted(set: Set, slot: u32) ?u32 {\n" ++
    "    assert(set.bits > 0);\n\n    return set.computed(slot);\n}\n\n" ++
    "pub fn contracted(set: Set, slot: u32) ?u32 {\n" ++
    "    assert(set.bits > 0);\n\n    return set.contracted(slot);\n}\n";

const imported_looping = "const Set = @import(\"set.zig\");\n\n" ++
    "pub fn looped(set: Set, other: Set) Set {\n" ++
    "    assert(other.bits > 0);\n\n    return other.loop_with(set);\n}\n";

const imported_namespace = "pub const Options = struct {\n    flags: u32,\n};\n\n" ++
    "pub fn open(path: []const u8, options: Options) u32 {\n" ++
    "    assert(path.len > 0);\n\n    return options.flags;\n}\n";

const imported_aliasing = "const ns = @import(\"ns.zig\");\n\n" ++
    "pub fn aliased(path: []const u8) u32 {\n    const w = ns;\n\n" ++
    "    return w.open(path, .{ .flags = 1 });\n}\n";

const imported_entries = "const Set = @import(\"set.zig\");\n\n" ++
    "const Entry = struct {\n    codes: Set,\n};\n\n" ++
    "pub fn dead(entries: []const Entry, index: u32, enabled: Set) Set {\n" ++
    "    assert(index < entries.len);\n\n" ++
    "    const entry: Entry = entries[index];\n\n" ++
    "    return entry.codes.intersect_with(enabled);\n}\n";

const imported_intersecting = "const Set = @import(\"set.zig\");\n\n" ++
    "pub fn intersected(set: Set, other: Set) Set {\n" ++
    "    assert(other.bits > 0);\n\n    return other.intersect_with(set);\n}\n\n" ++
    "pub fn narrowed(set: Set, other: Set) Set {\n" ++
    "    assert(other.bits > 0);\n\n    return other.narrow_with(set);\n}\n";

const imported_receiving = "const Set = @import(\"set.zig\");\n\n" ++
    "pub fn emptied(set: Set) bool {\n    return set.is_empty();\n}\n\n" ++
    "pub fn leading(set: Set) u32 {\n    return set.first();\n}\n";

const imported_array = "pub fn ArrayType(comptime T: type) type {\n    return struct {\n" ++
    "        items: [4]T,\n\n        const Array = @This();\n\n" ++
    "        pub fn get(array: *const Array, index: u32) T {\n" ++
    "            assert(index < 4);\n\n            return array.items[index];\n        }\n" ++
    "    };\n}\n";

const imported_pair = "pub fn PairType(comptime K: type, comptime V: type) type {\n" ++
    "    return struct {\n        keys: [4]K,\n        values: [4]V,\n\n" ++
    "        const Pair = @This();\n\n" ++
    "        pub fn key(pair: *const Pair, index: u32) K {\n" ++
    "            assert(index < 4);\n\n            return pair.keys[index];\n        }\n\n" ++
    "        pub fn value(pair: *const Pair, index: u32) V {\n" ++
    "            assert(index < 4);\n\n            return pair.values[index];\n        }\n" ++
    "    };\n}\n";

const imported_gathering = "const ArrayType = @import(\"array.zig\").ArrayType;\n" ++
    "const Set = @import(\"set.zig\");\n\n" ++
    "entries: ArrayType(Entry),\n\n" ++
    "const Regions = @This();\n\n" ++
    "const Entry = struct {\n    codes: Set,\n};\n\n" ++
    "fn ListType(comptime T: type) type {\n    return struct {\n        items: [4]T,\n\n" ++
    "        const List = @This();\n\n" ++
    "        pub fn get(list: *const List, index: u32) T {\n" ++
    "            assert(index < 4);\n\n            return list.items[index];\n        }\n" ++
    "    };\n}\n\n" ++
    "pub fn dead(regions: *const Regions, index: u32, enabled: Set) Set {\n" ++
    "    assert(index < 4);\n\n    const entry = regions.entries.get(index);\n\n" ++
    "    return entry.codes.intersect_with(enabled);\n}\n\n" ++
    "pub fn masked(entries: *const ArrayType(Entry), index: u32, enabled: Set) Set {\n" ++
    "    assert(index < 4);\n\n    const entry = entries.get(index);\n\n" ++
    "    return entry.codes.intersect_with(enabled);\n}\n\n" ++
    "pub fn listed(entries: *const ListType(Entry), index: u32, enabled: Set) Set {\n" ++
    "    assert(index < 4);\n\n    const entry = entries.get(index);\n\n" ++
    "    return entry.codes.intersect_with(enabled);\n}\n";

const imported_pairing = "const PairType = @import(\"pair.zig\").PairType;\n" ++
    "const Set = @import(\"set.zig\");\n\n" ++
    "const Entry = struct {\n    codes: Set,\n};\n\n" ++
    "const Strict = struct {\n    codes: Narrow,\n};\n\n" ++
    "const Narrow = struct {\n    bits: u128,\n\n" ++
    "    pub fn intersect_with(narrow: Narrow, other: Set) Set {\n" ++
    "        assert(narrow.bits != 0);\n        assert(other.bits != 0);\n\n" ++
    "        return other;\n    }\n};\n\n" ++
    "pub fn valued(pairs: *const PairType(Strict, Entry), index: u32, enabled: Set) Set {\n" ++
    "    assert(index < 4);\n\n    const entry = pairs.value(index);\n\n" ++
    "    return entry.codes.intersect_with(enabled);\n}\n\n" ++
    "pub fn keyed(pairs: *const PairType(Strict, Entry), index: u32, enabled: Set) Set {\n" ++
    "    assert(index < 4);\n\n    const strict = pairs.key(index);\n\n" ++
    "    return strict.codes.intersect_with(enabled);\n}\n";

const imported_judging = "const Set = struct {\n    bits: u64,\n\n" ++
    "    pub fn intersect_with(set: Set, other: Set) Set {\n" ++
    "        return .{ .bits = set.bits & other.bits };\n    }\n};\n\n" ++
    "fn ListType(comptime T: type) type {\n    return struct {\n        items: [4]T,\n\n" ++
    "        const List = @This();\n\n" ++
    "        pub fn get(list: *const List, index: u32) T {\n" ++
    "            assert(index < 4);\n\n            return list.items[index];\n        }\n" ++
    "    };\n}\n\n" ++
    "const Entry = struct {\n    codes: Set,\n};\n\n" ++
    "pub fn masked(entries: *const ListType(Entry), index: u32, enabled: Set) Set {\n" ++
    "    assert(index < 4);\n\n    const entry = entries.get(index);\n\n" ++
    "    return entry.codes.intersect_with(enabled);\n}\n\n" ++
    "pub fn annotated(entries: *const ListType(Entry), index: u32, enabled: Set) Set {\n" ++
    "    assert(index < 4);\n\n    const entry: Entry = entries.get(index);\n\n" ++
    "    return entry.codes.intersect_with(enabled);\n}\n";

const imported_counting = "const ArrayType = @import(\"array.zig\").ArrayType;\n\n" ++
    "const Counter = struct {\n    total: u32,\n\n" ++
    "    fn matches(counter: *const Counter, value: u32, limit: u32) bool {\n" ++
    "        assert(limit > 0);\n\n        return counter.total == value;\n    }\n\n" ++
    "    fn narrow(counter: *const Counter, value: u32, limit: u32) bool {\n" ++
    "        assert(limit > 0);\n        assert(value < limit);\n\n" ++
    "        return counter.total == value;\n    }\n};\n\n" ++
    "const Registry = struct {\n    entries: ArrayType(Counter),\n};\n\n" ++
    "pub fn accepted(registry: *const Registry, value: u32, limit: u32) bool {\n" ++
    "    assert(limit > 0);\n\n    const entry = registry.entries.get(0);\n\n" ++
    "    return entry.matches(value, limit);\n}\n\n" ++
    "pub fn refused(registry: *const Registry, value: u32, limit: u32) bool {\n" ++
    "    assert(limit > 0);\n\n    const entry = registry.entries.get(0);\n\n" ++
    "    return entry.narrow(value, limit);\n}\n";

const imported_flags = "pub const Flags = packed struct(u16) {\n" ++
    "    shift: bool,\n    control: bool,\n    count: u6,\n    rest: u8,\n\n" ++
    "    pub fn int(self: Flags) u16 {\n        return @bitCast(self);\n    }\n\n" ++
    "    pub fn empty(self: Flags) bool {\n        return self.int() == 0;\n    }\n\n" ++
    "    pub fn equal(self: Flags, other: Flags) bool {\n" ++
    "        return self.int() == other.int();\n    }\n\n" ++
    "    pub fn grown(self: Flags) u8 {\n" ++
    "        return @as(u8, self.count) + self.rest;\n    }\n};\n";

const flags_callers = "pub fn cleared(flags: Flags) bool {\n    return flags.empty();\n}\n\n" ++
    "pub fn same(flags: Flags, other: Flags) bool {\n    return flags.equal(other);\n}\n\n" ++
    "pub fn larger(flags: Flags) u8 {\n    return flags.grown();\n}\n";

const imported_kinds = "const Kind = enum(u2) { a, b, c };\n" ++
    "const Sign = enum(u1) { positive, negative };\n\n" ++
    "pub const Tagged = packed struct(u8) {\n    kind: Kind,\n    rest: u6,\n\n" ++
    "    pub fn int(self: Tagged) u8 {\n        return @bitCast(self);\n    }\n\n" ++
    "    pub fn from_int(bits: u8) Tagged {\n        return @bitCast(bits);\n    }\n};\n\n" ++
    "pub const Signed = packed struct(u8) {\n    sign: Sign,\n    rest: u7,\n\n" ++
    "    pub fn from_int(bits: u8) Signed {\n        return @bitCast(bits);\n    }\n};\n";

const kinds_callers = "pub fn tagged(value: u8) Tagged {\n" ++
    "    return Tagged.from_int(value);\n}\n\n" ++
    "pub fn signed(value: u8) Signed {\n    return Signed.from_int(value);\n}\n\n" ++
    "pub fn raw(tag: Tagged) u8 {\n    return tag.int();\n}\n";

const imported_color = "const Color = @This();\n\n" ++
    "r: u8,\ng: u8,\nb: u8,\nwide: u32,\n\n" ++
    "pub const Size = extern struct {\n    width: u32,\n    height: u32,\n};\n\n" ++
    "pub fn red(self: Color) Color {\n" ++
    "    return .{ .r = self.r, .g = 0, .b = 0, .wide = 0 };\n}\n\n" ++
    "pub fn widened(self: Color) u32 {\n    return @as(u32, self.wide) + 1;\n}\n\n" ++
    "pub fn shrunk(size: Size, padding: u32) Size {\n    assert(padding > 0);\n\n" ++
    "    return .{ .width = size.width -| padding, .height = 0 };\n}\n\n" ++
    "pub fn bounded(size: Size) bool {\n    assert(size.width <= 4096);\n\n" ++
    "    return size.height > 0;\n}\n";

const color_callers = "pub fn reddened(color: Color) Color {\n    return color.red();\n}\n\n" ++
    "pub fn grown(color: Color) u32 {\n    return color.widened();\n}\n\n";

const imported_box = "pub const Box = struct {\n    x: u32,\n    width: u32,\n\n" ++
    "    pub fn copied(area: Box) Box {\n        var box = area;\n        // cleared\n" ++
    "        box.width = 0;\n\n" ++
    "        return box;\n    }\n\n" ++
    "    pub fn summed(area: Box) u32 {\n        const box = area;\n\n" ++
    "        return box.x + box.width;\n    }\n};\n";

const box_callers = "pub fn emptied(area: Box) Box {\n    return area.copied();\n}\n\n" ++
    "pub fn total(area: Box) u32 {\n    return area.summed();\n}\n";

const imported_keys = "pub const Keys = struct {\n    count: u32,\n\n" ++
    "    pub fn handled(keys: *const Keys, code: u32, _: u32) bool {\n" ++
    "        return code == keys.count;\n    }\n};\n";

const imported_search = "pub const Table = struct {\n    values: [4]u32,\n};\n\n" ++
    "pub fn index_in(table: *const Table, wanted: u32) u32 {\n" ++
    "    for (table.values, 0..) |value, index| {\n" ++
    "        if (value == wanted) return @intCast(index);\n    }\n\n    unreachable;\n}\n\n" ++
    "pub fn next_power(start: u16) u32 {\n    var value: u32 = 1;\n\n    while (true) {\n" ++
    "        if (value >= start) return value;\n\n        value *= 2;\n    }\n\n" ++
    "    unreachable;\n}\n\npub fn drained(limit: u32) u32 {\n    var total: u32 = 0;\n\n" ++
    "    while (true) {\n        if (total == limit) break;\n\n        total +%= 1;\n    }\n\n" ++
    "    unreachable;\n}\n\npub fn width_of(mode: u2) u8 {\n    return switch (mode) {\n" ++
    "        0 => 1,\n        1 => 2,\n        2 => 4,\n        3 => unreachable,\n    };\n}\n";

const search_callers = "pub fn index_forwarded(table: *const Table, wanted: u32) u32 {\n" ++
    "    return index_in(table, wanted);\n}\n\npub fn power_forwarded(start: u16) u32 {\n" ++
    "    return next_power(start);\n}\n\npub fn drained_forwarded(limit: u32) u32 {\n" ++
    "    return drained(limit);\n}\n\npub fn width_forwarded(mode: u2) u8 {\n" ++
    "    return width_of(mode);\n}\n";

const search_main = "const search = @import(\"search.zig\");\n" ++
    "const Table = @import(\"search.zig\").Table;\n\n" ++
    "pub fn index_forwarded(table: *const Table, wanted: u32) u32 {\n" ++
    "    return search.index_in(table, wanted);\n}\n\n" ++
    "pub fn power_forwarded(start: u16) u32 {\n    return search.next_power(start);\n}\n\n" ++
    "pub fn drained_forwarded(limit: u32) u32 {\n    return search.drained(limit);\n}\n\n" ++
    "pub fn width_forwarded(mode: u2) u8 {\n    return search.width_of(mode);\n}\n";

const search_shapes = "const Mod = struct {\n    mode: u2,\n    op: u3,\n};\n\n" ++
    "pub fn index_of(values: []const u32, wanted: u32) u32 {\n" ++
    "    for (values, 0..) |value, index| {\n" ++
    "        if (value == wanted) return @intCast(index);\n    }\n\n    unreachable;\n}\n\n" ++
    "pub fn position_of(values: []const u32, wanted: u32) usize {\n" ++
    "    return for (values, 0..) |value, index| {\n        if (value == wanted) break index;\n" ++
    "    } else unreachable;\n}\n\npub fn next_power(start: u16) u32 {\n" ++
    "    var value: u32 = 1;\n\n    while (true) {\n        if (value >= start) return value;\n" ++
    "\n        value *= 2;\n    }\n\n    unreachable;\n}\n\npub fn drained(limit: u32) u32 {\n" ++
    "    var total: u32 = 0;\n\n    while (true) {\n        if (total == limit) break;\n\n" ++
    "        total +%= 1;\n    }\n\n    unreachable;\n}\n\npub fn width_of(mode: u2) u8 {\n" ++
    "    return switch (mode) {\n        0 => 1,\n        1 => 2,\n        2 => 4,\n" ++
    "        3 => unreachable,\n    };\n}\n\npub fn mod_width(modrm: Mod) u8 {\n" ++
    "    return switch (modrm.mode) {\n        0 => 1,\n        1 => 2,\n        2 => 4,\n" ++
    "        3 => unreachable,\n    };\n}\n";

const prong_shapes = "pub const Action = union(enum) {\n    csi: u32,\n    esc: u32,\n" ++
    "    text: u32,\n};\n\nfn first() !u32 {\n    return 1;\n}\n\n" ++
    "pub fn caught(mode: u8) u32 {\n    return switch (mode) {\n" ++
    "        0 => first() catch unreachable,\n        else => 1,\n    };\n}\n\n" ++
    "pub fn chosen(mode: u8, ready: bool) u32 {\n    return switch (mode) {\n" ++
    "        0 => if (ready) 1 else unreachable,\n        else => 2,\n    };\n}\n\n" ++
    "pub fn named(comptime mode: u8) u32 {\n    return switch (mode) {\n        0 => 1,\n" ++
    "        else => comptime unreachable,\n    };\n}\n\nfn kind_of(mode: u8) u8 {\n" ++
    "    return if (mode > 7) 1 else 0;\n}\n\npub fn kind_name(mode: u8) u8 {\n" ++
    "    return switch (kind_of(mode)) {\n        0 => 'a',\n        1 => 'b',\n" ++
    "        else => unreachable,\n    };\n}\n\npub fn sequence(action: Action) u32 {\n" ++
    "    switch (action) {\n        .csi, .esc => {\n            return switch (action) {\n" ++
    "                .csi => 1,\n                .esc => 2,\n" ++
    "                else => unreachable,\n            };\n        },\n" ++
    "        .text => return 3,\n    }\n}\n";

const prong_callers = "const shapes = @import(\"shapes.zig\");\n" ++
    "const Action = @import(\"shapes.zig\").Action;\n\n" ++
    "pub fn caught_forwarded(mode: u8) u32 {\n    return shapes.caught(mode);\n}\n\n" ++
    "pub fn chosen_forwarded(mode: u8, ready: bool) u32 {\n" ++
    "    return shapes.chosen(mode, ready);\n}\n\n" ++
    "pub fn named_forwarded(comptime mode: u8) u32 {\n    return shapes.named(mode);\n}\n\n" ++
    "pub fn kind_forwarded(mode: u8) u8 {\n    return shapes.kind_name(mode);\n}\n\n" ++
    "pub fn sequence_forwarded(action: Action) u32 {\n    return shapes.sequence(action);\n}\n";

const field_shapes = "pub const Format = struct {\n    kind: u8,\n    arch: u8,\n};\n\n" ++
    "pub fn pretty(f: Format) u8 {\n    return switch (f.kind) {\n        0 => 'a',\n" ++
    "        else => switch (f.arch) {\n            0 => 'b',\n" ++
    "            else => unreachable,\n        },\n    };\n}\n";

const field_callers = "const fields = @import(\"fields.zig\");\n" ++
    "const Format = @import(\"fields.zig\").Format;\n\n" ++
    "pub fn pretty_forwarded(f: Format) u8 {\n    return fields.pretty(f);\n}\n";

const exit_shapes = "pub const Slot = enum {\n    empty,\n    full,\n};\n\n" ++
    "pub const Table = struct {\n    states: [8]Slot,\n    keys: [8]u64,\n    values: [8]u32,\n" ++
    "};\n\npub const Pair = struct {\n    kind: u32,\n    size: u32,\n};\n\n" ++
    "pub const Action = union(enum) {\n    csi: u32,\n    esc: u32,\n    text: u32,\n};\n\n" ++
    "pub fn probe(table: *const Table, key: u64) ?u32 {\n" ++
    "    var position: usize = @intCast(key & 7);\n\n    for (0..table.states.len) |_| {\n" ++
    "        switch (table.states[position]) {\n            .empty => return null,\n" ++
    "            .full => if (table.keys[position] == key) return table.values[position],\n" ++
    "        }\n\n        position = (position + 1) & 7;\n    }\n\n    unreachable;\n}\n\n" ++
    "pub fn least(bits: u32, wide: bool) u32 {\n    if (bits == 64 and wide) return 8;\n\n" ++
    "    const sizes = [_]u32{ 8, 16, 32, 64 };\n\n    for (sizes) |size| {\n" ++
    "        if (size >= bits) return size;\n    } else unreachable;\n}\n\n" ++
    "pub fn lookup(wanted: u32, table: *const [4]u32) usize {\n" ++
    "    for (table, 0..) |entry, index| {\n        if (entry != wanted) continue;\n\n" ++
    "        return index;\n    }\n\n    unreachable;\n}\n\n" ++
    "pub fn width_after(mode: u32) u32 {\n    switch (mode) {\n        0, 1 => {},\n" ++
    "        else => return 0,\n    }\n\n    return switch (mode) {\n        0 => 4,\n" ++
    "        1 => 8,\n        else => unreachable,\n    };\n}\n\n" ++
    "pub fn width_partial(mode: u32) u32 {\n    switch (mode) {\n        0, 1, 2 => {},\n" ++
    "        else => return 0,\n    }\n\n    return switch (mode) {\n        0 => 4,\n" ++
    "        1 => 8,\n        else => unreachable,\n    };\n}\n\n" ++
    "pub fn size_after(pair: Pair) u32 {\n    if (pair.kind == 0) return 0;\n\n" ++
    "    return switch (pair.size) {\n        4 => 1,\n        8 => 2,\n" ++
    "        else => unreachable,\n    };\n}\n\npub fn sequence_partial(action: Action) u32 {\n" ++
    "    switch (action) {\n        .csi, .esc, .text => {\n" ++
    "            return switch (action) {\n                .csi => 1,\n" ++
    "                .esc => 2,\n                else => unreachable,\n            };\n" ++
    "        },\n    }\n}\n\npub const Remap = struct {\n    from: [4]u32,\n    to: [4]u32,\n\n" ++
    "    pub fn holds(remap: *const Remap, mods: u32) bool {\n" ++
    "        for (remap.from) |from| {\n            if (from == mods) return true;\n        }\n" ++
    "\n        return false;\n    }\n};\n\n" ++
    "pub fn remapped(remap: *const Remap, mods: u32) u32 {\n" ++
    "    if (!remap.holds(mods)) return mods;\n\n    for (remap.from, remap.to) |from, to| {\n" ++
    "        if (from == mods) return to;\n    }\n\n    unreachable;\n}\n\n" ++
    "pub fn width_checked(mode: u32) u32 {\n    if (!mode_valid(mode)) return 0;\n\n" ++
    "    return switch (mode) {\n        0 => 4,\n        1 => 8,\n" ++
    "        else => unreachable,\n    };\n}\n\nfn mode_valid(mode: u32) bool {\n" ++
    "    return mode < 2;\n}\n";

const exit_callers = "const exits = @import(\"exits.zig\");\n" ++
    "const Action = @import(\"exits.zig\").Action;\nconst Pair = @import(\"exits.zig\").Pair;\n" ++
    "const Remap = @import(\"exits.zig\").Remap;\nconst Table = @import(\"exits.zig\").Table;\n" ++
    "\npub fn probe_forwarded(table: *const Table, key: u64) ?u32 {\n" ++
    "    return exits.probe(table, key);\n}\n\n" ++
    "pub fn least_forwarded(bits: u32, wide: bool) u32 {\n    return exits.least(bits, wide);\n" ++
    "}\n\npub fn lookup_forwarded(wanted: u32, table: *const [4]u32) usize {\n" ++
    "    return exits.lookup(wanted, table);\n}\n\npub fn width_forwarded(mode: u32) u32 {\n" ++
    "    return exits.width_after(mode);\n}\n\npub fn partial_forwarded(mode: u32) u32 {\n" ++
    "    return exits.width_partial(mode);\n}\n\npub fn size_forwarded(pair: Pair) u32 {\n" ++
    "    return exits.size_after(pair);\n}\n\npub fn sequence_forwarded(action: Action) u32 {\n" ++
    "    return exits.sequence_partial(action);\n}\n\n" ++
    "pub fn remapped_forwarded(remap: *const Remap, mods: u32) u32 {\n" ++
    "    return exits.remapped(remap, mods);\n}\n\npub fn checked_forwarded(mode: u32) u32 {\n" ++
    "    return exits.width_checked(mode);\n}\n";

const forced_shapes = "pub const Index = enum(u32) {\n    _,\n\n" ++
    "    pub fn unwrap(index: Index) union(enum) { ref: bool, target: bool } {\n" ++
    "        if (@" ++ "intFromEnum(index) >> 31 == 0) return .{ .ref = true };\n" ++
    "        return .{ .target = false };\n    }\n\n    pub fn to_ref(index: Index) bool {\n" ++
    "        return index.unwrap().ref;\n    }\n\n    pub fn is_ref(index: Index) bool {\n" ++
    "        return switch (index.unwrap()) {\n            .ref => true,\n" ++
    "            .target => false,\n        };\n    }\n};\n\npub const Mask = enum(u32) {\n" ++
    "    _,\n\n    pub const Unwrapped = union(enum) {\n        element: bool,\n" ++
    "        value: bool,\n    };\n\n    pub fn unwrap(mask: Mask) Unwrapped {\n" ++
    "        if (@" ++ "intFromEnum(mask) >> 31 == 0) return .{ .element = true };\n" ++
    "        return .{ .value = false };\n    }\n\n    pub fn element_of(mask: Mask) bool {\n" ++
    "        return mask.unwrap().element;\n    }\n};\n\npub const Bare = enum(u32) {\n    _,\n" ++
    "\n    pub const Payload = union {\n        small: bool,\n        large: bool,\n    };\n\n" ++
    "    pub fn payload(bare: Bare) Payload {\n" ++
    "        if (@" ++ "intFromEnum(bare) < 8) return .{ .small = true };\n" ++
    "        return .{ .large = true };\n    }\n\n    pub fn small_of(bare: Bare) bool {\n" ++
    "        return bare.payload().small;\n    }\n};\n\npub const Raw = enum(u32) {\n    _,\n\n" ++
    "    pub const Bits = extern union {\n        whole: u32,\n        half: u16,\n    };\n\n" ++
    "    pub fn bits(raw: Raw) Bits {\n" ++
    "        if (@" ++ "intFromEnum(raw) == 0) return .{ .whole = 0 };\n" ++
    "        return .{ .whole = 1 };\n    }\n\n    pub fn half_of(raw: Raw) u16 {\n" ++
    "        return raw.bits().half;\n    }\n};\n\npub const Single = enum(u32) {\n    _,\n\n" ++
    "    pub fn wrap(single: Single) union(enum) { only: bool } {\n" ++
    "        return .{ .only = @" ++ "intFromEnum(single) == 0 };\n    }\n\n" ++
    "    pub fn only_of(single: Single) bool {\n        return single.wrap().only;\n    }\n};\n" ++
    "\npub const Halves = struct {\n    low: bool,\n    high: bool,\n};\n\n" ++
    "pub const Word = enum(u32) {\n    _,\n\n    pub fn split(word: Word) Halves {\n" ++
    "        const raw = @" ++ "intFromEnum(word);\n\n" ++
    "        return .{ .low = raw & 1 == 1, .high = raw >> 16 == 0 };\n    }\n\n" ++
    "    pub fn low_of(word: Word) bool {\n        return word.split().low;\n    }\n};\n\n" ++
    "pub fn pick(index: Index) union(enum) { near: bool, far: bool } {\n" ++
    "    if (@" ++ "intFromEnum(index) < 16) return .{ .near = true };\n" ++
    "    return .{ .far = true };\n}\n\npub fn near_of(index: Index) bool {\n" ++
    "    return pick(index).near;\n}\n";

const forced_callers = "const shapes = @import(\"shapes.zig\");\n" ++
    "const Bare = @import(\"shapes.zig\").Bare;\nconst Index = @import(\"shapes.zig\").Index;\n" ++
    "const Mask = @import(\"shapes.zig\").Mask;\nconst Raw = @import(\"shapes.zig\").Raw;\n" ++
    "const Single = @import(\"shapes.zig\").Single;\n" ++
    "const Word = @import(\"shapes.zig\").Word;\n\npub fn ref_forwarded(index: Index) bool {\n" ++
    "    return index.to_ref();\n}\n\npub fn is_ref_forwarded(index: Index) bool {\n" ++
    "    return index.is_ref();\n}\n\npub fn element_forwarded(mask: Mask) bool {\n" ++
    "    return mask.element_of();\n}\n\npub fn small_forwarded(bare: Bare) bool {\n" ++
    "    return bare.small_of();\n}\n\npub fn half_forwarded(raw: Raw) u16 {\n" ++
    "    return raw.half_of();\n}\n\npub fn only_forwarded(single: Single) bool {\n" ++
    "    return single.only_of();\n}\n\npub fn low_forwarded(word: Word) bool {\n" ++
    "    return word.low_of();\n}\n\npub fn near_forwarded(index: Index) bool {\n" ++
    "    return shapes.near_of(index);\n}\n\npub fn ref_direct(index: Index) bool {\n" ++
    "    return index.unwrap().ref;\n}\n\npub fn near_direct(index: Index) bool {\n" ++
    "    return shapes.pick(index).near;\n}\n";

const wrapper_shapes = "const std = @import(\"std\");\n\npub fn as_added(x: u32) u32 {\n" ++
    "    return @as(u32, x) + 1;\n}\n\npub fn as_divisor(a: u64, b: u32) u64 {\n" ++
    "    return a / @as(u64, b);\n}\n\npub fn truncated_added(x: u32) u8 {\n" ++
    "    return @as(u8, @truncate(x)) + 1;\n}\n\npub fn as_bound_added(x: u32) u32 {\n" ++
    "    const y: u32 = @as(u32, x);\n\n    return y + 1;\n}\n\n" ++
    "pub fn splatted(x: u32) @Vector(2, u32) {\n    const one: @Vector(2, u32) = @splat(1);\n\n" ++
    "    return @as(@Vector(2, u32), @splat(x)) + one;\n}\n\n" ++
    "pub fn cast_compared(x: u32) bool {\n    return @as(i32, @bitCast(x)) < 0;\n}\n\n" ++
    "pub fn cast_bound(x: u32) i32 {\n    const y: i32 = @bitCast(x);\n\n    return y;\n}\n\n" ++
    "pub fn truncated_returned(x: u32) u8 {\n    return @truncate(x);\n}\n\n" ++
    "pub fn remainder(x: u32) u32 {\n    return @rem(x, 8);\n}\n\n" ++
    "pub fn floored(x: u32) u32 {\n    return @divFloor(x, 4);\n}\n\n" ++
    "pub fn halved(x: u32) u32 {\n    return x / 2;\n}\n\n" ++
    "pub fn spread(x: u32) @Vector(2, u32) {\n    return @splat(x);\n}\n\n" ++
    "pub fn accumulated(total: u32, x: u32) u32 {\n    var sum = total;\n\n    sum += x;\n\n" ++
    "    return sum;\n}\n\npub fn guarded_increment(max: u32) u32 {\n" ++
    "    if (max == std.math.maxInt(u32)) return 0;\n\n    return max + 1;\n}\n\n" ++
    "pub fn dividend(x: u32, y: u32) u32 {\n    return x / y;\n}\n\n" ++
    "pub fn modulus(x: u32) u32 {\n    return x % 8;\n}\n\n" ++
    "pub fn truncated_divisor(a: u64, b: u32) u64 {\n    return a / @as(u8, @truncate(b));\n}\n" ++
    "\npub fn divided_into(total: u32, x: u32) u32 {\n    var quotient = total;\n\n" ++
    "    quotient /= x;\n\n    return quotient;\n}\n\npub fn modded(x: u32) u32 {\n" ++
    "    return @mod(x, 4);\n}\n\npub fn widened_scaled(x: u32) u64 {\n" ++
    "    return @as(u64, x) * 1000;\n}\n\npub fn widened_lowered(x: u32) u64 {\n" ++
    "    return @as(u64, x) - 1;\n}\n\npub fn guarded_cast(x: u64) u32 {\n" ++
    "    if (x > std.math.maxInt(u32)) return 0;\n\n    return @intCast(x);\n}\n\n" ++
    "pub fn bare_cast(x: u64) u32 {\n    return @intCast(x);\n}\n\n" ++
    "pub fn widened_chain(op: u4) u8 {\n    return @as(u8, op) * 8 + 1;\n}\n\n" ++
    "pub fn widened_overflow(op: u4) u8 {\n    return @as(u8, op) * 16 + 16;\n}\n";

const wrapper_callers = "const shapes = @import(\"shapes.zig\");\n\n" ++
    "pub fn as_added_forwarded(x: u32) u32 {\n    return shapes.as_added(x);\n}\n\n" ++
    "pub fn as_divisor_forwarded(a: u64, b: u32) u64 {\n    return shapes.as_divisor(a, b);\n" ++
    "}\n\npub fn truncated_added_forwarded(x: u32) u8 {\n" ++
    "    return shapes.truncated_added(x);\n}\n\n" ++
    "pub fn as_bound_added_forwarded(x: u32) u32 {\n    return shapes.as_bound_added(x);\n}\n\n" ++
    "pub fn splatted_forwarded(x: u32) @Vector(2, u32) {\n    return shapes.splatted(x);\n}\n\n" ++
    "pub fn cast_compared_forwarded(x: u32) bool {\n    return shapes.cast_compared(x);\n}\n\n" ++
    "pub fn cast_bound_forwarded(x: u32) i32 {\n    return shapes.cast_bound(x);\n}\n\n" ++
    "pub fn truncated_returned_forwarded(x: u32) u8 {\n" ++
    "    return shapes.truncated_returned(x);\n}\n\npub fn remainder_forwarded(x: u32) u32 {\n" ++
    "    return shapes.remainder(x);\n}\n\npub fn floored_forwarded(x: u32) u32 {\n" ++
    "    return shapes.floored(x);\n}\n\npub fn halved_forwarded(x: u32) u32 {\n" ++
    "    return shapes.halved(x);\n}\n\npub fn spread_forwarded(x: u32) @Vector(2, u32) {\n" ++
    "    return shapes.spread(x);\n}\n\n" ++
    "pub fn accumulated_forwarded(total: u32, x: u32) u32 {\n" ++
    "    return shapes.accumulated(total, x);\n}\n\n" ++
    "pub fn guarded_increment_forwarded(max: u32) u32 {\n" ++
    "    return shapes.guarded_increment(max);\n}\n\n" ++
    "pub fn dividend_forwarded(x: u32, y: u32) u32 {\n    return shapes.dividend(x, y);\n}\n\n" ++
    "pub fn modulus_forwarded(x: u32) u32 {\n    return shapes.modulus(x);\n}\n\n" ++
    "pub fn truncated_divisor_forwarded(a: u64, b: u32) u64 {\n" ++
    "    return shapes.truncated_divisor(a, b);\n}\n\n" ++
    "pub fn divided_into_forwarded(total: u32, x: u32) u32 {\n" ++
    "    return shapes.divided_into(total, x);\n}\n\npub fn modded_forwarded(x: u32) u32 {\n" ++
    "    return shapes.modded(x);\n}\n\npub fn widened_scaled_forwarded(x: u32) u64 {\n" ++
    "    return shapes.widened_scaled(x);\n}\n\n" ++
    "pub fn widened_lowered_forwarded(x: u32) u64 {\n    return shapes.widened_lowered(x);\n}\n" ++
    "\npub fn guarded_cast_forwarded(x: u64) u32 {\n    return shapes.guarded_cast(x);\n}\n\n" ++
    "pub fn bare_cast_forwarded(x: u64) u32 {\n    return shapes.bare_cast(x);\n}\n\n" ++
    "pub fn widened_chain_forwarded(op: u4) u8 {\n    return shapes.widened_chain(op);\n}\n\n" ++
    "pub fn widened_overflow_forwarded(op: u4) u8 {\n    return shapes.widened_overflow(op);\n" ++
    "}\n";

const loop_shapes = "const table = [_]u8{ 1, 2, 3, 4 };\n\n" ++
    "pub fn ranged(low: u32, high: u32) u32 {\n    if (low > high) return 0;\n\n" ++
    "    var sum: u32 = 0;\n\n    for (low..high + 1) |index| {\n" ++
    "        sum +%= @intCast(index);\n    }\n\n    return sum;\n}\n\n" ++
    "pub fn ranged_guarded(low: u32, high: u32) u32 {\n    if (low > high) return 0;\n\n" ++
    "    var sum: u32 = 0;\n\n    for (low..high) |index| {\n        sum +%= @intCast(index);\n" ++
    "    }\n\n    return sum;\n}\n\npub fn ranged_widened(low: u8, high: u8) u32 {\n" ++
    "    if (low > high) return 0;\n\n    var sum: u32 = 0;\n\n" ++
    "    for (@as(usize, low)..@as(usize, high) + 1) |index| {\n" ++
    "        sum +%= @intCast(index);\n    }\n\n    return sum;\n}\n\n" ++
    "pub fn ranged_open(low: u32, high: u32) u32 {\n    var sum: u32 = 0;\n\n" ++
    "    for (low..high) |index| {\n        sum +%= @intCast(index);\n    }\n\n" ++
    "    return sum;\n}\n\npub fn counted_while(n: u32) u32 {\n    var sum: u32 = 0;\n" ++
    "    var index: u32 = 0;\n\n    while (index < n) : (index += 1) {\n" ++
    "        sum +%= table[index];\n    }\n\n    return sum;\n}\n\n" ++
    "pub fn counted_guarded(n: u32) u32 {\n    if (n > table.len) return 0;\n\n" ++
    "    var sum: u32 = 0;\n    var index: u32 = 0;\n\n    while (index < n) : (index += 1) {\n" ++
    "        sum +%= table[index];\n    }\n\n    return sum;\n}\n\n" ++
    "pub fn sliced(n: usize) []const u8 {\n    return table[0..n];\n}\n\n" ++
    "pub fn sliced_added(n: usize) []const u8 {\n    return table[0 .. n + 1];\n}\n\n" ++
    "pub fn counted_braceless(n: u32) u32 {\n    var sum: u32 = 0;\n" ++
    "    for (0..n) |index| sum +%= table[index];\n    return sum;\n}\n\n" ++
    "pub fn ranged_braceless(low: u32, high: u32) u32 {\n    var sum: u32 = 0;\n" ++
    "    for (low..high) |_| sum +%= 1;\n    return sum;\n}\n";

const loop_callers = "const loops = @import(\"loops.zig\");\n\n" ++
    "pub fn ranged_forwarded(low: u32, high: u32) u32 {\n    return loops.ranged(low, high);\n" ++
    "}\n\npub fn ranged_guarded_forwarded(low: u32, high: u32) u32 {\n" ++
    "    return loops.ranged_guarded(low, high);\n}\n\n" ++
    "pub fn ranged_widened_forwarded(low: u8, high: u8) u32 {\n" ++
    "    return loops.ranged_widened(low, high);\n}\n\n" ++
    "pub fn ranged_open_forwarded(low: u32, high: u32) u32 {\n" ++
    "    return loops.ranged_open(low, high);\n}\n\n" ++
    "pub fn counted_while_forwarded(n: u32) u32 {\n    return loops.counted_while(n);\n}\n\n" ++
    "pub fn counted_guarded_forwarded(n: u32) u32 {\n    return loops.counted_guarded(n);\n}\n" ++
    "\npub fn sliced_forwarded(n: usize) []const u8 {\n    return loops.sliced(n);\n}\n\n" ++
    "pub fn sliced_added_forwarded(n: usize) []const u8 {\n    return loops.sliced_added(n);\n" ++
    "}\n\npub fn counted_braceless_forwarded(n: u32) u32 {\n" ++
    "    return loops.counted_braceless(n);\n}\n\n" ++
    "pub fn ranged_braceless_forwarded(low: u32, high: u32) u32 {\n" ++
    "    return loops.ranged_braceless(low, high);\n}\n";

const dividend_shapes = "const table = [_]u32{ 1, 2, 3, 4 };\n\npub fn halved(x: u32) u32 {\n" ++
    "    return x / 2;\n}\n\npub fn quotient_indexed(x: u32) u32 {\n    const word = x / 2;\n" ++
    "    return table[word];\n}\n\npub fn remainder_indexed(x: u32) u32 {\n" ++
    "    return table[x % 4];\n}\n\npub fn quotient_narrowed(x: u32) u8 {\n" ++
    "    return @intCast(x / 2);\n}\n\npub fn divided_narrowed(seconds: u32) u8 {\n" ++
    "    return @intCast(@divTrunc(seconds, 3600));\n}\n\n" ++
    "pub fn divided_compared(seconds: u32) bool {\n    return @divTrunc(seconds, 3600) < 12;\n" ++
    "}\n\npub fn remainder_compared(x: u32) bool {\n    return x % 7 == 0;\n}\n\n" ++
    "pub fn quotient_added(x: u32) u32 {\n    return x / 2 + 1;\n}\n\n" ++
    "pub fn quotient_stored(x: u32) u32 {\n    const half = x / 2;\n    return half;\n}\n\n" ++
    "pub fn remainder_narrowed(x: u32) u3 {\n    return @intCast(x % 8);\n}\n\n" ++
    "pub fn rem_narrowed(x: u32) u3 {\n    const bit: u3 = @intCast(@rem(x, 8));\n" ++
    "    return bit;\n}\n\npub fn widened_narrowed(x: u8) u32 {\n    return @intCast(x);\n}\n\n" ++
    "pub fn remainder_shifted(x: u32) u3 {\n    return @intCast(x % 8 + 1);\n}\n\n" ++
    "pub fn digits(x: u32) u32 {\n    var rest = x;\n    rest = rest / 10;\n" ++
    "    return rest % 10;\n}\n\npub const Day = struct { secs: u17 };\n\n" ++
    "pub fn minutes(day: Day) u6 {\n    return @intCast(@divTrunc(@mod(day.secs, 3600), 60));\n" ++
    "}\n\npub fn halved_grouped(x: u32) u32 {\n    return (x / 2);\n}\n\n" ++
    "pub fn packed_byte(out: *[4]u8, op: u4) void {\n    out[2] = @as(u8, op) * 8 + 1;\n}\n\n" ++
    "pub fn widened_word(x: u32) usize {\n    return @as(usize, x) + 1;\n}\n\n" ++
    "pub fn narrowed_word(pos: u64) usize {\n    return @intCast(pos);\n}\n\n" ++
    "pub fn word_halved(x: usize) usize {\n    return @intCast(x / 2);\n}\n\n" ++
    "pub const Limits = struct { limit: ?u32 };\n\n" ++
    "pub fn captured_indexed(bytes: []const u8, options: Limits) u8 {\n" ++
    "    if (options.limit) |limit| return bytes[limit];\n    return 0;\n}\n";

const dividend_callers = "const dividends = @import(\"dividends.zig\");\n\n" ++
    "pub fn halved_forwarded(x: u32) u32 {\n    return dividends.halved(x);\n}\n\n" ++
    "pub fn quotient_indexed_forwarded(x: u32) u32 {\n" ++
    "    return dividends.quotient_indexed(x);\n}\n\n" ++
    "pub fn remainder_indexed_forwarded(x: u32) u32 {\n" ++
    "    return dividends.remainder_indexed(x);\n}\n\n" ++
    "pub fn quotient_narrowed_forwarded(x: u32) u8 {\n" ++
    "    return dividends.quotient_narrowed(x);\n}\n\n" ++
    "pub fn divided_narrowed_forwarded(seconds: u32) u8 {\n" ++
    "    return dividends.divided_narrowed(seconds);\n}\n\n" ++
    "pub fn divided_compared_forwarded(seconds: u32) bool {\n" ++
    "    return dividends.divided_compared(seconds);\n}\n\n" ++
    "pub fn remainder_compared_forwarded(x: u32) bool {\n" ++
    "    return dividends.remainder_compared(x);\n}\n\n" ++
    "pub fn quotient_added_forwarded(x: u32) u32 {\n    return dividends.quotient_added(x);\n" ++
    "}\n\npub fn quotient_stored_forwarded(x: u32) u32 {\n" ++
    "    return dividends.quotient_stored(x);\n}\n\n" ++
    "pub fn remainder_narrowed_forwarded(x: u32) u3 {\n" ++
    "    return dividends.remainder_narrowed(x);\n}\n\n" ++
    "pub fn rem_narrowed_forwarded(x: u32) u3 {\n    return dividends.rem_narrowed(x);\n}\n\n" ++
    "pub fn widened_narrowed_forwarded(x: u8) u32 {\n" ++
    "    return dividends.widened_narrowed(x);\n}\n\n" ++
    "pub fn remainder_shifted_forwarded(x: u32) u3 {\n" ++
    "    return dividends.remainder_shifted(x);\n}\n\npub fn digits_forwarded(x: u32) u32 {\n" ++
    "    return dividends.digits(x);\n}\n\npub fn minutes_forwarded(day: dividends.Day) u6 {\n" ++
    "    return dividends.minutes(day);\n}\n\npub fn halved_grouped_forwarded(x: u32) u32 {\n" ++
    "    return dividends.halved_grouped(x);\n}\n\n" ++
    "pub fn packed_byte_forwarded(out: *[4]u8, op: u4) void {\n" ++
    "    return dividends.packed_byte(out, op);\n}\n\n" ++
    "pub fn widened_word_forwarded(x: u32) usize {\n    return dividends.widened_word(x);\n}\n" ++
    "\npub fn narrowed_word_forwarded(pos: u64) usize {\n" ++
    "    return dividends.narrowed_word(pos);\n}\n\n" ++
    "pub fn word_halved_forwarded(x: usize) usize {\n    return dividends.word_halved(x);\n}\n" ++
    "\npub fn captured_indexed_forwarded(bytes: []const u8, options: dividends.Limits) u8 {\n" ++
    "    return dividends.captured_indexed(bytes, options);\n}\n";

fn imported_findings(files: []const Source, main: []const u8) !testing.Findings {
    assert(files.len > 0);
    assert(main.len > 0);

    return nested_findings(files, &.{ .data = main, .name = "main.zig" });
}

fn nested_findings(files: []const Source, main: *const Source) !testing.Findings {
    assert(files.len > 0);
    assert(main.data.len > 0);
    assert(main.name.len > 0);

    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{ .iterate = false });
    defer temporary.cleanup();

    for (files) |file| {
        if (std.Io.Dir.path.dirname(file.name)) |directory| {
            try temporary.dir.createDirPath(io, directory);
        }

        try temporary.dir.writeFile(io, .{ .sub_path = file.name, .data = file.data });
    }

    if (std.Io.Dir.path.dirname(main.name)) |directory| {
        try temporary.dir.createDirPath(io, directory);
    }

    try temporary.dir.writeFile(io, .{ .sub_path = main.name, .data = main.data });

    const path = try std.Io.Dir.path.join(gpa, &.{
        std.testing.TmpDir.parent_dir_path,
        &temporary.sub_path,
        main.name,
    });

    defer gpa.free(path);

    var imports: Imports = undefined;

    try imports.init(gpa, io, &Imports.test_capacity);
    defer imports.deinit(gpa);

    const imported: testing.Imported = .{ .imports = &imports, .path = path };

    return testing.analyze_imported(assert_parameters, main.data, &imported);
}

test "a code forwarded through a comptime chosen import reaches functions that accept it" {
    const files = [_]Source{
        .{ .data = imported_code, .name = "code.zig" },
        .{ .data = imported_fake, .name = "fake.zig" },
        .{ .data = imported_fake_loop, .name = "fake_loop.zig" },
        .{ .data = imported_native, .name = "native.zig" },
        .{ .data = imported_native_loop, .name = "native_loop.zig" },
        .{ .data = imported_platform, .name = "platform.zig" },
        .{ .data = imported_queue, .name = "queue.zig" },
    };

    var findings = try imported_findings(&files, imported_posting);
    defer findings.deinit();

    if (findings.count() != 0) findings.print();

    try std.testing.expectEqual(@as(u32, 0), findings.count());
}

test "a method reached through a typed receiver is judged by its own contract" {
    const files = [_]Source{.{ .data = imported_wire, .name = "wire.zig" }};
    var findings = try imported_findings(&files, imported_writing);
    defer findings.deinit();

    if (findings.count() != 1) findings.print();

    const narrowed = std.mem.find(u8, imported_writing, "pub fn narrow").?;

    try std.testing.expectEqual(@as(u32, 1), findings.count());
    try std.testing.expect(std.mem.find(u8, findings.message(0), "assert value at") != null);
    try std.testing.expect(findings.span(0).offset > narrowed);
}

test "a method reached through a chain of fields is judged by its own contract" {
    const files = [_]Source{.{ .data = imported_timers, .name = "timers.zig" }};
    var findings = try imported_findings(&files, imported_owning);
    defer findings.deinit();

    if (findings.count() != 1) findings.print();

    const recolored = std.mem.find(u8, imported_owning, "pub fn recolor").?;

    try std.testing.expectEqual(@as(u32, 1), findings.count());
    try std.testing.expect(std.mem.find(u8, findings.message(0), "assert color at") != null);
    try std.testing.expect(findings.span(0).offset > recolored);

    var unresolved = try testing.analyze(assert_parameters, .zig, imported_owning);
    defer unresolved.deinit();

    try std.testing.expectEqual(@as(u32, 4), unresolved.count());
}

test "an assertion on a receiver a mutating method changed is a postcondition" {
    const files = [_]Source{.{ .data = imported_ledger, .name = "ledger.zig" }};
    var findings = try imported_findings(&files, imported_settling);
    defer findings.deinit();

    if (findings.count() != 1) findings.print();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
    try std.testing.expect(std.mem.find(u8, findings.message(0), "assert slot at") != null);

    var unresolved = try testing.analyze(assert_parameters, .zig, imported_settling);
    defer unresolved.deinit();

    try std.testing.expectEqual(@as(u32, 2), unresolved.count());
}

test "an extern call and a guarded cast accept every value but a remote scalar store does not" {
    const files = [_]Source{.{ .data = imported_system, .name = "system.zig" }};
    var findings = try imported_findings(&files, imported_calling);
    defer findings.deinit();

    if (findings.count() != 1) findings.print();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
    try std.testing.expect(std.mem.find(u8, findings.message(0), "assert total at") != null);
}

test "a forward into another file is reported without an import reader" {
    var findings = try testing.analyze(assert_parameters, .zig, imported_calling);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 3), findings.count());
}

test "a forward through a decl literal call is refused rather than resolved" {
    const source = "const Kind = enum(u8) {\n    a,\n    _,\n\n" ++
        "    pub fn of(value: u8) Kind {\n        return @" ++
        "enumFromInt(value);\n    }\n};\n\n" ++
        "fn pick(value: u8) Kind {\n    return .of(value);\n}\n";

    var findings = try testing.analyze(assert_parameters, .zig, source);
    defer findings.deinit();

    if (findings.count() != 2) findings.print();

    const picked = std.mem.find(u8, source, "fn pick").?;

    try std.testing.expectEqual(@as(u32, 2), findings.count());
    try std.testing.expect(std.mem.find(u8, findings.message(1), "assert value at") != null);
    try std.testing.expect(findings.span(1).offset > picked);
}

test "a method of the struct a type function returns is judged by its own uses" {
    const files = [_]Source{.{ .data = imported_path, .name = "path.zig" }};
    var findings = try imported_findings(&files, imported_matching);
    defer findings.deinit();

    if (findings.count() != 0) findings.print();

    try std.testing.expectEqual(@as(u32, 0), findings.count());

    var unresolved = try testing.analyze(assert_parameters, .zig, imported_matching);
    defer unresolved.deinit();

    try std.testing.expectEqual(@as(u32, 1), unresolved.count());
}

test "a byte stored in a remote buffer is accepted but a wider integer is not" {
    const files = [_]Source{.{ .data = imported_buffer, .name = "buffer.zig" }};
    var findings = try imported_findings(&files, imported_pushing);
    defer findings.deinit();

    if (findings.count() != 1) findings.print();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
    try std.testing.expect(std.mem.find(u8, findings.message(0), "assert word at") != null);
}

test "a remote callee that guards a struct parameter handles every value" {
    const files = [_]Source{.{ .data = imported_lines, .name = "lines.zig" }};
    var findings = try imported_findings(&files, imported_document);
    defer findings.deinit();

    if (findings.count() != 0) findings.print();

    try std.testing.expectEqual(@as(u32, 0), findings.count());

    var unresolved = try testing.analyze(assert_parameters, .zig, imported_document);
    defer unresolved.deinit();

    try std.testing.expectEqual(@as(u32, 2), unresolved.count());
}

test "a struct parameter that receives its own method is judged by that method" {
    const files = [_]Source{.{ .data = imported_set, .name = "set.zig" }};
    var findings = try imported_findings(&files, imported_receiving);
    defer findings.deinit();

    if (findings.count() != 1) findings.print();

    const leading = std.mem.find(u8, imported_receiving, "pub fn leading").?;

    try std.testing.expectEqual(@as(u32, 1), findings.count());
    try std.testing.expect(findings.span(0).offset > leading);

    var unresolved = try testing.analyze(assert_parameters, .zig, imported_receiving);
    defer unresolved.deinit();

    try std.testing.expectEqual(@as(u32, 2), unresolved.count());
}

test "a remote assertion that reads a value the callee computed is a postcondition" {
    const files = [_]Source{.{ .data = imported_set, .name = "set.zig" }};
    var findings = try imported_findings(&files, imported_intersecting);
    defer findings.deinit();

    if (findings.count() != 1) findings.print();

    const narrowed = std.mem.find(u8, imported_intersecting, "pub fn narrowed").?;

    try std.testing.expectEqual(@as(u32, 1), findings.count());
    try std.testing.expect(std.mem.find(u8, findings.message(0), "assert set at") != null);
    try std.testing.expect(findings.span(0).offset > narrowed);
}

test "a remote assertion that reads a quoted name the callee computed is a postcondition" {
    const caller = "const remote = @import(\"remote.zig\");\n\n" ++
        "pub fn run(size: u32) void {\n    remote.held(size);\n}\n";

    const computed = [_][2][]const u8{
        .{ "half", "half" },
        .{ "half", "@\"half\"" },
        .{ "@\"half\"", "half" },
        .{ "@\"half\"", "@\"half\"" },
        .{ "@\"half of it\"", "@\"half of it\"" },
    };

    for (computed) |names| {
        var buffer: [128]u8 = undefined;

        const callee = try std.mem.print(
            &buffer,
            "pub fn held(size: u32) void {{\n    const {s} = size / 2;\n\n" ++
                "    assert(size > {s});\n}}\n",
            .{ names[0], names[1] },
        );

        const files = [_]Source{.{ .data = callee, .name = "remote.zig" }};
        var findings = try imported_findings(&files, caller);
        defer findings.deinit();

        if (findings.count() != 0) findings.print();

        try std.testing.expectEqual(0, findings.count());
    }

    const constant = "const @\"half\" = 2;\n\npub fn held(size: u32) void {\n" ++
        "    assert(size > @\"half\");\n}\n";

    const files = [_]Source{.{ .data = constant, .name = "remote.zig" }};
    var findings = try imported_findings(&files, caller);
    defer findings.deinit();

    if (findings.count() != 1) findings.print();

    try std.testing.expectEqual(1, findings.count());
    try std.testing.expect(std.mem.find(u8, findings.message(0), "assert size at") != null);
}

test "a record return over a wider integer field refuses locally and in an imported file" {
    const file_struct_set = "const Set = @This();\n\nbits: u64,\n\n" ++
        "pub fn intersect_with(set: Set, other: Set) Set {\n" ++
        "    return .{ .bits = set.bits & other.bits };\n}\n\n" ++
        "pub fn limited(set: Set) bool {\n    assert(set.bits < 1 << 60);\n\n" ++
        "    return set.bits != 0;\n}\n";

    const named_struct_set = "pub const Set = struct {\n    bits: u64,\n\n" ++
        "    pub fn intersect_with(set: Set, other: Set) Set {\n" ++
        "        return .{ .bits = set.bits & other.bits };\n    }\n\n" ++
        "    pub fn limited(set: Set) bool {\n        assert(set.bits < 1 << 60);\n\n" ++
        "        return set.bits != 0;\n    }\n};\n";

    const imported_caller = "const Set = @import(\"set.zig\");\n\n" ++
        "pub fn narrowed(base: Set, enabled: Set) Set {\n    assert(base.bits > 0);\n\n" ++
        "    return base.intersect_with(enabled);\n}\n";

    const imported_named_caller = "const Set = @import(\"set.zig\").Set;\n\n" ++
        "pub fn narrowed(base: Set, enabled: Set) Set {\n    assert(base.bits > 0);\n\n" ++
        "    return base.intersect_with(enabled);\n}\n";

    const local_source = "const Set = struct {\n    bits: u64,\n\n" ++
        "    pub fn intersect_with(set: Set, other: Set) Set {\n" ++
        "        return .{ .bits = set.bits & other.bits };\n    }\n\n" ++
        "    pub fn limited(set: Set) bool {\n        assert(set.bits < 1 << 60);\n\n" ++
        "        return set.bits != 0;\n    }\n};\n\n" ++
        "pub fn narrowed(base: Set, enabled: Set) Set {\n    assert(base.bits > 0);\n\n" ++
        "    return base.intersect_with(enabled);\n}\n";

    const local_file_source = "const Set = @This();\n\nbits: u64,\n\n" ++
        "pub fn intersect_with(set: Set, other: Set) Set {\n" ++
        "    return .{ .bits = set.bits & other.bits };\n}\n\n" ++
        "pub fn limited(set: Set) bool {\n    assert(set.bits < 1 << 60);\n\n" ++
        "    return set.bits != 0;\n}\n\n" ++
        "pub fn narrowed(base: Set, enabled: Set) Set {\n    assert(base.bits > 0);\n\n" ++
        "    return base.intersect_with(enabled);\n}\n";

    const file_sources = [_]Source{.{ .data = file_struct_set, .name = "set.zig" }};
    var remote_file = try imported_findings(&file_sources, imported_caller);
    defer remote_file.deinit();

    const named_sources = [_]Source{.{ .data = named_struct_set, .name = "set.zig" }};
    var remote_named = try imported_findings(&named_sources, imported_named_caller);
    defer remote_named.deinit();

    var local_named = try testing.analyze(assert_parameters, .zig, local_source);
    defer local_named.deinit();

    var local_file = try testing.analyze(assert_parameters, .zig, local_file_source);
    defer local_file.deinit();

    try std.testing.expectEqual(@as(u32, 1), remote_file.count());
    try std.testing.expect(std.mem.find(u8, remote_file.message(0), "assert enabled at") != null);
    try std.testing.expectEqual(@as(u32, 1), remote_named.count());
    try std.testing.expect(std.mem.find(u8, remote_named.message(0), "assert enabled at") != null);
    try std.testing.expectEqual(@as(u32, 2), local_named.count());
    try std.testing.expect(std.mem.find(u8, local_named.message(1), "assert enabled at") != null);
    try std.testing.expectEqual(@as(u32, 2), local_file.count());
    try std.testing.expect(std.mem.find(u8, local_file.message(1), "assert enabled at") != null);
}

test "a postcondition method call on a scalar struct accepts locally and remotely" {
    const file_struct_set = "const Set = @This();\n\nbits: u128,\n\n" ++
        "pub fn count(set: Set) u32 {\n    return @popCount(set.bits);\n}\n\n" ++
        "pub fn intersect_with(set: Set, other: Set) Set {\n" ++
        "    const result: Set = .{ .bits = set.bits & other.bits };\n\n" ++
        "    assert(result.count() <= set.count());\n" ++
        "    assert(result.count() <= other.count());\n\n    return result;\n}\n";

    const named_struct_set = "const Set = struct {\n    bits: u128,\n\n" ++
        "    pub fn count(set: Set) u32 {\n        return @popCount(set.bits);\n    }\n\n" ++
        "    pub fn intersect_with(set: Set, other: Set) Set {\n" ++
        "        const result: Set = .{ .bits = set.bits & other.bits };\n\n" ++
        "        assert(result.count() <= set.count());\n" ++
        "        assert(result.count() <= other.count());\n\n        return result;\n    }\n};\n";

    var local_file = try testing.analyze(assert_parameters, .zig, file_struct_set);
    defer local_file.deinit();

    var local_named = try testing.analyze(assert_parameters, .zig, named_struct_set);
    defer local_named.deinit();

    try std.testing.expectEqual(@as(u32, 0), local_file.count());
    try std.testing.expectEqual(@as(u32, 0), local_named.count());
}

test "a packed struct of integers and bools is cast and followed locally and remotely" {
    const files = [_]Source{.{ .data = imported_flags, .name = "flags.zig" }};
    const main = "const Flags = @import(\"flags.zig\").Flags;\n\n" ++ flags_callers;
    const local_source = imported_flags ++ "\n" ++ flags_callers;
    var remote = try imported_findings(&files, main);
    defer remote.deinit();

    var local = try testing.analyze(assert_parameters, .zig, local_source);
    defer local.deinit();

    if (remote.count() != 1) remote.print();
    if (local.count() != 2) local.print();

    const remote_larger = std.mem.find(u8, main, "pub fn larger").?;
    const local_grown = std.mem.find(u8, local_source, "pub fn grown").?;
    const local_larger = std.mem.find(u8, local_source, "pub fn larger").?;

    try std.testing.expectEqual(@as(u32, 1), remote.count());
    try std.testing.expect(remote.span(0).offset > remote_larger);
    try std.testing.expectEqual(@as(u32, 2), local.count());
    try std.testing.expect(local.span(0).offset > local_grown);
    try std.testing.expect(local.span(0).offset < local_larger);
    try std.testing.expect(local.span(1).offset > local_larger);
}

test "a cast into a packed struct whose enum field leaves a tag unnamed refuses in both judges" {
    const files = [_]Source{.{ .data = imported_kinds, .name = "kinds.zig" }};
    const local_source = imported_kinds ++ "\n" ++ kinds_callers;
    const main = "const Signed = @import(\"kinds.zig\").Signed;\n" ++
        "const Tagged = @import(\"kinds.zig\").Tagged;\n\n" ++ kinds_callers;

    var remote = try imported_findings(&files, main);
    defer remote.deinit();

    var local = try testing.analyze(assert_parameters, .zig, local_source);
    defer local.deinit();

    if (remote.count() != 1) remote.print();
    if (local.count() != 2) local.print();

    const remote_signed = std.mem.find(u8, main, "pub fn signed").?;

    try std.testing.expectEqual(@as(u32, 1), remote.count());
    try std.testing.expect(std.mem.find(u8, remote.message(0), "assert value at") != null);
    try std.testing.expect(remote.span(0).offset < remote_signed);

    const local_tagged = std.mem.find(u8, local_source, "pub fn from_int(bits: u8) Tagged").?;
    const local_signed = std.mem.find(u8, local_source, "pub const Signed").?;
    const local_callers = std.mem.find(u8, local_source, "pub fn tagged").?;

    try std.testing.expectEqual(@as(u32, 2), local.count());
    try std.testing.expect(local.span(0).offset > local_tagged);
    try std.testing.expect(local.span(0).offset < local_signed);
    try std.testing.expect(std.mem.find(u8, local.message(1), "assert value at") != null);
    try std.testing.expect(local.span(1).offset > local_callers);
}

test "a file struct and an extern struct are judged one field at a time in both judges" {
    const files = [_]Source{.{ .data = imported_color, .name = "color.zig" }};
    const main = "const Color = @import(\"color.zig\");\n\n" ++ color_callers ++
        "pub fn narrowed(size: Color.Size) Color.Size {\n    return Color.shrunk(size, 1);\n}\n";
    const local_source = imported_color ++ "\n" ++ color_callers ++
        "pub fn narrowed(size: Size) Size {\n    return shrunk(size, 1);\n}\n";

    var remote = try imported_findings(&files, main);
    defer remote.deinit();

    var local = try testing.analyze(assert_parameters, .zig, local_source);
    defer local.deinit();

    if (remote.count() != 2) remote.print();
    if (local.count() != 4) local.print();

    const remote_grown = std.mem.find(u8, main, "pub fn grown").?;

    try std.testing.expectEqual(@as(u32, 2), remote.count());
    try std.testing.expect(std.mem.find(u8, remote.message(0), "assert color at") != null);
    try std.testing.expect(remote.span(0).offset > remote_grown);
    try std.testing.expect(std.mem.find(u8, remote.message(1), "assert size at") != null);

    const local_widened = std.mem.find(u8, local_source, "pub fn widened").?;

    try std.testing.expectEqual(@as(u32, 4), local.count());
    try std.testing.expect(local.span(0).offset > local_widened);
    try std.testing.expect(std.mem.find(u8, local.message(1), "assert size at") != null);
    try std.testing.expect(std.mem.find(u8, local.message(2), "assert color at") != null);
    try std.testing.expect(std.mem.find(u8, local.message(3), "assert size at") != null);
}

test "a copy of a struct of integers is followed in both judges" {
    const files = [_]Source{.{ .data = imported_box, .name = "box.zig" }};
    const main = "const Box = @import(\"box.zig\").Box;\n\n" ++ box_callers;
    const local_source = imported_box ++ "\n" ++ box_callers;
    var remote = try imported_findings(&files, main);
    defer remote.deinit();

    var local = try testing.analyze(assert_parameters, .zig, local_source);
    defer local.deinit();

    if (remote.count() != 1) remote.print();
    if (local.count() != 2) local.print();

    const remote_total = std.mem.find(u8, main, "pub fn total").?;

    try std.testing.expectEqual(@as(u32, 1), remote.count());
    try std.testing.expect(std.mem.find(u8, remote.message(0), "assert area at") != null);
    try std.testing.expect(remote.span(0).offset > remote_total);

    const local_summed = std.mem.find(u8, local_source, "pub fn summed").?;
    const local_total = std.mem.find(u8, local_source, "pub fn total").?;

    try std.testing.expectEqual(@as(u32, 2), local.count());
    try std.testing.expect(local.span(0).offset > local_summed);
    try std.testing.expect(local.span(0).offset < local_total);
    try std.testing.expect(local.span(1).offset > local_total);
}

test "a value passed to a parameter the callee discards is accepted in both judges" {
    const files = [_]Source{.{ .data = imported_keys, .name = "keys.zig" }};
    const main = "const Keys = @import(\"keys.zig\").Keys;\n\n" ++
        "pub fn pressed(keys: *const Keys, code: u32, key: u32) bool {\n" ++
        "    return keys.handled(code, key);\n}\n";
    const local_source = "const Widget = struct {\n    count: u32,\n\n" ++
        "    fn next(self: Widget) u32 {\n        return self.count + 1;\n    }\n\n" ++
        "    fn key_event(self: *Widget, keyval: c_uint, _: c_uint, mods: u32) bool {\n" ++
        "        self.count = mods;\n        return keyval == 0;\n    }\n\n" ++
        "    fn key_pressed(keyval: c_uint, keycode: c_uint, mods: u32, self: *Widget) c_int {\n" ++
        "        return @intFromBool(self.key_event(keyval, keycode, mods));\n    }\n};\n";

    var remote = try imported_findings(&files, main);
    defer remote.deinit();

    var local = try testing.analyze(assert_parameters, .zig, local_source);
    defer local.deinit();

    if (remote.count() != 0) remote.print();
    if (local.count() != 3) local.print();

    try std.testing.expectEqual(@as(u32, 0), remote.count());
    try std.testing.expectEqual(@as(u32, 3), local.count());
    try std.testing.expect(std.mem.find(u8, local.message(0), "assert self at entry") != null);
    try std.testing.expect(std.mem.find(u8, local.message(1), "assert mods at entry") != null);
    try std.testing.expect(std.mem.find(u8, local.message(2), "assert mods at entry") != null);
}

test "an unreachable after a search loop or in a switch prong is a precondition" {
    var findings = try testing.analyze(assert_parameters, .zig, search_shapes);
    defer findings.deinit();

    if (findings.count() != 5) findings.print();

    try std.testing.expectEqual(@as(u32, 5), findings.count());

    const searched = "assert values, wanted at entry";

    try std.testing.expect(std.mem.find(u8, findings.message(0), searched) != null);
    try std.testing.expect(std.mem.find(u8, findings.message(1), searched) != null);
    try std.testing.expect(std.mem.find(u8, findings.message(2), "assert limit at entry") != null);
    try std.testing.expect(std.mem.find(u8, findings.message(3), "assert mode at entry") != null);
    try std.testing.expect(std.mem.find(u8, findings.message(4), "assert modrm at entry") != null);
}

test "an unreachable after a loop or in a switch prong is judged alike in both judges" {
    const files = [_]Source{.{ .data = imported_search, .name = "search.zig" }};
    const local_source = imported_search ++ "\n" ++ search_callers;
    var remote = try imported_findings(&files, search_main);
    defer remote.deinit();

    var local = try testing.analyze(assert_parameters, .zig, local_source);
    defer local.deinit();

    if (remote.count() != 3) remote.print();
    if (local.count() != 6) local.print();

    try std.testing.expectEqual(@as(u32, 3), remote.count());
    try std.testing.expectEqual(@as(u32, 6), local.count());

    const expected = [_][]const u8{
        "assert wanted at entry",
        "assert limit at entry",
        "assert mode at entry",
    };

    for (expected, 0..) |text, index| {
        const position: u32 = @intCast(index);

        try std.testing.expect(std.mem.find(u8, remote.message(position), text) != null);
        try std.testing.expect(std.mem.find(u8, local.message(position), text) != null);
        try std.testing.expect(std.mem.find(u8, local.message(position + 3), text) != null);
    }
}

test "an unreachable prong refuses only a value its switch subject names whole" {
    const files = [_]Source{.{ .data = prong_shapes, .name = "shapes.zig" }};
    var remote = try imported_findings(&files, prong_callers);
    defer remote.deinit();

    var local = try testing.analyze(assert_parameters, .zig, prong_shapes);
    defer local.deinit();

    if (remote.count() != 0) remote.print();
    if (local.count() != 0) local.print();

    try std.testing.expectEqual(@as(u32, 0), remote.count());
    try std.testing.expectEqual(@as(u32, 0), local.count());
}

test "a switch on another field inside an arm still refuses its parameter in both judges" {
    const files = [_]Source{.{ .data = field_shapes, .name = "fields.zig" }};
    var remote = try imported_findings(&files, field_callers);
    defer remote.deinit();

    var local = try testing.analyze(assert_parameters, .zig, field_shapes);
    defer local.deinit();

    if (remote.count() != 1) remote.print();
    if (local.count() != 1) local.print();

    try std.testing.expectEqual(@as(u32, 1), remote.count());
    try std.testing.expectEqual(@as(u32, 1), local.count());
    try std.testing.expect(std.mem.find(u8, remote.message(0), "assert f at entry") != null);
    try std.testing.expect(std.mem.find(u8, local.message(0), "assert f at entry") != null);
}

test "an unreachable refuses a value that every exit names and no earlier test narrowed" {
    const files = [_]Source{.{ .data = exit_shapes, .name = "exits.zig" }};
    var remote = try imported_findings(&files, exit_callers);
    defer remote.deinit();

    var local = try testing.analyze(assert_parameters, .zig, exit_shapes);
    defer local.deinit();

    if (remote.count() != 5) remote.print();
    if (local.count() != 5) local.print();

    try std.testing.expectEqual(@as(u32, 5), remote.count());
    try std.testing.expectEqual(@as(u32, 5), local.count());

    const expected = [_][]const u8{
        "assert bits at entry",
        "assert wanted at entry",
        "assert mode at entry",
        "assert pair at entry",
        "assert action at entry",
    };

    for (expected, 0..) |text, index| {
        const position: u32 = @intCast(index);

        try std.testing.expect(std.mem.find(u8, remote.message(position), text) != null);
        try std.testing.expect(std.mem.find(u8, local.message(position), text) != null);
    }
}

test "a union field forced on a call result refuses the value that decides it in both judges" {
    const files = [_]Source{.{ .data = forced_shapes, .name = "shapes.zig" }};
    var remote = try imported_findings(&files, forced_callers);
    defer remote.deinit();

    var local = try testing.analyze(assert_parameters, .zig, forced_shapes);
    defer local.deinit();

    if (remote.count() != 6) remote.print();
    if (local.count() != 4) local.print();

    try std.testing.expectEqual(@as(u32, 6), remote.count());
    try std.testing.expectEqual(@as(u32, 4), local.count());

    const remote_expected = [_][]const u8{
        "assert index at entry",
        "assert mask at entry",
        "assert bare at entry",
        "assert index at entry",
        "assert index at entry",
        "assert index at entry",
    };
    const local_expected = [_][]const u8{
        "assert index at entry",
        "assert mask at entry",
        "assert bare at entry",
        "assert index at entry",
    };

    for (remote_expected, 0..) |text, index| {
        const position: u32 = @intCast(index);

        try std.testing.expect(std.mem.find(u8, remote.message(position), text) != null);
    }

    for (local_expected, 0..) |text, index| {
        const position: u32 = @intCast(index);

        try std.testing.expect(std.mem.find(u8, local.message(position), text) != null);
    }
}

test "arithmetic through a cast wrapper or an operator gets one verdict from both judges" {
    const files = [_]Source{.{ .data = wrapper_shapes, .name = "shapes.zig" }};
    var remote = try imported_findings(&files, wrapper_callers);
    defer remote.deinit();

    var local = try testing.analyze(assert_parameters, .zig, wrapper_shapes);
    defer local.deinit();

    if (remote.count() != 12) remote.print();
    if (local.count() != 12) local.print();

    try std.testing.expectEqual(@as(u32, 12), remote.count());
    try std.testing.expectEqual(@as(u32, 12), local.count());

    const expected = [_][]const u8{
        "does not assert x at entry",
        "does not assert b at entry",
        "does not assert x at entry",
        "does not assert x at entry",
        "does not assert x at entry",
        "does not assert total, x at entry",
        "does not assert y at entry",
        "does not assert b at entry",
        "does not assert x at entry",
        "does not assert x at entry",
        "does not assert x at entry",
        "does not assert op at entry",
    };

    for (expected, 0..) |text, index| {
        const position: u32 = @intCast(index);

        try std.testing.expect(std.mem.find(u8, remote.message(position), text) != null);
        try std.testing.expect(std.mem.find(u8, local.message(position), text) != null);
    }
}

test "a range loop bound or a slice end gets one verdict from both judges" {
    const files = [_]Source{.{ .data = loop_shapes, .name = "loops.zig" }};
    var remote = try imported_findings(&files, loop_callers);
    defer remote.deinit();

    var local = try testing.analyze(assert_parameters, .zig, loop_shapes);
    defer local.deinit();

    if (remote.count() != 7) remote.print();
    if (local.count() != 7) local.print();

    try std.testing.expectEqual(@as(u32, 7), remote.count());
    try std.testing.expectEqual(@as(u32, 7), local.count());

    const expected = [_][]const u8{
        "does not assert high at entry",
        "does not assert low, high at entry",
        "does not assert n at entry",
        "does not assert n at entry",
        "does not assert n at entry",
        "does not assert n at entry",
        "does not assert low, high at entry",
    };

    for (expected, 0..) |text, index| {
        const position: u32 = @intCast(index);

        try std.testing.expect(std.mem.find(u8, remote.message(position), text) != null);
        try std.testing.expect(std.mem.find(u8, local.message(position), text) != null);
    }
}

test "a dividend, a cast, or a grouped operand passes its value on in both judges" {
    const files = [_]Source{.{ .data = dividend_shapes, .name = "dividends.zig" }};
    var remote = try imported_findings(&files, dividend_callers);
    defer remote.deinit();

    var local = try testing.analyze(assert_parameters, .zig, dividend_shapes);
    defer local.deinit();

    if (remote.count() != 8) remote.print();
    if (local.count() != 8) local.print();

    try std.testing.expectEqual(@as(u32, 8), remote.count());
    try std.testing.expectEqual(@as(u32, 8), local.count());

    const expected = [_][]const u8{
        "does not assert x at entry",
        "does not assert x at entry",
        "does not assert x at entry",
        "does not assert seconds at entry",
        "does not assert x at entry",
        "does not assert x at entry",
        "does not assert pos at entry",
        "does not assert bytes, options at entry",
    };

    for (expected, 0..) |text, index| {
        const position: u32 = @intCast(index);

        try std.testing.expect(std.mem.find(u8, remote.message(position), text) != null);
        try std.testing.expect(std.mem.find(u8, local.message(position), text) != null);
    }
}

test "a method reached through a typed local binding is judged by its own uses" {
    const files = [_]Source{.{ .data = imported_set, .name = "set.zig" }};
    var findings = try imported_findings(&files, imported_entries);
    defer findings.deinit();

    if (findings.count() != 0) findings.print();

    try std.testing.expectEqual(@as(u32, 0), findings.count());

    var unresolved = try testing.analyze(assert_parameters, .zig, imported_entries);
    defer unresolved.deinit();

    try std.testing.expectEqual(@as(u32, 1), unresolved.count());
}

test "a binding copied from a typed field takes the type the field declares" {
    const codes = "bits: u64,\n\nconst Codes = @This();\n\n" ++
        "pub fn same(set: Codes, other: Codes) bool {\n" ++
        "    return set.bits == other.bits;\n}\n\n" ++
        "pub fn over(set: Codes, other: Codes) u64 {\n" ++
        "    return other.bits + set.bits;\n}\n";

    const main = "const Codes = @import(\"codes.zig\");\n\nrules: Codes,\n\n" ++
        "const Settings = @This();\n\n" ++
        "pub fn unchanged(settings: *const Settings, codes: Codes) bool {\n" ++
        "    const before = settings.rules;\n\n    return before.same(codes);\n}\n\n" ++
        "pub fn widened(settings: *const Settings, codes: Codes) u64 {\n" ++
        "    const before = settings.rules;\n\n    return before.over(codes);\n}\n";

    const files = [_]Source{.{ .data = codes, .name = "codes.zig" }};
    var findings = try imported_findings(&files, main);
    defer findings.deinit();

    if (findings.count() != 1) findings.print();

    const refusing = std.mem.find(u8, main, "pub fn widened").?;

    try std.testing.expectEqual(@as(u32, 1), findings.count());
    try std.testing.expect(std.mem.find(u8, findings.message(0), "assert codes at") != null);
    try std.testing.expect(findings.span(0).offset > refusing);
}

test "every destructured name in an imported file is an alias of the tuple" {
    const imported_triple = "pub const Triple = struct { u32, u32, u32 };\n\n" ++
        "pub fn middle(triple: Triple) u32 {\n" ++
        "    const first, const second, const third = triple;\n" ++
        "    if (first == third) return 0;\n\n    return second + 1;\n}\n\n" ++
        "pub fn compared(triple: Triple) bool {\n" ++
        "    const first, const second, const third = triple;\n\n" ++
        "    return first == second and second == third;\n}\n";

    const caller = "const triples = @import(\"triple.zig\");\n\n" ++
        "pub fn picked(triple: triples.Triple) u32 {\n    return triples.middle(triple);\n}\n\n" ++
        "pub fn same(triple: triples.Triple) bool {\n    return triples.compared(triple);\n}\n";

    const files = [_]Source{.{ .data = imported_triple, .name = "triple.zig" }};
    var findings = try imported_findings(&files, caller);
    defer findings.deinit();

    if (findings.count() != 1) findings.print();

    const same = std.mem.find(u8, caller, "pub fn same").?;

    try std.testing.expectEqual(@as(u32, 1), findings.count());
    try std.testing.expect(std.mem.find(u8, findings.message(0), "assert triple at") != null);
    try std.testing.expect(findings.span(0).offset < same);
}

test "a destructured name in an imported file is judged by the type its tuple declares" {
    const imported_pairs = "pub const Holder = struct {\n    code: u8,\n    count: u32,\n\n" ++
        "    pub fn checked(holder: Holder) bool {\n        assert(holder.count > 0);\n\n" ++
        "        return holder.count == 1;\n    }\n};\n\n" ++
        "pub const Named = struct { []const u8, u32 };\n\n" ++
        "pub const Coded = struct { u8, u32 };\n\n" ++
        "pub fn stored(pair: Named, holder: *Holder) void {\n" ++
        "    _, const count = pair;\n\n" ++
        "    holder.count = count;\n}\n\n" ++
        "pub fn coded(pair: Coded, holder: *Holder) bool {\n" ++
        "    const code, const size = pair;\n\n" ++
        "    holder.code = code;\n\n    return size > 4;\n}\n\n" ++
        "pub fn scaled(pair: struct { f64, u32 }) f64 {\n" ++
        "    const ratio, const count = pair;\n" ++
        "    if (count == 0) return 0;\n\n    return ratio * 2;\n}\n";

    const caller = "const pairs = @import(\"pairs.zig\");\n\n" ++
        "pub fn kept(named: pairs.Named, holder: *pairs.Holder) void {\n" ++
        "    pairs.stored(named, holder);\n}\n\n" ++
        "pub fn tagged(coded: pairs.Coded, holder: *pairs.Holder) bool {\n" ++
        "    return pairs.coded(coded, holder);\n}\n\n" ++
        "pub fn halved(ratio: struct { f64, u32 }) f64 {\n    return pairs.scaled(ratio);\n}\n";

    const files = [_]Source{.{ .data = imported_pairs, .name = "pairs.zig" }};
    var findings = try imported_findings(&files, caller);
    defer findings.deinit();

    if (findings.count() != 1) findings.print();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
    try std.testing.expect(std.mem.find(u8, findings.message(0), "assert named at") != null);
}

test "an alias placed in a returned record keeps the construction contract remotely" {
    const imported_holder = "pub const Holder = struct {\n    count: u32,\n\n" ++
        "    pub fn checked(holder: Holder) bool {\n        assert(holder.count > 0);\n\n" ++
        "        return holder.count == 1;\n    }\n};\n\n" ++
        "pub fn wrapped(total: u32) Holder {\n" ++
        "    const count = total;\n\n    return .{ .count = count };\n}\n";

    const caller = "const holders = @import(\"holder.zig\");\n\n" ++
        "pub fn made(total: u32) holders.Holder {\n    return holders.wrapped(total);\n}\n";

    const files = [_]Source{.{ .data = imported_holder, .name = "holder.zig" }};
    var findings = try imported_findings(&files, caller);
    defer findings.deinit();

    if (findings.count() != 1) findings.print();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
    try std.testing.expect(std.mem.find(u8, findings.message(0), "assert total at") != null);
}

test "a field read as arithmetic's right operand before a comparison refuses in both judges" {
    const codes = "bits: u64,\n\nconst Codes = @This();\n\n" ++
        "pub fn over(set: Codes, other: Codes) bool {\n" ++
        "    return set.bits + other.bits > 4;\n}\n";

    const caller = "const Codes = @import(\"codes.zig\");\n\n" ++
        "pub fn checked(set: Codes, other: Codes) bool {\n    return set.over(other);\n}\n";

    const files = [_]Source{.{ .data = codes, .name = "codes.zig" }};
    var remote = try imported_findings(&files, caller);
    defer remote.deinit();

    var local = try testing.analyze(assert_parameters, .zig, codes);
    defer local.deinit();

    if (remote.count() != 1) remote.print();
    if (local.count() != 1) local.print();

    try std.testing.expectEqual(@as(u32, 1), remote.count());
    try std.testing.expect(std.mem.find(u8, remote.message(0), "assert set, other at") != null);
    try std.testing.expectEqual(@as(u32, 1), local.count());
    try std.testing.expect(std.mem.find(u8, local.message(0), "assert set, other at") != null);
}

test "a function called through a namespace binding keeps its argument position" {
    const files = [_]Source{.{ .data = imported_namespace, .name = "ns.zig" }};
    var findings = try imported_findings(&files, imported_aliasing);
    defer findings.deinit();

    if (findings.count() != 1) findings.print();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
    try std.testing.expect(std.mem.find(u8, findings.message(0), "assert path at") != null);
}

test "an assertion beside a computed value that reads only the parameter is a precondition" {
    const files = [_]Source{.{ .data = imported_set, .name = "set.zig" }};
    var findings = try imported_findings(&files, imported_looping);
    defer findings.deinit();

    if (findings.count() != 1) findings.print();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
    try std.testing.expect(std.mem.find(u8, findings.message(0), "assert set at") != null);
}

test "a guarded value whose later assertion reads computed state is handled" {
    const files = [_]Source{.{ .data = imported_slots, .name = "set.zig" }};
    var findings = try imported_findings(&files, imported_slotting);
    defer findings.deinit();

    if (findings.count() != 1) findings.print();

    const contracted = std.mem.find(u8, imported_slotting, "pub fn contracted").?;

    try std.testing.expectEqual(@as(u32, 1), findings.count());
    try std.testing.expect(std.mem.find(u8, findings.message(0), "assert slot at") != null);
    try std.testing.expect(findings.span(0).offset > contracted);
}

test "a binding a generic container method returns takes the type argument it names" {
    const files = [_]Source{
        .{ .data = imported_array, .name = "array.zig" },
        .{ .data = imported_set, .name = "set.zig" },
    };

    var findings = try imported_findings(&files, imported_gathering);
    defer findings.deinit();

    if (findings.count() != 0) findings.print();

    try std.testing.expectEqual(@as(u32, 0), findings.count());

    var unresolved = try testing.analyze(assert_parameters, .zig, imported_gathering);
    defer unresolved.deinit();

    try std.testing.expectEqual(@as(u32, 3), unresolved.count());
}

test "a generic method result takes the type argument at its own parameter position" {
    const files = [_]Source{
        .{ .data = imported_pair, .name = "pair.zig" },
        .{ .data = imported_set, .name = "set.zig" },
    };

    var findings = try imported_findings(&files, imported_pairing);
    defer findings.deinit();

    if (findings.count() != 1) findings.print();

    const keyed = std.mem.find(u8, imported_pairing, "pub fn keyed").?;

    try std.testing.expectEqual(@as(u32, 1), findings.count());
    try std.testing.expect(std.mem.find(u8, findings.message(0), "assert enabled at") != null);
    try std.testing.expect(findings.span(0).offset > keyed);
}

test "a binding typed by its generic result gets the verdict its written type gets" {
    const files = [_]Source{.{ .data = imported_set, .name = "set.zig" }};
    var findings = try imported_findings(&files, imported_judging);
    defer findings.deinit();

    const masked = std.mem.find(u8, imported_judging, "pub fn masked").?;
    const annotated = std.mem.find(u8, imported_judging, "pub fn annotated").?;
    var inside_masked: u32 = 0;
    var inside_annotated: u32 = 0;

    for (0..findings.count()) |index| {
        const offset = findings.span(@intCast(index)).offset;

        if (offset > annotated) {
            inside_annotated += 1;
        } else if (offset > masked) {
            inside_masked += 1;
        } else {}
    }

    if (inside_masked != inside_annotated) findings.print();

    try std.testing.expectEqual(inside_annotated, inside_masked);
}

test "a method of the local type a generic container returns is judged by its own uses" {
    const files = [_]Source{.{ .data = imported_array, .name = "array.zig" }};
    var findings = try imported_findings(&files, imported_counting);
    defer findings.deinit();

    if (findings.count() != 1) findings.print();

    const refused = std.mem.find(u8, imported_counting, "pub fn refused").?;

    try std.testing.expectEqual(@as(u32, 1), findings.count());
    try std.testing.expect(std.mem.find(u8, findings.message(0), "assert value at") != null);
    try std.testing.expect(findings.span(0).offset > refused);
}

test "a path dependency whose directory exists is read like a file import" {
    const manifest = ".{\n    .name = .app,\n    .version = \"0.1.0\",\n" ++
        "    .dependencies = .{\n        .pkg = .{\n" ++
        "            .path = \"../pkg\",\n        },\n" ++
        "        .gone = .{\n            .path = \"../gone\",\n        },\n" ++
        "        .far = .{\n            .url = \"https://example.com/far.tar.gz\",\n" ++
        "            .hash = \"far-0.1.0-AAAA\",\n        },\n    },\n}\n";

    const build = "const std = @import(\"std\");\n\n" ++
        "pub fn build(b: *std.Build) void {\n    _ = b.addModule(\"pkg\", .{\n" ++
        "        .root_source_file = b.path(\"src/pkg.zig\"),\n    });\n}\n";

    const package = "pub const Encoding = enum { utf8, utf16 };\n\n" ++
        "pub const Holder = struct {\n    value: u32,\n\n" ++
        "    pub fn matches(holder: *const Holder, value: u32) bool {\n" ++
        "        return holder.value == value;\n    }\n\n" ++
        "    pub fn narrow(holder: *Holder, value: u32) void {\n" ++
        "        assert(value < 10);\n\n        holder.value = value;\n    }\n};\n";

    const main = "const far = @import(\"far\");\nconst gone = @import(\"gone\");\n" ++
        "const pkg = @import(\"pkg\");\n\n" ++
        "pub fn encoded(encoding: pkg.Encoding) void {\n    work(encoding);\n}\n\n" ++
        "pub fn compared(holder: *pkg.Holder, value: u32) bool {\n" ++
        "    return holder.matches(value);\n}\n\n" ++
        "pub fn narrowed(holder: *pkg.Holder, value: u32) void {\n" ++
        "    holder.narrow(value);\n}\n\n" ++
        "pub fn fetched(value: u32) bool {\n    return far.matches(value);\n}\n\n" ++
        "pub fn missing(value: u32) bool {\n    return gone.matches(value);\n}\n";

    const files = [_]Source{
        .{ .data = manifest, .name = "app/build.zig.zon" },
        .{ .data = build, .name = "pkg/build.zig" },
        .{ .data = package, .name = "pkg/src/pkg.zig" },
    };

    var findings = try nested_findings(&files, &.{ .data = main, .name = "app/src/main.zig" });
    defer findings.deinit();

    if (findings.count() != 3) findings.print();

    const narrowed = std.mem.find(u8, main, "pub fn narrowed").?;

    try std.testing.expectEqual(@as(u32, 3), findings.count());
    try std.testing.expect(findings.span(0).offset > narrowed);

    for (0..findings.count()) |index| {
        const message = findings.message(@intCast(index));

        try std.testing.expect(std.mem.find(u8, message, "assert value at") != null);
    }
}

test "a record field no reader limits drops its construction contract in both judges" {
    const file_struct_set = "const Set = @This();\n\nbits: u64,\n\n" ++
        "pub fn intersect_with(set: Set, other: Set) Set {\n" ++
        "    return .{ .bits = set.bits & other.bits };\n}\n";

    const imported_caller = "const Set = @import(\"set.zig\");\n\n" ++
        "pub fn narrowed(base: Set, enabled: Set) Set {\n" ++
        "    return base.intersect_with(enabled);\n}\n";

    const local_source = "const Set = struct {\n    bits: u64,\n\n" ++
        "    pub fn intersect_with(set: Set, other: Set) Set {\n" ++
        "        return .{ .bits = set.bits & other.bits };\n    }\n};\n\n" ++
        "pub fn narrowed(base: Set, enabled: Set) Set {\n" ++
        "    return base.intersect_with(enabled);\n}\n";

    const file_sources = [_]Source{.{ .data = file_struct_set, .name = "set.zig" }};
    var remote_file = try imported_findings(&file_sources, imported_caller);
    defer remote_file.deinit();

    var local_named = try testing.analyze(assert_parameters, .zig, local_source);
    defer local_named.deinit();

    if (remote_file.count() != 0) remote_file.print();
    if (local_named.count() != 0) local_named.print();

    try std.testing.expectEqual(@as(u32, 0), remote_file.count());
    try std.testing.expectEqual(@as(u32, 0), local_named.count());
}

test "a record field with no refusing reader and a pointer store accept remotely" {
    const imported_key = "pub const Key = struct {\n    hash: u64,\n\n" ++
        "    pub fn init(hash: u64) Key {\n        return .{ .hash = hash };\n    }\n};\n\n" ++
        "pub fn set(out: *u64, hash: u64) void {\n    out.* = hash;\n}\n\n" ++
        "pub const Limited = struct {\n    value: u64,\n\n" ++
        "    pub fn init(value: u64) Limited {\n        return .{ .value = value };\n    }\n\n" ++
        "    pub fn next(limited: Limited) u64 {\n        return limited.value + 1;\n    }\n};\n";

    const caller = "const keys = @import(\"key.zig\");\n" ++
        "const Key = keys.Key;\nconst Limited = keys.Limited;\n\n" ++
        "pub fn made(hash: u64) Key {\n    return Key.init(hash);\n}\n\n" ++
        "pub fn stored(out: *u64, hash: u64) void {\n    keys.set(out, hash);\n}\n\n" ++
        "pub fn limited(value: u64) Limited {\n    return Limited.init(value);\n}\n";

    const sources = [_]Source{.{ .data = imported_key, .name = "key.zig" }};
    var findings = try imported_findings(&sources, caller);
    defer findings.deinit();

    if (findings.count() != 1) findings.print();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
    try std.testing.expect(std.mem.find(u8, findings.message(0), "assert value at") != null);
}

test "a float field accepts arithmetic and a byte field accepts remainder in both judges" {
    const color = "pub const Lch = extern struct {\n    l: f32,\n    c: f32,\n" ++
        "    h: f32,\n};\n\n" ++
        "pub const Luv = struct {\n    l: f32,\n    u: f32,\n    v: f32,\n};\n\n" ++
        "pub const Pair = struct {\n    line: u8,\n    wide: u32,\n};\n\n" ++
        "pub fn to_luv(self: Lch) Luv {\n" ++
        "    return .{ .l = self.l, .u = self.c * @cos(self.h), .v = self.c };\n}\n\n" ++
        "pub fn float_cast(self: Lch) i32 {\n    return @intFromFloat(self.l);\n}\n\n" ++
        "pub fn rem_byte(options: Pair, count: u8) u8 {\n" ++
        "    assert(count > 0);\n\n    return options.line % count;\n}\n\n" ++
        "pub fn rem_wide(options: Pair, count: u32) u32 {\n" ++
        "    assert(count > 0);\n\n    return options.wide % count;\n}\n\n" ++
        "pub fn rem_stored(options: Pair, count: u8) struct { line: u32 } {\n" ++
        "    assert(count > 0);\n\n    return .{ .line = options.line % count };\n}\n\n" ++
        "pub fn wide_added(options: Pair) u32 {\n    return options.wide + 1;\n}\n";

    const caller = "const color = @import(\"color.zig\");\n\n" ++
        "pub fn f_luv(self: color.Lch) color.Luv {\n    return color.to_luv(self);\n}\n\n" ++
        "pub fn f_cast(self: color.Lch) i32 {\n    return color.float_cast(self);\n}\n\n" ++
        "pub fn f_byte(options: color.Pair, count: u8) u8 {\n" ++
        "    assert(count > 0);\n\n    return color.rem_byte(options, count);\n}\n\n" ++
        "pub fn f_wide(options: color.Pair, count: u32) u32 {\n" ++
        "    assert(count > 0);\n\n    return color.rem_wide(options, count);\n}\n\n" ++
        "pub fn f_stored(options: color.Pair, count: u8) struct { line: u32 } {\n" ++
        "    assert(count > 0);\n\n    return color.rem_stored(options, count);\n}\n\n" ++
        "pub fn f_added(options: color.Pair) u32 {\n    return color.wide_added(options);\n}\n";

    const files = [_]Source{.{ .data = color, .name = "color.zig" }};
    var remote = try imported_findings(&files, caller);
    defer remote.deinit();

    var local = try testing.analyze(assert_parameters, .zig, color);
    defer local.deinit();

    if (remote.count() != 2) remote.print();
    if (local.count() != 2) local.print();

    try std.testing.expectEqual(@as(u32, 2), remote.count());
    try std.testing.expectEqual(@as(u32, 2), local.count());
    try std.testing.expect(std.mem.find(u8, remote.message(0), "assert self at") != null);
    try std.testing.expect(std.mem.find(u8, remote.message(1), "assert options at") != null);
    try std.testing.expect(std.mem.find(u8, local.message(0), "assert self at") != null);
    try std.testing.expect(std.mem.find(u8, local.message(1), "assert options at") != null);
}

test "copied structs, array indices, labeled breaks, and field copies agree in both judges" {
    const field = "pub const Fe = struct {\n    limbs: [5]u64,\n\n" ++
        "    pub fn reduce(self: *Fe) void {\n        self.limbs[0] += 1;\n    }\n};\n\n" ++
        "pub const Thresholds = struct {\n    first_max: u32,\n    second_max: u32,\n};\n\n" ++
        "pub const Options = struct {\n    over: Thresholds,\n};\n\n" ++
        "pub fn is_zero_bad(fe: Fe) bool {\n    var reduced = fe;\n" ++
        "    reduced.reduce();\n\n    return reduced.limbs[0] == 0;\n}\n\n" ++
        "pub fn is_zero_ok(fe: Fe) bool {\n    var reduced = fe;\n" ++
        "    reduced.limbs[0] = 0;\n\n" ++
        "    return (reduced.limbs[0] | reduced.limbs[4]) == 0;\n}\n\n" ++
        "pub fn out_of_bounds(fe: Fe) bool {\n    return fe.limbs[5] == 0;\n}\n\n" ++
        "pub fn break_ok(fe: Fe) Fe {\n    return blk: {\n        var copy = fe;\n" ++
        "        copy.limbs[0] = 0;\n\n        break :blk copy;\n    };\n}\n\n" ++
        "pub fn break_bad(fe: Fe) u64 {\n    const out = blk: {\n        var copy = fe;\n" ++
        "        break :blk copy;\n    };\n\n    return out.limbs[0] + 1;\n}\n\n" ++
        "pub fn copy_compared(options: Options) bool {\n    const result = options.over;\n\n" ++
        "    return result.first_max == 0;\n}\n\n" ++
        "pub fn copy_added(options: Options) u32 {\n    const result = options.over;\n\n" ++
        "    return result.first_max + 1;\n}\n";

    const caller = "const field = @import(\"field.zig\");\n\n" ++
        "pub fn f_bad(fe: field.Fe) bool {\n    return field.is_zero_bad(fe);\n}\n\n" ++
        "pub fn f_ok(fe: field.Fe) bool {\n    return field.is_zero_ok(fe);\n}\n\n" ++
        "pub fn f_oob(fe: field.Fe) bool {\n    return field.out_of_bounds(fe);\n}\n\n" ++
        "pub fn f_break_ok(fe: field.Fe) field.Fe {\n    return field.break_ok(fe);\n}\n\n" ++
        "pub fn f_break_bad(fe: field.Fe) u64 {\n    return field.break_bad(fe);\n}\n\n" ++
        "pub fn f_compared(options: field.Options) bool {\n" ++
        "    return field.copy_compared(options);\n}\n\n" ++
        "pub fn f_added(options: field.Options) u32 {\n    return field.copy_added(options);\n}\n";

    const files = [_]Source{.{ .data = field, .name = "field.zig" }};
    var remote = try imported_findings(&files, caller);
    defer remote.deinit();

    var local = try testing.analyze(assert_parameters, .zig, field);
    defer local.deinit();

    if (remote.count() != 3) remote.print();
    if (local.count() != 3) local.print();

    try std.testing.expectEqual(@as(u32, 3), remote.count());
    try std.testing.expectEqual(@as(u32, 3), local.count());
    try std.testing.expect(std.mem.find(u8, remote.message(0), "assert fe at") != null);
    try std.testing.expect(std.mem.find(u8, remote.message(1), "assert fe at") != null);
    try std.testing.expect(std.mem.find(u8, remote.message(2), "assert options at") != null);
}

test "float parameters and copied bindings agree locally and remotely" {
    const parity = "pub const Pair = struct {\n    count: u32,\n};\n\n" ++
        "pub const Holder = struct {\n    count: u32,\n};\n\n" ++
        "pub fn scaled(ratio: f64) f64 {\n    return ratio * 2;\n}\n\n" ++
        "pub fn field_stored(holder: *Holder, pair: Pair) void {\n" ++
        "    const count = pair.count;\n" ++
        "    holder.count = count;\n}\n\n" ++
        "pub fn scalar_stored(holder: *Holder, total: u32) void {\n" ++
        "    const count = total;\n" ++
        "    holder.count = count;\n}\n\n" ++
        "pub fn scalar_returned(total: u32) Holder {\n    const count = total;\n\n" ++
        "    return .{ .count = count };\n}\n\n" ++
        "pub fn checked(holder: Holder) bool {\n    std.debug." ++
        "assert(holder.count > 0);\n\n" ++
        "    return holder.count == 1;\n}\n";

    const caller = "const parity = @import(\"parity.zig\");\n\n" ++
        "pub fn f_scaled(ratio: f64) f64 {\n    return parity.scaled(ratio);\n}\n\n" ++
        "pub fn f_field(holder: *parity.Holder, pair: parity.Pair) void {\n" ++
        "    parity.field_stored(holder, pair);\n}\n\n" ++
        "pub fn f_scalar(holder: *parity.Holder, total: u32) void {\n" ++
        "    parity.scalar_stored(holder, total);\n}\n\n" ++
        "pub fn f_returned(total: u32) parity.Holder {\n" ++
        "    return parity.scalar_returned(total);\n}\n";

    const files = [_]Source{.{ .data = parity, .name = "parity.zig" }};
    var remote = try imported_findings(&files, caller);
    defer remote.deinit();

    var local = try testing.analyze(assert_parameters, .zig, parity);
    defer local.deinit();

    if (remote.count() != 3) remote.print();
    if (local.count() != 3) local.print();

    try std.testing.expectEqual(@as(u32, 3), remote.count());
    try std.testing.expectEqual(@as(u32, 3), local.count());
    try std.testing.expect(std.mem.find(u8, remote.message(0), "assert pair at") != null);
    try std.testing.expect(std.mem.find(u8, remote.message(1), "assert total at") != null);
    try std.testing.expect(std.mem.find(u8, remote.message(2), "assert total at") != null);
    try std.testing.expect(std.mem.find(u8, local.message(0), "assert pair at") != null);
    try std.testing.expect(std.mem.find(u8, local.message(1), "assert total at") != null);
    try std.testing.expect(std.mem.find(u8, local.message(2), "assert total at") != null);
}

test "a slice or optional captured in a loop or branch agrees in both judges" {
    const captures = "pub const Plain = struct {\n    items: []const u32,\n};\n\n" ++
        "pub const Node = struct {\n    count: u32,\n};\n\n" ++
        "pub fn sum_ok(values: []const u32) u64 {\n    var total: u64 = 0;\n\n" ++
        "    for (values) |value| total +%= value;\n\n    return total;\n}\n\n" ++
        "pub fn sum_bad(values: []const u32) u64 {\n    var total: u64 = 0;\n\n" ++
        "    for (values) |value| total += value;\n\n    return total;\n}\n\n" ++
        "pub fn first_ok(value: ?u32) u32 {\n    if (value) |held| return held;\n\n" ++
        "    return 0;\n}\n\n" ++
        "pub fn first_bad(value: ?u32) u32 {\n    if (value) |held| return held + 1;\n\n" ++
        "    return 0;\n}\n\n" ++
        "pub fn forced_bad(value: ?u32) u32 {\n    return value.?;\n}\n\n" ++
        "pub fn field_ok(plain: Plain) u64 {\n    var total: u64 = 0;\n\n" ++
        "    for (plain.items) |item| total +%= item;\n\n    return total;\n}\n\n" ++
        "pub fn field_bad(plain: Plain) u64 {\n    var total: u64 = 0;\n\n" ++
        "    for (plain.items) |item| total += item;\n\n    return total;\n}\n\n" ++
        "pub fn ptr_ok(node: ?*const Node) bool {\n" ++
        "    if (node) |held| return held.count == 0;\n\n    return false;\n}\n";

    const caller = "const captures = @import(\"captures.zig\");\n\n" ++
        "pub fn f_sum_ok(values: []const u32) u64 {\n" ++
        "    return captures.sum_ok(values);\n}\n\n" ++
        "pub fn f_sum_bad(values: []const u32) u64 {\n" ++
        "    return captures.sum_bad(values);\n}\n\n" ++
        "pub fn f_first_ok(value: ?u32) u32 {\n    return captures.first_ok(value);\n}\n\n" ++
        "pub fn f_first_bad(value: ?u32) u32 {\n    return captures.first_bad(value);\n}\n\n" ++
        "pub fn f_forced(value: ?u32) u32 {\n    return captures.forced_bad(value);\n}\n\n" ++
        "pub fn f_field_ok(plain: captures.Plain) u64 {\n" ++
        "    return captures.field_ok(plain);\n}\n\n" ++
        "pub fn f_field_bad(plain: captures.Plain) u64 {\n" ++
        "    return captures.field_bad(plain);\n}\n\n" ++
        "pub fn f_ptr_ok(node: ?*const captures.Node) bool {\n" ++
        "    return captures.ptr_ok(node);\n}\n";

    const files = [_]Source{.{ .data = captures, .name = "captures.zig" }};
    var remote = try imported_findings(&files, caller);
    defer remote.deinit();

    var local = try testing.analyze(assert_parameters, .zig, captures);
    defer local.deinit();

    if (remote.count() != 4) remote.print();
    if (local.count() != 4) local.print();

    try std.testing.expectEqual(@as(u32, 4), remote.count());
    try std.testing.expectEqual(@as(u32, 4), local.count());
    try std.testing.expect(std.mem.find(u8, remote.message(0), "assert values at") != null);
    try std.testing.expect(std.mem.find(u8, remote.message(1), "assert value at") != null);
    try std.testing.expect(std.mem.find(u8, remote.message(2), "assert value at") != null);
    try std.testing.expect(std.mem.find(u8, remote.message(3), "assert plain at") != null);
    try std.testing.expect(std.mem.find(u8, local.message(0), "assert values at") != null);
    try std.testing.expect(std.mem.find(u8, local.message(1), "assert value at") != null);
    try std.testing.expect(std.mem.find(u8, local.message(2), "assert value at") != null);
    try std.testing.expect(std.mem.find(u8, local.message(3), "assert plain at") != null);
}

test "a union payload captured by a switch prong is judged in both judges" {
    const unions = "pub const Zone = enum { superblock, grid };\n\n" ++
        "pub const Area = union(Zone) {\n    superblock: struct { copy: u8 },\n" ++
        "    grid: struct { address: u64 },\n};\n\n" ++
        "pub fn offset_bad(area: Area) u64 {\n    return switch (area) {\n" ++
        "        .superblock => |data| @as(u64, data.copy),\n" ++
        "        .grid => |data| data.address - 1,\n    };\n}\n\n" ++
        "pub fn address_ok(area: Area) u64 {\n    return switch (area) {\n" ++
        "        .superblock => |data| data.copy,\n" ++
        "        .grid => |data| data.address,\n    };\n}\n\n" ++
        "pub fn digit_ok(byte: u8) u8 {\n    return switch (byte) {\n" ++
        "        '0'...'9' => |ch| ch - '0',\n        else => 0,\n    };\n}\n";

    const caller = "const unions = @import(\"unions.zig\");\n\n" ++
        "pub fn f_bad(area: unions.Area) u64 {\n    return unions.offset_bad(area);\n}\n\n" ++
        "pub fn f_ok(area: unions.Area) u64 {\n    return unions.address_ok(area);\n}\n\n" ++
        "pub fn f_digit(byte: u8) u8 {\n    return unions.digit_ok(byte);\n}\n";

    const files = [_]Source{.{ .data = unions, .name = "unions.zig" }};
    var remote = try imported_findings(&files, caller);
    defer remote.deinit();

    var local = try testing.analyze(assert_parameters, .zig, unions);
    defer local.deinit();

    if (remote.count() != 1) remote.print();
    if (local.count() != 1) local.print();

    try std.testing.expectEqual(@as(u32, 1), remote.count());
    try std.testing.expectEqual(@as(u32, 1), local.count());
    try std.testing.expect(std.mem.find(u8, remote.message(0), "assert area at") != null);
    try std.testing.expect(std.mem.find(u8, local.message(0), "assert area at") != null);
}

test "a union field read directly on a struct parameter refuses in both judges" {
    const direct = "pub const Epoll = struct {\n    fd: i32,\n};\n\n" ++
        "pub const Kqueue = struct {\n    fd: i32,\n};\n\n" ++
        "pub const Backend = union(enum) {\n    epoll: Epoll,\n    kqueue: Kqueue,\n};\n\n" ++
        "pub const Raw = extern union {\n    whole: u32,\n    half: u16,\n};\n\n" ++
        "pub const Socket = struct {\n    backend: Backend,\n    raw: Raw,\n};\n\n" ++
        "pub fn fd_direct(self: Socket) i32 {\n    return self.backend.epoll.fd;\n}\n\n" ++
        "pub fn fd_field(self: Socket) i32 {\n" ++
        "    return @field(self.backend, \"epoll\").fd;\n}\n\n" ++
        "pub fn raw_half(self: Socket) u16 {\n    return self.raw.half;\n}\n\n" ++
        "pub fn switched(self: Socket) i32 {\n    return switch (self.backend) {\n" ++
        "        .epoll => |e| e.fd,\n        .kqueue => |k| k.fd,\n    };\n}\n";

    const caller = "const direct = @import(\"direct.zig\");\n\n" ++
        "pub fn f_direct(self: direct.Socket) i32 {\n    return direct.fd_direct(self);\n}\n\n" ++
        "pub fn f_field(self: direct.Socket) i32 {\n    return direct.fd_field(self);\n}\n\n" ++
        "pub fn f_raw(self: direct.Socket) u16 {\n    return direct.raw_half(self);\n}\n\n" ++
        "pub fn f_switched(self: direct.Socket) i32 {\n    return direct.switched(self);\n}\n";

    const files = [_]Source{.{ .data = direct, .name = "direct.zig" }};
    var remote = try imported_findings(&files, caller);
    defer remote.deinit();

    var local = try testing.analyze(assert_parameters, .zig, direct);
    defer local.deinit();

    if (remote.count() != 2) remote.print();
    if (local.count() != 2) local.print();

    try std.testing.expectEqual(@as(u32, 2), remote.count());
    try std.testing.expectEqual(@as(u32, 2), local.count());
    try std.testing.expect(std.mem.find(u8, remote.message(0), "assert self at") != null);
    try std.testing.expect(std.mem.find(u8, remote.message(1), "assert self at") != null);
    try std.testing.expect(std.mem.find(u8, local.message(0), "assert self at") != null);
    try std.testing.expect(std.mem.find(u8, local.message(1), "assert self at") != null);
}

test "a union prong capture with an unresolved payload or arm assertion behaves consistently" {
    const unions = "const std = @import(\"std\");\nconst assert = std.debug.assert;\n\n" ++
        "pub const Verdict = union(enum) {\n    bounded,\n    named: []const u8,\n" ++
        "    other: u32,\n};\n\n" ++
        "pub fn arm_asserted(verdict: Verdict) usize {\n    return switch (verdict) {\n" ++
        "        .bounded => 0,\n        .named => |name| {\n" ++
        "            assert(name.len > 0);\n\n            return name[0];\n        },\n" ++
        "        .other => |count| count,\n    };\n}\n\n" ++
        "pub fn mixed_inline(verdict: Verdict) usize {\n    return switch (verdict) {\n" ++
        "        .bounded => 0,\n        inline else => |value| @sizeOf(@TypeOf(value)) + 1,\n" ++
        "    };\n}\n";

    const caller = "const unions = @import(\"unions.zig\");\n\n" ++
        "pub fn f_asserted(verdict: unions.Verdict) usize {\n" ++
        "    return unions.arm_asserted(verdict);\n}\n\n" ++
        "pub fn f_mixed(verdict: unions.Verdict) usize {\n" ++
        "    return unions.mixed_inline(verdict);\n}\n";

    const files = [_]Source{.{ .data = unions, .name = "unions.zig" }};
    var remote = try imported_findings(&files, caller);
    defer remote.deinit();

    var local = try testing.analyze(assert_parameters, .zig, unions);
    defer local.deinit();

    if (remote.count() != 2) remote.print();
    if (local.count() != 1) local.print();

    try std.testing.expectEqual(@as(u32, 2), remote.count());
    try std.testing.expectEqual(@as(u32, 1), local.count());
    try std.testing.expect(std.mem.find(u8, remote.message(0), "assert verdict at") != null);
    try std.testing.expect(std.mem.find(u8, remote.message(1), "assert verdict at") != null);
    try std.testing.expect(std.mem.find(u8, local.message(0), "assert verdict at") != null);
}

test "a path dependency whose build script binds its root path in a constant resolves" {
    const manifest = ".{\n    .name = .app,\n    .version = \"0.1.0\",\n" ++
        "    .dependencies = .{\n        .pkg = .{\n" ++
        "            .path = \"../pkg\",\n        },\n    },\n}\n";

    const build = "const std = @import(\"std\");\n\nconst module_root = \"src/pkg.zig\";\n\n" ++
        "pub fn build(b: *std.Build) void {\n    _ = b.addModule(\"pkg\", .{\n" ++
        "        .root_source_file = b.path(module_root),\n    });\n}\n";

    const package = "pub const Error = error{ Bad };\n\n" ++
        "pub fn message(err: Error) []const u8 {\n    return switch (err) {\n" ++
        "        error.Bad => \"bad\",\n    };\n}\n";

    const main = "const pkg = @import(\"pkg\");\n\n" ++
        "pub const Problem = union(enum) {\n    bad: pkg.Error,\n    none,\n\n" ++
        "    pub fn text(problem: Problem) []const u8 {\n" ++
        "        return switch (problem) {\n" ++
        "            .bad => |err| pkg.message(err),\n" ++
        "            .none => \"ok\",\n        };\n    }\n};\n";

    const files = [_]Source{
        .{ .data = manifest, .name = "app/build.zig.zon" },
        .{ .data = build, .name = "pkg/build.zig" },
        .{ .data = package, .name = "pkg/src/pkg.zig" },
    };

    var findings = try nested_findings(&files, &.{ .data = main, .name = "app/src/main.zig" });
    defer findings.deinit();

    if (findings.count() != 0) findings.print();

    try std.testing.expectEqual(@as(u32, 0), findings.count());
}

test "a sentinel slice, inline else capture, and single pointer deref accept" {
    const shapes = "pub const Pin = struct { row: u32 };\n\n" ++
        "pub const CPath = extern struct {\n" ++
        "    path: [*:0]const u8,\n    optional: bool,\n};\n\n" ++
        "pub const Path = union(enum) {\n    optional: [:0]const u8,\n" ++
        "    required: [:0]const u8,\n\n" ++
        "    pub fn len(self: Path) usize {\n        return switch (self) {\n" ++
        "            inline else => |path| path.len,\n        };\n    }\n\n" ++
        "    pub fn cval(self: Path) CPath {\n        return switch (self) {\n" ++
        "            .optional => |path| .{ .path = path.ptr, .optional = true },\n" ++
        "            .required => |path| .{ .path = path.ptr, .optional = false },\n" ++
        "        };\n    }\n};\n\n" ++
        "pub const Bounds = union(enum) {\n    untracked: struct { start: Pin },\n" ++
        "    tracked: struct { start: *Pin },\n\n" ++
        "    pub fn start(self: Bounds) Pin {\n        return switch (self) {\n" ++
        "            .untracked => |v| v.start,\n" ++
        "            .tracked => |v| v.start.*,\n        };\n    }\n};\n";

    const caller = "const shapes = @import(\"shapes.zig\");\n\n" ++
        "pub fn path_len(self: shapes.Path) usize {\n    return self.len();\n}\n\n" ++
        "pub fn path_cval(self: shapes.Path) shapes.CPath {\n    return self.cval();\n}\n\n" ++
        "pub fn bounds_start(self: shapes.Bounds) shapes.Pin {\n    return self.start();\n}\n";

    const files = [_]Source{.{ .data = shapes, .name = "shapes.zig" }};
    var remote = try imported_findings(&files, caller);
    defer remote.deinit();

    var local = try testing.analyze(assert_parameters, .zig, shapes);
    defer local.deinit();

    if (remote.count() != 0) remote.print();
    if (local.count() != 0) local.print();

    try std.testing.expectEqual(@as(u32, 0), remote.count());
    try std.testing.expectEqual(@as(u32, 0), local.count());
}

test "bounded shifts and widened arithmetic accept locally and remotely" {
    const math = "pub fn mask32(position: u5) u32 {\n    return @as(u32, 1) << position;\n}\n\n" ++
        "pub fn left_mul(x: u32) u64 {\n    return 1000 * @as(u64, x);\n}\n\n" ++
        "pub fn wide_pair(a: u32, b: u32) u64 {\n    return @as(u64, a) * b;\n}\n\n" ++
        "pub fn bad_shift(position: u5) u24 {\n    return @as(u24, 1) << position;\n}\n";

    const caller = "const math = @import(\"math.zig\");\n\n" ++
        "pub fn call_mask(position: u5) u32 {\n    return math.mask32(position);\n}\n\n" ++
        "pub fn call_mul(x: u32) u64 {\n    return math.left_mul(x);\n}\n\n" ++
        "pub fn call_pair(a: u32, b: u32) u64 {\n    return math.wide_pair(a, b);\n}\n\n" ++
        "pub fn call_bad(position: u5) u24 {\n    return math.bad_shift(position);\n}\n";

    const files = [_]Source{.{ .data = math, .name = "math.zig" }};
    var remote = try imported_findings(&files, caller);
    defer remote.deinit();

    var local = try testing.analyze(assert_parameters, .zig, math);
    defer local.deinit();

    if (remote.count() != 1) remote.print();
    if (local.count() != 1) local.print();

    try std.testing.expectEqual(@as(u32, 1), remote.count());
    try std.testing.expectEqual(@as(u32, 1), local.count());
    try std.testing.expect(std.mem.find(u8, remote.message(0), "assert position at") != null);
    try std.testing.expect(std.mem.find(u8, local.message(0), "assert position at") != null);
}

test "unlimited field stores and unreachable forms match locally and remotely" {
    const store = "pub const Open = struct {\n    n: u32,\n\n" ++
        "    pub fn is_zero(open: Open) bool {\n        return open.n == 0;\n    }\n};\n\n" ++
        "pub fn set_field(open: *Open, x: u32) void {\n    open.n = x;\n}\n\n" ++
        "pub fn make_named(x: u32) Open {\n    return Open{ .n = x };\n}\n\n" ++
        "pub fn after_if(x: u32) u32 {\n    if (x == 3) return 1;\n    unreachable;\n}\n\n" ++
        "pub fn else_unreach(x: ?u32) u32 {\n    return if (x) |n| n else unreachable;\n}\n";

    const caller = "const store = @import(\"store.zig\");\n\n" ++
        "pub fn call_set(open: *store.Open, x: u32) void {\n    store.set_field(open, x);\n}\n\n" ++
        "pub fn call_make(x: u32) store.Open {\n    return store.make_named(x);\n}\n\n" ++
        "pub fn call_if(x: u32) u32 {\n    return store.after_if(x);\n}\n\n" ++
        "pub fn call_else(x: ?u32) u32 {\n    return store.else_unreach(x);\n}\n";

    const files = [_]Source{.{ .data = store, .name = "store.zig" }};
    var remote = try imported_findings(&files, caller);
    defer remote.deinit();

    var local = try testing.analyze(assert_parameters, .zig, store);
    defer local.deinit();

    if (remote.count() != 2) remote.print();
    if (local.count() != 2) local.print();

    try std.testing.expectEqual(@as(u32, 2), remote.count());
    try std.testing.expectEqual(@as(u32, 2), local.count());
    try std.testing.expect(std.mem.find(u8, remote.message(0), "assert x at") != null);
    try std.testing.expect(std.mem.find(u8, remote.message(1), "assert x at") != null);
    try std.testing.expect(std.mem.find(u8, local.message(0), "assert x at") != null);
    try std.testing.expect(std.mem.find(u8, local.message(1), "assert x at") != null);
}

test "a callee that discards a parameter by name accepts locally and remotely" {
    const sinks = "pub fn sink(value: u32) void {\n    _ = value;\n}\n\n" ++
        "pub fn sink_pair(cp: u32, metrics: u32) void {\n    _ = cp;\n    _ = metrics;\n}\n\n" ++
        "pub fn sink_slice(line: []const u8) void {\n    _ = line;\n}\n\n" ++
        "pub fn bad_sink(value: u32) u32 {\n    _ = value;\n\n    return value + 1;\n}\n\n" ++
        "pub fn checked_sink(value: u32) void {\n    assert(value > 0);\n    _ = value;\n}\n";

    const caller = "const sinks = @import(\"sinks.zig\");\n\n" ++
        "pub fn f(x: u32) void {\n    sinks.sink(x);\n}\n\n" ++
        "pub fn pair(cp: u32, metrics: u32) void {\n    sinks.sink_pair(cp, metrics);\n}\n\n" ++
        "pub fn each_line(lines: []const []const u8) void {\n" ++
        "    for (lines) |line| sinks.sink_slice(line);\n}\n\n" ++
        "pub fn each_num(nums: []const u32) void {\n    for (nums) |n| sinks.sink(n);\n}\n\n" ++
        "pub fn bad(x: u32) u32 {\n    return sinks.bad_sink(x);\n}\n\n" ++
        "pub fn checked(x: u32) void {\n    sinks.checked_sink(x);\n}\n";

    const local_source = sinks ++ "\n" ++
        "pub fn f(x: u32) void {\n    sink(x);\n}\n\n" ++
        "pub fn pair(cp: u32, metrics: u32) void {\n    sink_pair(cp, metrics);\n}\n\n" ++
        "pub fn each_line(lines: []const []const u8) void {\n" ++
        "    for (lines) |line| sink_slice(line);\n}\n\n" ++
        "pub fn each_num(nums: []const u32) void {\n    for (nums) |n| sink(n);\n}\n\n" ++
        "pub fn bad(x: u32) u32 {\n    return bad_sink(x);\n}\n\n" ++
        "pub fn checked(x: u32) void {\n    checked_sink(x);\n}\n";

    const files = [_]Source{.{ .data = sinks, .name = "sinks.zig" }};
    var remote = try imported_findings(&files, caller);
    defer remote.deinit();

    var local = try testing.analyze(assert_parameters, .zig, local_source);
    defer local.deinit();

    if (remote.count() != 2) remote.print();
    if (local.count() != 2) local.print();

    try std.testing.expectEqual(@as(u32, 2), remote.count());
    try std.testing.expectEqual(@as(u32, 2), local.count());
    try std.testing.expect(std.mem.find(u8, remote.message(0), "assert x at") != null);
    try std.testing.expect(std.mem.find(u8, remote.message(1), "assert x at") != null);
    try std.testing.expect(std.mem.find(u8, local.message(0), "assert x at") != null);
    try std.testing.expect(std.mem.find(u8, local.message(1), "assert x at") != null);
}

test "orelse defaults and returns work in compares, calls, tuples, and records" {
    const source = "const std = @import(\"std\");\n\n" ++
        "pub const Out = struct {\n    x: u32,\n};\n\n" ++
        "pub const Pin = struct {\n    node: *u32,\n};\n\n" ++
        "pub const Holder = struct {\n    node: ?u32,\n    ptr: ?*u32,\n};\n\n" ++
        "pub const Limited = struct {\n    val: u32,\n\n" ++
        "    pub fn next(l: Limited) u32 {\n        return l.val + 1;\n    }\n};\n\n" ++
        "var global_wide: u32 = 0;\n\n" ++
        "fn small(x: u32) bool {\n    return x < 4;\n}\n\n" ++
        "pub fn cmp(count: ?u32) bool {\n    return (count orelse 0) == 4;\n}\n\n" ++
        "pub fn call_ok(count: ?u32) bool {\n    return small(count orelse 0);\n}\n\n" ++
        "pub fn print_ok(count: ?u32, field: ?[]const u8) void {\n" ++
        "    std.debug.print(\"{d}\\n\", .{count orelse 0});\n" ++
        "    std.log.info(\"{s}\", .{field orelse \"\"});\n}\n\n" ++
        "pub fn rec_default(x: ?u32) Out {\n    return .{ .x = x orelse 0 };\n}\n\n" ++
        "pub fn rec_return(node: ?u32) ?Out {\n" ++
        "    return .{ .x = node orelse return null };\n}\n\n" ++
        "pub fn to_pin(node: ?*u32) ?Pin {\n" ++
        "    return .{ .node = node orelse return null };\n}\n\n" ++
        "pub fn field_rec(h: Holder) ?Out {\n" ++
        "    return .{ .x = h.node orelse return null };\n}\n\n" ++
        "pub fn field_pin(h: Holder) ?Pin {\n" ++
        "    return .{ .node = h.ptr orelse return null };\n}\n\n" ++
        "pub fn bound_rec(node: ?u32) ?Out {\n    const held = node orelse return null;\n\n" ++
        "    return .{ .x = held };\n}\n\n" ++
        "pub fn bad_add(count: ?u32) u32 {\n    return (count orelse 0) + 1;\n}\n\n" ++
        "pub fn bad_rec(x: ?u32) Limited {\n    return .{ .val = x orelse 0 };\n}\n\n" ++
        "pub fn bad_global(x: ?u32) void {\n    global_wide = x orelse 0;\n}\n";

    var findings = try testing.analyze(assert_parameters, .zig, source);
    defer findings.deinit();

    if (findings.count() != 4) findings.print();

    try std.testing.expectEqual(@as(u32, 4), findings.count());
    try std.testing.expect(std.mem.find(u8, findings.message(0), "assert l at") != null);
    try std.testing.expect(std.mem.find(u8, findings.message(1), "assert count at") != null);
    try std.testing.expect(std.mem.find(u8, findings.message(2), "assert x at") != null);
    try std.testing.expect(std.mem.find(u8, findings.message(3), "assert x at") != null);
}

test "casts and parens pass parameters to stores and format tuples" {
    const source = "const std = @import(\"std\");\n\n" ++
        "const Out = struct {\n    bits: u6,\n    signed: i32,\n    wide: u32,\n};\n\n" ++
        "const Limited = struct {\n    val: u32,\n\n" ++
        "    pub fn next(l: Limited) u32 {\n        return l.val + 1;\n    }\n};\n\n" ++
        "var held_u8: u8 = 0;\nvar held_u16: u16 = 0;\nvar global_u32: u32 = 0;\n\n" ++
        "pub fn printed(count: u32) void {\n    std.debug.print(\"{d}\\n\", .{(count)});\n" ++
        "    std.debug.print(\"{d}\\n\", .{@as(u64, count)});\n}\n\n" ++
        "pub fn stored_ok(out: *Out, x: u32) void {\n    out.wide = (x);\n" ++
        "    out.signed = @bitCast(x);\n    out.bits = @truncate(x);\n" ++
        "    held_u8 = @truncate(x);\n}\n\n" ++
        "pub fn returned_ok(x: u32) Out {\n" ++
        "    return .{ .bits = @truncate(x), .signed = @bitCast(x), " ++
        ".wide = @as(u32, x) };\n}\n\n" ++
        "pub fn bad_limited(out: *Limited, x: u32) void {\n    out.val = (x);\n}\n\n" ++
        "pub fn bad_return_limited(x: u32) Limited {\n    return .{ .val = @as(u32, x) };\n}\n\n" ++
        "pub fn bad_global(x: u32) void {\n    global_u32 = @as(u32, x);\n}\n\n" ++
        "pub fn bad_trunc16(x: u32) void {\n    held_u16 = @truncate(x);\n}\n";

    var findings = try testing.analyze(assert_parameters, .zig, source);
    defer findings.deinit();

    if (findings.count() != 5) findings.print();

    try std.testing.expectEqual(@as(u32, 5), findings.count());
    try std.testing.expect(std.mem.find(u8, findings.message(0), "assert l at") != null);
    try std.testing.expect(std.mem.find(u8, findings.message(1), "assert x at") != null);
    try std.testing.expect(std.mem.find(u8, findings.message(2), "assert x at") != null);
    try std.testing.expect(std.mem.find(u8, findings.message(3), "assert x at") != null);
    try std.testing.expect(std.mem.find(u8, findings.message(4), "assert x at") != null);
}

test "parameters typed @This() and extern or packed unions judge field by field" {
    const named = "pub const Point = struct {\n    x: u32,\n    done: bool,\n\n" ++
        "    pub fn small(self: @This()) bool {\n        return self.x < 4;\n    }\n\n" ++
        "    pub fn copy(self: @This()) @This() {\n" ++
        "        return .{ .x = self.x, .done = self.done };\n    }\n\n" ++
        "    pub fn via_method(self: @This()) bool {\n" ++
        "        return self.small();\n    }\n};\n\n" ++
        "pub const BadPoint = struct {\n    y: u32,\n\n" ++
        "    pub fn bad(self: @This()) u32 {\n        return self.y + 1;\n    }\n};\n\n" ++
        "pub const Decoded = union(enum) {\n    a: u32,\n    op: u4,\n};\n\n" ++
        "pub const Raw = extern union {\n    a: u32,\n    b: f32,\n};\n\n" ++
        "pub const Inst = packed union {\n    a: u32,\n" ++
        "    group: packed struct { op: u4, rest: u28 },\n\n" ++
        "    pub fn decode(inst: @This()) Decoded {\n        return switch (inst.group.op) {\n" ++
        "            0 => .{ .a = inst.a },\n            else => .{ .op = inst.group.op },\n" ++
        "        };\n    }\n};\n\n" ++
        "pub const Bare = union {\n    a: u32,\n    b: f32,\n};\n\n" ++
        "pub fn get_raw(raw: Raw) u32 {\n    return raw.a;\n}\n\n" ++
        "pub fn get_bare(bare: Bare) u32 {\n    return bare.a;\n}\n";

    const file_struct = "x: u32,\na: bool,\nb: bool,\n\n" ++
        "pub fn small(self: @This()) bool {\n    return self.x < 4;\n}\n\n" ++
        "pub fn all_done(progress: @This()) bool {\n    return progress.a and progress.b;\n}\n\n" ++
        "pub fn bad(self: @This()) u32 {\n    return self.x + 1;\n}\n";

    var findings_named = try testing.analyze(assert_parameters, .zig, named);
    defer findings_named.deinit();

    var findings_file = try testing.analyze(assert_parameters, .zig, file_struct);
    defer findings_file.deinit();

    if (findings_named.count() != 2) findings_named.print();
    if (findings_file.count() != 1) findings_file.print();

    try std.testing.expectEqual(@as(u32, 2), findings_named.count());
    try std.testing.expect(std.mem.find(u8, findings_named.message(0), "assert self at") != null);
    try std.testing.expect(std.mem.find(u8, findings_named.message(1), "assert bare at") != null);
    try std.testing.expectEqual(@as(u32, 1), findings_file.count());
    try std.testing.expect(std.mem.find(u8, findings_file.message(0), "assert self at") != null);
}

test "struct fields copied whole into records or deref pointers accept unless limited" {
    const other_file = "pub const Rec = struct {\n    size: u64,\n};\n";
    const main_file = "const other = @import(\"other.zig\");\n\n" ++
        "pub const Inner = struct {\n    n: u32,\n};\n\n" ++
        "pub const Set = struct {\n    bits: u64,\n    inner: Inner,\n};\n\n" ++
        "pub const Ref = struct {\n    x: u16,\n};\n\n" ++
        "pub const Limited = struct {\n    limit: u64,\n\n" ++
        "    pub fn next(l: Limited) u64 {\n        return l.limit + 1;\n    }\n};\n\n" ++
        "pub const GlobalSrc = struct {\n    raw: u64,\n};\n\n" ++
        "var global_bits: u64 = 0;\n\n" ++
        "pub fn copy(set: Set) Set {\n" ++
        "    return .{ .bits = set.bits, .inner = set.inner };\n}\n\n" ++
        "pub fn write_out(ref: Ref, out: *u16) void {\n    out.* = ref.x;\n}\n\n" ++
        "pub fn to_other(set: Set) other.Rec {\n    return .{ .size = set.bits };\n}\n\n" ++
        "pub fn bad_copy(l: Limited) Limited {\n    return .{ .limit = l.limit };\n}\n\n" ++
        "pub fn bad_global(src: GlobalSrc) void {\n    global_bits = src.raw;\n}\n";

    const files = [_]Source{.{ .data = other_file, .name = "other.zig" }};
    var findings = try imported_findings(&files, main_file);
    defer findings.deinit();

    if (findings.count() != 3) findings.print();

    try std.testing.expectEqual(@as(u32, 3), findings.count());
    try std.testing.expect(std.mem.find(u8, findings.message(0), "assert l at") != null);
    try std.testing.expect(std.mem.find(u8, findings.message(1), "assert l at") != null);
    try std.testing.expect(std.mem.find(u8, findings.message(2), "assert src at") != null);
}

test "closed struct fields accept in branches and calls while open fields still refuse" {
    const source = "const outside = @import(\"outside\");\n\n" ++
        "const Mode = enum { a, b };\n" ++
        "const OpenMode = enum(u8) { a, _ };\n\n" ++
        "const Flags = struct {\n    tls: bool,\n    mode: Mode,\n    open: OpenMode,\n" ++
        "    ptr: *u32,\n    count: u32,\n};\n\n" ++
        "pub fn branch(flags: Flags) u32 {\n    if (flags.tls) return 1;\n    return 2;\n}\n\n" ++
        "pub fn negated(flags: Flags) u32 {\n    if (!flags.tls) return 1;\n    return 2;\n}\n\n" ++
        "pub fn copied(flags: Flags) u32 {\n    const tls = flags.tls;\n\n" ++
        "    if (tls) return 1;\n    return 2;\n}\n\n" ++
        "pub fn passed_closed(flags: Flags) void {\n    outside.take(flags.tls);\n" ++
        "    outside.take(flags.mode);\n    outside.take(flags.ptr);\n}\n\n" ++
        "pub fn bad_count(flags: Flags) void {\n    outside.take(flags.count);\n}\n\n" ++
        "pub fn bad_open(flags: Flags) void {\n    outside.take(flags.open);\n}\n\n" ++
        "pub fn bad_unreach(flags: Flags) u32 {\n" ++
        "    if (flags.tls) return 1 else unreachable;\n}\n";

    var findings = try testing.analyze(assert_parameters, .zig, source);
    defer findings.deinit();

    if (findings.count() != 3) findings.print();

    try std.testing.expectEqual(@as(u32, 3), findings.count());
    try std.testing.expect(std.mem.find(u8, findings.message(0), "assert flags at") != null);
    try std.testing.expect(std.mem.find(u8, findings.message(1), "assert flags at") != null);
    try std.testing.expect(std.mem.find(u8, findings.message(2), "assert flags at") != null);
}

test "enclosing comptime function, comptime operands, list appends, and nested init paths" {
    const source = "const std = @import(\"std\");\n\n" ++
        "pub const Pair = struct {\n    a: u32,\n};\n\n" ++
        "pub const Holder = struct {\n    list: std.ArrayList([]const u8),\n};\n\n" ++
        "pub const Outer = struct {\n    pub const It = struct {\n" ++
        "        words: []const u32,\n        offset: usize = 0,\n\n" ++
        "        pub fn step(self: *It) void {\n            self.offset += 1;\n        }\n\n" ++
        "        pub fn init(words: []const u32, start: usize) It {\n" ++
        "            return .{ .words = words, .offset = start };\n        }\n\n" ++
        "        pub fn init_strict(start: usize, words: []const u32) It {\n" ++
        "            return .{ .words = words, .offset = start + 1 };\n        }\n    };\n};\n\n" ++
        "pub fn make(comptime handler: fn (u32) void) type {\n    return struct {\n" ++
        "        pub fn run(value: u32) void {\n" ++
        "            handler(value);\n        }\n    };\n}\n\n" ++
        "pub fn add_comptime(comptime a: i32, b: i32) i32 {\n" ++
        "    return (comptime a) + b;\n}\n\n" ++
        "pub fn cmp_comptime(comptime a: i32, b: i32) bool {\n" ++
        "    return (comptime a) == b;\n}\n\n" ++
        "pub fn list_param(list: *std.ArrayList([]const u8), text: []const u8) void {\n" ++
        "    list.appendAssumeCapacity(text);\n}\n\n" ++
        "pub fn list_field(holder: *Holder, gpa: std.mem.Allocator, text: []const u8) !void {\n" ++
        "    try holder.list.append(gpa, text);\n}\n\n" ++
        "pub fn list_struct(list: *std.ArrayList(Pair), pair: Pair) void {\n" ++
        "    list.appendAssumeCapacity(pair);\n}\n\n" ++
        "pub fn list_wide_bad(list: *std.ArrayList(u32), x: u32) void {\n" ++
        "    list.appendAssumeCapacity(x);\n}\n\n" ++
        "pub fn wrap_ok(words: []const u32) Outer.It {\n" ++
        "    return Outer.It.init(words, 0);\n}\n\n" ++
        "pub fn wrap_bad(n: usize) Outer.It {\n" ++
        "    return Outer.It.init_strict(n, &.{});\n}\n";

    var findings = try testing.analyze(assert_parameters, .zig, source);
    defer findings.deinit();

    if (findings.count() != 5) findings.print();

    try std.testing.expectEqual(@as(u32, 5), findings.count());
    try std.testing.expect(std.mem.find(u8, findings.message(0), "assert start at") != null);
    try std.testing.expect(std.mem.find(u8, findings.message(1), "assert start at") != null);
    try std.testing.expect(std.mem.find(u8, findings.message(2), "assert a, b at") != null);
    try std.testing.expect(std.mem.find(u8, findings.message(3), "assert x at") != null);
    try std.testing.expect(std.mem.find(u8, findings.message(4), "assert n at") != null);
}

test "optional struct fields and slice captures taken by address agree locally and remotely" {
    const shapes = "const std = @import(\"std\");\n\n" ++
        "pub const Mapping = struct {\n    link: ?u32,\n};\n\n" ++
        "pub const Node = struct {\n    next: ?*Node,\n};\n\n" ++
        "pub const Walk = struct {\n    head: ?*Node,\n};\n\n" ++
        "fn peek(value: *const u32) bool {\n    return value.* > 3;\n}\n\n" ++
        "pub fn emit(mapping: Mapping) bool {\n    if (mapping.link) |held| {\n" ++
        "        return held > 3;\n    }\n\n    return false;\n}\n\n" ++
        "pub fn has_link(mapping: Mapping) bool {\n    if (mapping.link) |_| return true;\n\n" ++
        "    return false;\n}\n\n" ++
        "pub fn walk_list(walk: Walk) u32 {\n    var total: u32 = 0;\n" ++
        "    var cursor = walk.head;\n\n" ++
        "    while (cursor) |node| : (cursor = node.next) total +%= 1;\n\n" ++
        "    return total;\n}\n\n" ++
        "pub fn bad_opt(mapping: Mapping) u32 {\n" ++
        "    if (mapping.link) |held| return held + 1;\n\n" ++
        "    return 0;\n}\n\n" ++
        "pub fn peek_addr(items: []const u32) u32 {\n    var total: u32 = 0;\n\n" ++
        "    for (items) |item| {\n        if (peek(&item)) total +%= 1;\n    }\n\n" ++
        "    return total;\n}\n\n" ++
        "pub fn peek_ptr(items: []const u32) u32 {\n    var total: u32 = 0;\n\n" ++
        "    for (items) |*item| {\n        if (peek(item)) total +%= 1;\n    }\n\n" ++
        "    return total;\n}\n\n" ++
        "pub fn discard_addr(items: []const u32) void {\n    for (items) |item| {\n" ++
        "        _ = &item;\n        var copy = item;\n        _ = &copy;\n    }\n}\n\n" ++
        "pub fn swap_unlisted(items: []const u32) void {\n    for (items) |item| {\n" ++
        "        var copy = item;\n        std.mem.byteSwapAllFields(u32, &copy);\n    }\n}\n";

    const caller = "const s = @import(\"shapes.zig\");\n\n" ++
        "pub fn c_emit(m: s.Mapping) bool {\n    return s.emit(m);\n}\n\n" ++
        "pub fn c_walk(w: s.Walk) u32 {\n    return s.walk_list(w);\n}\n\n" ++
        "pub fn c_bad_opt(m: s.Mapping) u32 {\n    return s.bad_opt(m);\n}\n\n" ++
        "pub fn c_addr(items: []const u32) u32 {\n    return s.peek_addr(items);\n}\n\n" ++
        "pub fn c_ptr(items: []const u32) u32 {\n    return s.peek_ptr(items);\n}\n\n" ++
        "pub fn c_discard(items: []const u32) void {\n    s.discard_addr(items);\n}\n\n" ++
        "pub fn c_swap(items: []const u32) void {\n    s.swap_unlisted(items);\n}\n";

    const files = [_]Source{.{ .data = shapes, .name = "shapes.zig" }};
    var remote = try imported_findings(&files, caller);
    defer remote.deinit();

    var local = try testing.analyze(assert_parameters, .zig, shapes);
    defer local.deinit();

    if (remote.count() != 2) remote.print();
    if (local.count() != 2) local.print();

    try std.testing.expectEqual(@as(u32, 2), remote.count());
    try std.testing.expectEqual(@as(u32, 2), local.count());
    try std.testing.expect(std.mem.find(u8, remote.message(0), "assert m at") != null);
    try std.testing.expect(std.mem.find(u8, remote.message(1), "assert items at") != null);
    try std.testing.expect(std.mem.find(u8, local.message(0), "assert mapping at") != null);
    try std.testing.expect(std.mem.find(u8, local.message(1), "assert items at") != null);
}

test "zig @call judges each tuple field as the corresponding callee argument" {
    const source =
        \\const std = @import("std");
        \\const assert = std.debug.assert;
        \\
        \\fn accept_all(value: u32) bool {
        \\    return value == 0;
        \\}
        \\
        \\fn refuses_zero(value: u32) u32 {
        \\    assert(value != 0);
        \\    return 10 / value;
        \\}
        \\
        \\pub fn direct(value: u32) bool {
        \\    return accept_all(value);
        \\}
        \\
        \\pub fn through_call(value: u32) bool {
        \\    return @call(.auto, accept_all, .{value});
        \\}
        \\
        \\pub fn through_call_refused(value: u32) u32 {
        \\    return @call(.auto, refuses_zero, .{value});
        \\}
        \\
        \\pub fn through_call_arith(value: u32) bool {
        \\    return @call(.auto, accept_all, .{value + 1});
        \\}
        \\
        \\pub fn builtin_comptime(
        \\    comptime C: type,
        \\    context: C,
        \\    items: []const u32,
        \\    comptime less: fn (C, u32) bool,
        \\) bool {
        \\    assert(items.len >= 1);
        \\    return @call(.auto, less, .{ context, items[0] });
        \\}
        \\
    ;

    var findings = try testing.analyze(assert_parameters, .zig, source);
    defer findings.deinit();

    if (findings.count() != 2) findings.print();

    try std.testing.expectEqual(@as(u32, 2), findings.count());
    try std.testing.expect(std.mem.find(u8, findings.message(0), "assert value at") != null);
    try std.testing.expect(std.mem.find(u8, findings.message(1), "assert value at") != null);
}
