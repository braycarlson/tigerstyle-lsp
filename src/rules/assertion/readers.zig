const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const assert_side_effects = @import("assert_side_effects.zig");
const scan = scylla.scan;
const support = @import("../support.zig");
const testing = @import("../testing.zig");
const writes = @import("writes.zig");
const Call = scylla.View.Call;
const Context = @import("../context.zig");
const Function = scylla.Calls.Function;
const Language = scylla.Language;
const Site = writes.Site;
const TokenRange = Context.TokenRange;
const View = scylla.View;

pub const Readers = struct {
    count: u32,
    entries: [entry_count_max]Entry,

    const Entry = struct { alone: bool, node: u32, reads: bool };
    const Subject = struct { alone: bool, function: *const Function };
    pub const empty: Readers = .{ .count = 0, .entries = undefined };

    pub fn includes(readers: *Readers, context: *const Context, index: u32) bool {
        assert(index + 1 < context.tokens.len);
        assert(context.tokens[index].kind == .identifier);

        if (context.front.language != .zig) return false;

        const name = context.text(context.tokens[index]);
        const namesake = context.tables.function_of(name) orelse return false;

        if (call_at(context, index)) |call| {
            if (writes.function_called(context, call)) |called| {
                return readers.judge(context, .{ .alone = true, .function = called });
            }

            if (leaves_the_file(context, call)) return false;
        }

        return readers.judge(context, .{ .alone = false, .function = namesake });
    }

    fn judge(readers: *Readers, context: *const Context, subject: Subject) bool {
        const node = subject.function.node;

        assert(node < context.front.node_count());

        for (readers.entries[0..@min(readers.count, entry_count_max)]) |entry| {
            if (entry.alone != subject.alone) continue;
            if (entry.node == node) return entry.reads;
        }

        const reads = if (subject.alone)
            only_reads(context, subject.function)
        else
            namesakes_only_read(context, subject.function.name.text(context.source));

        readers.entries[readers.count % entry_count_max] = .{
            .alone = subject.alone,
            .node = node,
            .reads = reads,
        };

        readers.count += 1;

        return reads;
    }
};

const Walk = struct {
    count: u32,
    functions: [walk_count_max]*const Function,

    fn starting_at(function: *const Function) Walk {
        var walk: Walk = .{ .count = 0, .functions = undefined };
        const added = walk.add(function);

        assert(added);
        assert(walk.count == 1);

        return walk;
    }

    fn add(walk: *Walk, function: *const Function) bool {
        assert(walk.count <= walk_count_max);

        for (walk.functions[0..walk.count]) |held| {
            if (held == function) return true;
        }

        if (walk.count == walk_count_max) return false;

        walk.functions[walk.count] = function;
        walk.count += 1;

        return true;
    }
};

const alias_count_max: u32 = 4;
const assembly_word = "asm";
const builtin_sigil = '@';
const computing_namespaces = [_][]const u8{ "ascii", "enums", "math", "mem", "meta", "simd" };
const entry_count_max: u32 = 64;
const standard_prefix = "std.";
const unresolved_builtins = [_][]const u8{ "@call", "@wasmMemoryGrow" };
const walk_count_max: u32 = 64;

const standard_writers = [_][]const u8{
    "allocLowerString",
    "allocUpperString",
    "byteSwap",
    "byteSwapAligned",
    "byteSwapAllElements",
    "collapseRepeats",
    "collapseRepeatsLen",
    "concat",
    "concatMaybeSentinel",
    "concatWithSentinel",
    "copySentinel",
    "copySentinelInclusive",
    "join",
    "joinZ",
    "lowerString",
    "printSentinel",
    "replace",
    "replaceOwned",
    "replaceScalar",
    "upperString",
    "writePackedInt",
    "writeVarPackedInt",
};

fn call_at(context: *const Context, index: u32) ?Call {
    assert(index + 1 < context.tokens.len);

    const offset = context.tokens[index].offset;
    var current = writes.owner_at(context, context.tokens[index + 1].offset) orelse return null;

    for (0..6) |_| {
        if (current.as_call()) |call| {
            if (call.name_token()) |named| {
                if (context.front_token(named).offset == offset) return call;
            }
        }

        current = current.parent() orelse return null;
    }

    return null;
}

fn leaves_the_file(context: *const Context, call: Call) bool {
    assert(call.view.category() == .call);

    const callee = call.callee() orelse return false;
    var head = callee.token_start();

    if (call.receiver()) |receiver| {
        if (context.tables.receiver_type_of(&.{ .node = call.view, .receiver = receiver })) |held| {
            head = context.lexer_index_from(offset_of(context, held));
        }
    }

    for (0..alias_count_max) |_| {
        const token = context.tokens[head];
        if (token.is_keyword(.import)) return true;
        if (token.kind != .identifier) return false;

        const value = writes.value_of(context, token.span()) orelse return false;
        if (value.as_container() != null) return false;

        head = name_first_in(context, value) orelse return false;
    }

    return false;
}

fn offset_of(context: *const Context, text: []const u8) u32 {
    assert(text.len > 0);
    assert(text.len <= context.source.len);

    const offset = @intFromPtr(text.ptr) - @intFromPtr(context.source.ptr);

    assert(offset + text.len <= context.source.len);

    return @intCast(offset);
}

fn name_first_in(context: *const Context, view: View) ?u32 {
    assert(view.token_end() <= context.tokens.len);

    const first = for (view.token_start()..view.token_end()) |index| {
        const token = context.tokens[index];
        if (token.kind == .identifier) break index;
        if (token.is_keyword(.import)) break index;
    } else return null;

    assert(first < context.tokens.len);

    return @intCast(first);
}

fn namesakes_only_read(context: *const Context, name: []const u8) bool {
    assert(name.len > 0);

    var found = false;
    var namesakes = context.nodes().nodes_of(&.{ .category = .function, .name = name });

    for (0..context.front.node_count()) |_| {
        const function = namesakes.next() orelse break;
        const declared = context.tables.function_at(function.index()) orelse return false;
        if (!only_reads(context, declared)) return false;

        found = true;
    }

    return found;
}

fn only_reads(context: *const Context, function: *const Function) bool {
    assert(function.node < context.front.node_count());

    if (!takes_a_parameter(context, function)) return false;

    var walk: Walk = .starting_at(function);

    for (0..walk_count_max) |position| {
        if (position == walk.count) return true;

        const held = walk.functions[position];
        if (held.@"comptime") continue;
        if (!reads_in_zig(context, &walk, held)) return false;
    }

    return true;
}

fn takes_a_parameter(context: *const Context, held: *const Function) bool {
    assert(held.node < context.front.node_count());

    const function = context.view(held.node).as_function() orelse return false;
    var parameters = function.parameters();

    return parameters.next() != null;
}

fn reads_in_zig(context: *const Context, walk: *Walk, held: *const Function) bool {
    assert(context.front.language == .zig);
    assert(walk.count > 0);

    const function = context.view(held.node).as_function() orelse return false;
    const body = function.body() orelse return false;
    if (takes_a_pointer(context, function)) return false;

    const range: TokenRange = .{ .end = body.token_end(), .start = body.token_start() };

    for (range.start..range.end) |index| {
        const site: Site = .{ .arguments = range, .index = @intCast(index) };
        if (writes.span_at(context, site) != null) return false;
        if (std.mem.eql(u8, context.text(context.tokens[index]), assembly_word)) return false;
    }

    var calls = support.calls_within(context, body.span());

    for (0..calls.remaining) |_| {
        const call = calls.next() orelse break;
        if (!reads_by_a_call(context, walk, range, call)) return false;
    }

    return true;
}

fn takes_a_pointer(context: *const Context, function: View.Function) bool {
    assert(context.front.language == .zig);
    assert(function.view.category() == .function);

    var parameters = function.parameters();

    for (0..parameters.remaining) |_| {
        const parameter = parameters.next() orelse return false;
        const spelled = parameter.type_of orelse return true;
        if (writes.points_at_a_variable(context, spelled)) return true;
    }

    return true;
}

fn reads_by_a_call(context: *const Context, walk: *Walk, body: TokenRange, view: View) bool {
    assert(view.category() == .call);
    assert(body.start < body.end);

    const call = view.as_call() orelse return false;
    const index = call.name_token() orelse return false;
    const name = context.text(context.tokens[index]);
    const site: Site = .{ .arguments = body, .index = index };

    if (context.tokens[index].is_keyword(.assert)) return true;

    if (name[0] == builtin_sigil) {
        if (support.is_mutating_name(context, name)) return writes.changes_a_local(context, site);
        return !scan.word_in(&unresolved_builtins, name);
    }

    if (writes.function_called(context, call)) |called| return walk.add(called);
    if (computes(context, call)) return true;
    if (!writes.changes_a_local(context, site)) return false;
    return iterates_a_computed_value(context, index);
}

fn computes(context: *const Context, call: Call) bool {
    assert(call.view.category() == .call);

    const callee = call.callee() orelse return false;
    var path = callee.text(context.source);

    for (0..alias_count_max) |_| {
        if (std.mem.findScalarLast(u8, path, '.')) |separator| {
            const name = path[separator + 1 ..];
            if (name.len == 0) return false;
            if (separator == 0) return false;
            if (scan.word_in(&standard_writers, name)) return false;
            if (support.is_mutating_name(context, name)) return false;
            return names_a_computing_namespace(context, path[0..separator]);
        }

        const target = context.tables.alias_of(path) orelse return false;

        path = context.span_text(target);
    }

    return false;
}

fn names_a_computing_namespace(context: *const Context, path: []const u8) bool {
    assert(path.len > 0);

    var held = path;

    for (0..alias_count_max) |_| {
        assert(held.len <= context.source.len);

        if (std.mem.cutPrefix(u8, held, standard_prefix)) |namespace| {
            return scan.word_in(&computing_namespaces, namespace);
        }

        const target = context.tables.alias_of(held) orelse return false;

        held = context.span_text(target);
    }

    return false;
}

fn iterates_a_computed_value(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    if (index < 2) return false;
    if (!context.tokens[index - 1].is_punctuation(.dot)) return false;

    const value = writes.value_of(context, context.tokens[index - 2].span()) orelse return false;
    const call = value.as_call() orelse return false;

    return computes(context, call);
}

test "a zig function that takes a value reads only when its body does" {
    inline for (zig_writing_test) |body| {
        try expect_count(.zig, zig_opening_test ++ body ++ zig_closing_test, 1);
    }

    inline for (zig_reading_test) |body| {
        try expect_count(.zig, zig_opening_test ++ body ++ zig_closing_test, 0);
    }
}

const zig_opening_test = "const std = @import(\"std\");\nconst assert = std.debug.assert;\n" ++
    "const foreign = @import(\"foreign.zig\");\nconst math = std.math;\n" ++
    "const readInt = std.mem.readInt;\n\nvar total: u32 = 0;\n\n" ++
    "fn PairType(comptime T: type) type {\n    return struct {\n        left: T,\n\n" ++
    "        fn clear(pair: *@This()) void {\n            pair.left = 0;\n" ++
    "        }\n    };\n}\n\n" ++
    "const Filter = struct {\n    bytes: []u8,\n    count: u32 = 0,\n\n" ++
    "    fn first(filter: Filter, limit: u32) u8 {\n" ++
    "        if (limit == 0) return filter.bytes[0];\n\n" ++
    "        return filter.first(limit - 1);\n    }\n\n" ++
    "    fn rest(filter: Filter) []u8 {\n        return filter.bytes[1..];\n    }\n\n" ++
    "    fn slot_at(filter: Filter, index: usize) *u8 {\n" ++
    "        return &filter.bytes[index];\n    }\n\n" ++
    "    fn zero(filter: Filter) void {\n        filter.bytes[0] = 0;\n    }\n\n" ++
    "    fn reset(filter: Filter) bool {\n        ";

const zig_closing_test = "\n\n        return filter.bytes.len > 0;\n    }\n};\n\n" ++
    "fn check(filter: Filter) void {\n    assert(filter.reset());\n}\n";

const zig_writing_test = [_][]const u8{
    "filter.bytes[0] = 0;",
    "@memset(filter.bytes, 0);",
    "filter.slot_at(1).* = 9;",
    "const slot = filter.slot_at(1); slot.* = 9;",
    "for (filter.bytes) |*slot| slot.* = 0;",
    "var tail = filter.rest(); tail[0] = 9; tail = tail[1..];",
    "var tail = std.mem.sliceAsBytes(filter.bytes); tail[0] = 9; tail = tail[1..];",
    "var tail = filter.rest(); @memset(tail, 9); tail = tail[1..];",
    "std.mem.swap(u8, &filter.bytes[0], &filter.bytes[1]);",
    "std.mem.replaceScalar(u8, filter.bytes, 3, 7);",
    "filter.zero();",
    "Filter.zero(filter);",
    "@call(.auto, Filter.zero, .{filter});",
    "total += 1;",
    "foreign.clear(filter.bytes);",
    "var writer: foreign.Writer = .{ .bytes = filter.bytes }; writer.append(9);",
};

const zig_reading_test = [_][]const u8{
    "if (filter.bytes.len == 0) return false;",
    "var copy = filter; copy.count += 1; if (copy.count == 0) return false;",
    "var words: [2]u16 = undefined; for (&words, 0..) |*word, index| word.* = @intCast(index);",
    "var words = [_]u16{ 1, 2 }; const last = &words[1]; last.* = 3;",
    "var words: [2]u16 = undefined; @memset(&words, 0);",
    "var words = std.mem.tokenizeScalar(u8, filter.bytes, 1); while (words.next()) |_| {}",
    "const size = std.mem.readInt(u16, filter.bytes[0..2], .little); assert(size > 0);",
    "if (readInt(u16, filter.bytes[0..2], .little) > math.maxInt(u16)) return false;",
    "if (filter.first(4) == 0) return false;",
    "if (filter.rest().len == 0) return false;",
    "const pair: PairType(u32) = .{ .left = 1 }; if (pair.left == 0) return false;",
    "var sum: u32 = 0; for (filter.bytes) |byte| sum += byte; if (sum == 0) return false;",
};

test "a zig function that passes an interface or a handle on is a mutation" {
    const functions = [_][]const u8{
        "fn next(held: Held, allocator: std.mem.Allocator) u32 {\n" ++
            "    allocator.free(held.bytes);\n\n    return 1;\n}",
        "fn next(held: Held, random: std.Random) u32 {\n" ++
            "    return random.uintLessThan(u32, held.count);\n}",
        "fn next(held: Held, io: std.Io) u32 {\n    return foreign.wait(io, held.count);\n}",
        "fn next(held: Held) u32 {\n    return held.random.int(u32);\n}",
        "fn next(held: Held) u32 {\n    return foreign.step(held.handle);\n}",
        "fn next(held: *const Held) u32 {\n    return held.handle.advance();\n}",
        "fn next(held: Held) u32 {\n    return held.vtable.next(held.handle);\n}",
        "fn next(held: Held) u32 {\n    assert(held.count > 0);\n\n" ++
            "    return asm volatile (\"nop\"\n        : [ret] \"=r\" (-> u32),\n    );\n}",
    };

    const call = "\n\nfn check(held: Held) void {\n    assert(next(held) == 1);\n}\n";

    inline for (functions) |function| {
        try expect_count(.zig, function ++ call, 1);
    }
}

test "a bare zig call is judged by the function it names" {
    const functions = "fn next(order: Order) Order {\n" ++
        "    return if (order == .gt) .lt else .gt;\n}\n\n" ++
        "const Iterator = struct {\n    position: u32,\n\n" ++
        "    fn next(iterator: *Iterator) u32 {\n        iterator.position += 1;\n\n" ++
        "        return iterator.position;\n    }\n};\n\n" ++
        "fn check(order: Order, held: anytype) void {\n";

    try expect_count(.zig, functions ++ "    assert(next(order) == .lt);\n}\n", 0);
    try expect_count(.zig, functions ++ "    assert(held.next() == 1);\n}\n", 1);
}

test "a zig call that leaves the file is not judged by a namesake" {
    const functions = "const std = @import(\"std\");\nconst mem = std.mem;\n" ++
        "const Words = mem.TokenIterator(u8, .scalar);\n\n" ++
        "const Pair = struct {\n    left: u32,\n    right: u32,\n\n" ++
        "    fn next(pair: Pair) u32 {\n        return pair.left + 1;\n    }\n\n" ++
        "    fn swap(pair: Pair) Pair {\n" ++
        "        return .{ .left = pair.right, .right = pair.left };\n    }\n};\n\n" ++
        "const Held = struct {\n    words: Words,\n};\n\n";

    const leaving = [_][]const u8{
        "fn check(left: *u32, right: *u32) void {\n    assert(mem.swap(u32, left, right) == {});",
        "fn check(words: *Words) void {\n    assert(words.next() == null);",
        "fn check(held: *Held) void {\n    assert(held.words.next() == null);",
        "fn check(text: []const u8) void {\n    var words = mem.tokenizeScalar(u8, text, ' ');\n" ++
            "    assert(words.next() == null);",
        "fn check(left: *u32, right: *u32) void {\n" ++
            "    assert(@import(\"std\").mem.swap(u32, left, right) == {});",
    };

    inline for (leaving) |function| {
        try expect_count(.zig, functions ++ function ++ "\n}\n", 1);
    }

    const staying = "fn check(pair: Pair, pairs: []const Pair) void {\n" ++
        "    assert(pair.next() == 1);\n    assert(pairs[0].next() == 1);\n" ++
        "    assert(Pair.swap(pair).left == 1);\n}\n";

    try expect_count(.zig, functions ++ staying, 0);
}

fn expect_count(language: Language, source: []const u8, count: u32) !void {
    assert(language.lexes());
    assert(source.len > 0);

    var findings = try testing.analyze(assert_side_effects, language, source);
    defer findings.deinit();

    if (findings.count() != count) {
        std.debug.print("{s}\n", .{source});
        findings.print();
    }

    try std.testing.expectEqual(count, findings.count());
}
