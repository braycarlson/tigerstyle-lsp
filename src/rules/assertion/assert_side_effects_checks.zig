const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const assert_side_effects = @import("assert_side_effects.zig");
const scan = scylla.scan;
const odin_writers = @import("odin_writers.zig");
const testing = @import("../testing.zig");
const writes = @import("writes.zig");
const Call = scylla.View.Call;
const Context = @import("../context.zig");
const GoView = scylla.go.View;
const JsView = scylla.javascript.View;
const Language = scylla.Language;
const View = scylla.View;

const console_methods = [_][]const u8{
    "clear",
    "count",
    "countReset",
    "debug",
    "dir",
    "error",
    "info",
    "log",
    "table",
    "time",
    "timeEnd",
    "timeLog",
    "trace",
    "warn",
};

const atomics_contextual = [_][]const u8{ "and", "or", "sub", "wait", "xor" };
const fresh_depth_max: u32 = 8;

const go_slices_allocators = [_][]const u8{
    "Clone",
    "Collect",
    "Concat",
    "Repeat",
    "Sorted",
    "SortedFunc",
    "SortedStableFunc",
};

const js_fresh_constructors = [_][]const u8{
    "Array",
    "ArrayBuffer",
    "BigInt64Array",
    "BigUint64Array",
    "DataView",
    "Float32Array",
    "Float64Array",
    "FormData",
    "Headers",
    "Int16Array",
    "Int32Array",
    "Int8Array",
    "Map",
    "Set",
    "URLSearchParams",
    "Uint16Array",
    "Uint32Array",
    "Uint8Array",
    "Uint8ClampedArray",
    "WeakMap",
    "WeakSet",
};

const js_fresh_factories = [_][]const u8{
    "Array",
    "Array.from",
    "Array.of",
    "JSON.parse",
    "Object.entries",
    "Object.getOwnPropertyNames",
    "Object.getOwnPropertySymbols",
    "Object.keys",
    "Object.values",
    "Reflect.ownKeys",
    "structuredClone",
};

const js_fresh_methods = [_][]const u8{
    "concat",
    "entries",
    "filter",
    "flat",
    "flatMap",
    "keys",
    "map",
    "match",
    "matchAll",
    "slice",
    "split",
    "toReversed",
    "toSorted",
    "toSpliced",
    "values",
};

const js_fresh_chained_mutators = [_][]const u8{
    "add",
    "copyWithin",
    "fill",
    "pop",
    "push",
    "reverse",
    "set",
    "shift",
    "sort",
    "splice",
    "unshift",
};

const python_join_types = [_][]const u8{
    "JoinableQueue",
    "LifoQueue",
    "Pool",
    "PriorityQueue",
    "Process",
    "ProcessPool",
    "Queue",
    "SimpleQueue",
    "TaskGroup",
    "Thread",
    "ThreadPool",
};

const python_queue_types = [_][]const u8{
    "JoinableQueue",
    "LifoQueue",
    "PriorityQueue",
    "Queue",
    "SimpleQueue",
};

const rust_fresh_adapters = [_][]const u8{
    "by_ref",
    "chain",
    "cloned",
    "copied",
    "cycle",
    "enumerate",
    "filter",
    "filter_map",
    "flat_map",
    "flatten",
    "fuse",
    "inspect",
    "into_iter",
    "map",
    "peekable",
    "rev",
    "skip",
    "skip_while",
    "step_by",
    "take",
    "take_while",
    "zip",
};

const rust_fresh_constructors = [_][]const u8{
    "from",
    "from_iter",
    "new",
    "with_capacity",
};

const rust_fresh_container_types = [_][]const u8{
    "BTreeMap",
    "BTreeSet",
    "BinaryHeap",
    "Box",
    "Cell",
    "HashMap",
    "HashSet",
    "LinkedList",
    "RefCell",
    "String",
    "Vec",
    "VecDeque",
};

const rust_fresh_macros = [_][]const u8{ "format", "vec" };

const rust_fresh_methods = [_][]const u8{
    "bytes",
    "char_indices",
    "chars",
    "chunks",
    "chunks_exact",
    "clone",
    "iter",
    "iter_mut",
    "keys",
    "lines",
    "match_indices",
    "matches",
    "rchunks",
    "rchunks_exact",
    "rmatches",
    "rsplit",
    "rsplitn",
    "split",
    "split_ascii_whitespace",
    "split_inclusive",
    "split_terminator",
    "split_whitespace",
    "splitn",
    "to_owned",
    "to_string",
    "to_vec",
    "values",
    "windows",
};

const rust_fresh_iterator_factories = [_][]const u8{ "empty", "from_fn", "once", "repeat" };
const zig_random_contextual = [_][]const u8{ "boolean", "bytes", "float", "int" };
const zig_sort_contextual = [_][]const u8{ "block", "heap" };

pub fn contextual_mutation(
    context: *const Context,
    index: u32,
    name: []const u8,
) bool {
    assert(index < context.tokens.len);
    assert(name.len > 0);

    return switch (context.front.language) {
        .zig => zig_contextual_mutation(context, index, name),
        .odin => odin_writers.writes(context, index, name),
        .python => python_contextual_mutation(context, index, name),
        else => false,
    };
}

pub fn js_contextual_mutation(context: *const Context, call: Call, name: []const u8) bool {
    assert(call.view == .javascript);
    assert(name.len > 0);

    const receiver = assert_side_effects.js_call_receiver(call) orelse return false;
    const target = scan.trim_ascii(receiver.text(context.source));

    if (std.mem.eql(u8, target, "console")) return scan.word_in(&console_methods, name);
    if (std.mem.eql(u8, target, "Atomics")) return scan.word_in(&atomics_contextual, name);
    return false;
}

pub fn js_mutates_a_fresh_value(context: *const Context, call: Call, name: []const u8) bool {
    assert(call.view == .javascript);
    assert(name.len > 0);

    if (std.mem.eql(u8, name, "assign")) {
        const receiver = assert_side_effects.js_call_receiver(call) orelse return false;
        if (!std.mem.eql(u8, scan.trim_ascii(receiver.text(context.source)), "Object")) {
            return false;
        }

        var arguments = call.arguments();
        const first = arguments.next() orelse return false;
        if (first != .javascript) return false;
        return js_expression_is_fresh(context, first.javascript, 0);
    }

    if (!scan.word_in(&js_fresh_chained_mutators, name)) return false;

    const receiver = assert_side_effects.js_call_receiver(call) orelse return false;
    if (receiver != .javascript) return false;
    return js_expression_is_fresh(context, receiver.javascript, 0);
}

pub fn rust_mutates_a_fresh_value(context: *const Context, index: u32) bool {
    assert(context.front.language == .rust);
    assert(index < context.tokens.len);

    const tokens = context.tokens;
    if (index < 2) return false;
    if (!tokens[index - 1].is_punctuation(.dot)) return false;
    if (tokens[index - 1].length != 1) return false;
    return rust_tokens_fresh(context, index - 2);
}

pub fn go_mutates_a_fresh_value(context: *const Context, call: Call, name: []const u8) bool {
    assert(context.front.language == .go);
    assert(call.view == .go);

    if (!std.mem.eql(u8, name, "append")) return false;
    if (call.receiver() != null) return false;

    var arguments = call.arguments();
    const first = arguments.next() orelse return false;
    if (first != .go) return false;
    return go_slice_is_fresh(context, first.go, 0);
}

fn zig_contextual_mutation(context: *const Context, index: u32, name: []const u8) bool {
    assert(context.front.language == .zig);
    assert(index < context.tokens.len);
    assert(name.len > 0);

    if (scan.word_in(&zig_sort_contextual, name)) {
        return zig_sort_namespace_call(context, index);
    }

    if (!scan.word_in(&zig_random_contextual, name)) return false;

    const call = call_at_offset(context, index) orelse return false;
    const receiver = call.receiver() orelse return false;

    return zig_receiver_is_random(context, call, receiver);
}

fn zig_sort_namespace_call(context: *const Context, index: u32) bool {
    assert(context.front.language == .zig);
    assert(index < context.tokens.len);

    const call = call_at_offset(context, index) orelse return false;
    const callee = call.callee() orelse return false;
    const text = scan.trim_ascii(callee.text(context.source));
    const dot = std.mem.findScalarLast(u8, text, '.') orelse return false;
    var prefix = scan.trim_ascii(text[0..dot]);

    for (0..4) |_| {
        if (std.mem.eql(u8, prefix, "std.sort")) return true;
        if (std.mem.eql(u8, prefix, "sort")) return true;

        const alias = context.tables.alias_of(prefix) orelse return false;

        prefix = scan.trim_ascii(context.span_text(alias));
    }

    return false;
}

fn zig_receiver_is_random(context: *const Context, call: Call, receiver: View) bool {
    assert(context.front.language == .zig);
    assert(receiver.span().end() <= context.source.len);
    assert(call.view.span().end() <= context.source.len);

    if (receiver.as_call()) |inner| {
        if (inner.name_token()) |named| {
            if (std.mem.eql(u8, context.front_text(named), "random")) return true;
        }
    }

    if (context.tables.receiver_type_of(&.{ .node = call.view, .receiver = receiver })) |typed| {
        const clean = scan.trim_ascii(typed);
        if (std.mem.eql(u8, clean, "Random")) return true;
        if (std.mem.endsWith(u8, clean, ".Random")) return true;
    }

    if (assert_side_effects.zig_receiver_type(context, call, receiver)) |typed| {
        if (std.mem.eql(u8, typed, "Random")) return true;
        if (std.mem.endsWith(u8, typed, ".Random")) return true;
    }

    if (receiver != .zig) return false;
    if (receiver.zig.kind() != .identifier_node) return false;

    const value = writes.value_of(context, receiver.span()) orelse return false;
    const inner = value.as_call() orelse return false;
    const named = inner.name_token() orelse return false;

    return std.mem.eql(u8, context.front_text(named), "random");
}

fn python_contextual_mutation(context: *const Context, index: u32, name: []const u8) bool {
    assert(context.front.language == .python);
    assert(index < context.tokens.len);

    const is_join = std.mem.eql(u8, name, "join");

    if (!is_join) {
        const is_get = std.mem.eql(u8, name, "get");
        if (!is_get) return false;
    }

    const call = call_at_offset(context, index) orelse return false;
    const receiver = call.receiver() orelse return false;
    if (receiver != .python) return false;
    if (receiver.python.kind() == .constant) return false;
    if (receiver.python.kind() == .joined_str) return false;

    if (is_join) {
        if (call.arguments().count() == 0) return true;
        return python_receiver_matches(context, receiver, &python_join_types);
    }

    return python_receiver_matches(context, receiver, &python_queue_types);
}

fn python_receiver_matches(
    context: *const Context,
    receiver: View,
    types: []const []const u8,
) bool {
    assert(context.front.language == .python);
    assert(types.len > 0);
    assert(receiver.span().end() <= context.source.len);

    if (receiver.as_call()) |inner| {
        if (inner.name_token()) |named| {
            if (scan.word_listed(types, context.front_text(named))) return true;
        }
    }

    if (writes.value_of(context, receiver.span())) |value| {
        if (value.as_call()) |inner| {
            if (inner.name_token()) |named| {
                if (scan.word_listed(types, context.front_text(named))) return true;
            }
        }
    }

    const bindings = context.front.bindings();
    const reference = bindings.reference_bound_named(receiver.span()) orelse return false;

    const bound = switch (bindings.reference_at(reference).resolution) {
        .bound => |index| bindings.at(index),
        else => return false,
    };

    if (bound.node >= context.front.node_count()) return false;

    const owner = context.view(bound.node);
    const typed = owner.type_of() orelse return false;
    const text = scan.trim_ascii(typed.text(context.source));
    const head = text[0 .. std.mem.findScalar(u8, text, '[') orelse text.len];
    const dot = std.mem.findScalarLast(u8, head, '.');
    const leaf = if (dot) |position| head[position + 1 ..] else head;

    return scan.word_listed(types, scan.trim_ascii(leaf));
}

fn js_expression_is_fresh(context: *const Context, start: JsView, depth: u32) bool {
    assert(start.node < start.node_count());
    assert(depth <= fresh_depth_max);

    var current = start;

    for (0..fresh_depth_max) |_| {
        current = js_unwrap(current);

        switch (current.kind()) {
            .array, .object => return true,
            .new_expression => {
                const callee = current.child_first() orelse return false;
                const text = scan.trim_ascii(callee.text(context.source));

                return scan.word_in(&js_fresh_constructors, text);
            },
            .call_expression => {
                const call = (View{ .javascript = current }).as_call() orelse return false;
                const callee = call.callee() orelse return false;
                const callee_text = scan.trim_ascii(callee.text(context.source));
                if (scan.word_in(&js_fresh_factories, callee_text)) return true;

                const name = assert_side_effects.js_call_name_text(context, call) orelse {
                    return false;
                };

                const receiver = assert_side_effects.js_call_receiver(call) orelse return false;
                if (scan.word_in(&js_fresh_methods, name)) return true;
                if (!scan.word_in(&js_fresh_chained_mutators, name)) return false;
                if (receiver != .javascript) return false;

                current = receiver.javascript;

                continue;
            },
            else => return false,
        }
    }

    return false;
}

fn js_unwrap(node: JsView) JsView {
    assert(node.node < node.node_count());

    var current = node;

    for (0..fresh_depth_max) |_| {
        switch (current.kind()) {
            .as_expression,
            .non_null_expression,
            .parenthesized_expression,
            .satisfies_expression,
            => current = current.child_first() orelse return current,
            .type_assertion => current = current.children().last() orelse return current,
            else => return current,
        }
    }

    return current;
}

fn rust_tokens_fresh(context: *const Context, start: u32) bool {
    assert(context.front.language == .rust);
    assert(start < context.tokens.len);

    const tokens = context.tokens;
    var end = start;

    for (0..fresh_depth_max) |_| {
        const token = tokens[end];
        if (token.is_punctuation(.bracket_close)) return rust_bracket_is_fresh(context, end);
        if (token.kind == .block_end) return rust_brace_macro_is_fresh(context, end);
        if (!token.is_punctuation(.paren_close)) return false;

        const open = context.pairs.open_of(end) orelse return false;

        if (open == 0) {
            if (end <= open + 1) return false;
            if (rust_group_is_a_range(context, .{ .close = end, .open = open })) return true;

            end -= 1;

            continue;
        }

        if (tokens[open - 1].is_punctuation(.bang)) {
            return rust_macro_before_is_fresh(context, open - 1);
        }

        const name_index = rust_skip_turbofish(context, open - 1);

        if (tokens[name_index].kind != .identifier) {
            if (end <= open + 1) return false;
            if (rust_group_is_a_range(context, .{ .close = end, .open = open })) return true;

            end -= 1;

            continue;
        }

        const callee = context.text(tokens[name_index]);

        if (name_index >= 2) {
            if (tokens[name_index - 1].is_punctuation(.dot)) {
                if (tokens[name_index - 1].length != 1) return false;
                if (scan.word_in(&rust_fresh_methods, callee)) return true;

                const chains = scan.word_in(&rust_fresh_adapters, callee) or
                    std.mem.eql(u8, callee, "collect");
                if (!chains) return false;

                end = name_index - 2;

                continue;
            }
        }

        if (name_index >= 2) {
            if (context.is_path_separator(tokens[name_index - 1])) {
                return rust_path_call_is_fresh(context, name_index, callee);
            }
        }

        return false;
    }

    return false;
}

fn rust_group_is_a_range(context: *const Context, bounds: struct { close: u32, open: u32 }) bool {
    assert(context.front.language == .rust);
    assert(bounds.open < bounds.close);

    var depth: u32 = 0;

    for (context.tokens[bounds.open + 1 .. bounds.close]) |token| {
        if (token.opens_a_group_or_block()) {
            depth += 1;

            continue;
        }

        if (token.closes_a_group_or_block()) {
            depth -|= 1;

            continue;
        }

        if (depth > 0) continue;

        const text = context.text(token);
        if (std.mem.eql(u8, text, "..")) return true;
        if (std.mem.eql(u8, text, "..=")) return true;
    }

    return false;
}

fn rust_bracket_is_fresh(context: *const Context, close: u32) bool {
    assert(context.front.language == .rust);
    assert(close < context.tokens.len);

    const tokens = context.tokens;
    const open = context.pairs.open_of(close) orelse return false;

    if (open >= 2) {
        if (tokens[open - 1].is_punctuation(.bang)) {
            return rust_macro_before_is_fresh(context, open - 1);
        }
    }

    if (open == 0) return true;
    return !tokens[open - 1].ends_a_value();
}

fn rust_brace_macro_is_fresh(context: *const Context, close: u32) bool {
    assert(context.front.language == .rust);
    assert(close < context.tokens.len);

    const open = context.pairs.open_of(close) orelse return false;
    if (open < 2) return false;
    if (!context.tokens[open - 1].is_punctuation(.bang)) return false;
    return rust_macro_before_is_fresh(context, open - 1);
}

fn rust_macro_before_is_fresh(context: *const Context, bang: u32) bool {
    assert(context.front.language == .rust);
    assert(bang < context.tokens.len);

    if (bang == 0) return false;

    const name_token = context.tokens[bang - 1];
    if (name_token.kind != .identifier) return false;
    return scan.word_in(&rust_fresh_macros, context.text(name_token));
}

fn rust_skip_turbofish(context: *const Context, end: u32) u32 {
    assert(context.front.language == .rust);
    assert(end < context.tokens.len);

    const tokens = context.tokens;
    const text_first = context.text(tokens[end]);
    const closes_angle = text_first.len > 0 and
        (std.mem.eql(u8, text_first, ">") or std.mem.eql(u8, text_first, ">>"));
    if (!closes_angle) return end;

    var depth: u32 = @intCast(text_first.len);
    var cursor = end;

    for (0..64) |_| {
        if (cursor == 0) return end;

        cursor -= 1;

        const text = context.text(tokens[cursor]);
        const closes_generics = std.mem.eql(u8, text, ">") or std.mem.eql(u8, text, ">>");

        if (closes_generics) {
            depth += @intCast(text.len);

            continue;
        }

        if (std.mem.eql(u8, text, "<")) {
            depth -|= 1;

            if (depth == 0) {
                const separated = cursor >= 2 and context.is_path_separator(tokens[cursor - 1]);

                if (separated) {
                    assert(cursor < end);

                    return cursor - 2;
                }

                return end;
            }
        }
    }

    return end;
}

fn rust_path_call_is_fresh(context: *const Context, name_index: u32, callee: []const u8) bool {
    assert(context.front.language == .rust);
    assert(name_index >= 2);
    assert(callee.len > 0);

    const tokens = context.tokens;
    const type_index = rust_skip_turbofish(context, name_index - 2);
    if (tokens[type_index].kind != .identifier) return false;

    const type_name = context.text(tokens[type_index]);

    if (std.mem.eql(u8, type_name, "iter")) {
        return scan.word_in(&rust_fresh_iterator_factories, callee);
    }

    if (!scan.word_in(&rust_fresh_constructors, callee)) return false;
    return scan.word_in(&rust_fresh_container_types, type_name);
}

fn go_slice_is_fresh(context: *const Context, start: GoView, depth: u32) bool {
    assert(start.node < start.tree.count());
    assert(depth <= fresh_depth_max);

    var current = start;

    for (0..fresh_depth_max) |_| {
        for (0..current.tree.count()) |_| {
            if (current.kind() != .paren_expr) break;

            current = current.child_first() orelse return false;
        }

        const text = scan.trim_ascii(current.text(context.source));
        if (std.mem.eql(u8, text, "nil")) return true;

        switch (current.kind()) {
            .composite_lit => return true,
            .slice_expr => return go_slice_expression_zero_headroom(context, current),
            .call_expr => {
                const call = (View{ .go = current }).as_call() orelse return false;
                const named = call.name_token() orelse return false;
                const callee = context.front_text(named);
                if (std.mem.eql(u8, callee, "make")) return true;
                if (std.mem.eql(u8, callee, "append")) {
                    var arguments = call.arguments();
                    const first = arguments.next() orelse return false;
                    if (first != .go) return false;

                    current = first.go;

                    continue;
                }

                if (go_call_allocates(context, call, callee)) return true;

                if (std.mem.startsWith(u8, text, "[]")) {
                    var arguments = call.arguments();
                    const argument = arguments.next() orelse return false;
                    if (std.mem.eql(u8, scan.trim_ascii(argument.text(context.source)), "nil")) {
                        return true;
                    }
                }

                return false;
            },
            else => return false,
        }
    }

    return false;
}

pub fn go_call_allocates(context: *const Context, call: Call, callee: []const u8) bool {
    assert(context.front.language == .go);
    assert(call.view.category() == .call);
    assert(callee.len > 0);

    const receiver = call.receiver() orelse return false;
    const package = scan.trim_ascii(receiver.text(context.source));
    if (std.mem.eql(u8, package, "bytes")) return std.mem.eql(u8, callee, "Clone");
    if (!std.mem.eql(u8, package, "slices")) return false;
    return scan.word_in(&go_slices_allocators, callee);
}

fn go_slice_expression_zero_headroom(context: *const Context, slice_expression: GoView) bool {
    assert(slice_expression.kind() == .slice_expr);
    assert(slice_expression.node < slice_expression.tree.count());

    const text = slice_expression.text(context.source);
    const open = std.mem.findScalarLast(u8, text, '[') orelse return false;
    const close = std.mem.findScalarLast(u8, text, ']') orelse return false;
    if (close <= open + 1) return false;

    const inside = text[open + 1 .. close];
    const colon_first = std.mem.findScalar(u8, inside, ':') orelse return false;

    const second_colon = std.mem.findScalarPos(u8, inside, colon_first + 1, ':') orelse
        return false;

    const high = scan.trim_ascii(inside[colon_first + 1 .. second_colon]);
    const max = scan.trim_ascii(inside[second_colon + 1 ..]);
    if (high.len == 0) return false;
    if (max.len == 0) return false;
    return std.mem.eql(u8, high, max);
}

pub fn call_at_offset(context: *const Context, index: u32) ?Call {
    assert(index < context.tokens.len);

    if (index + 1 >= context.tokens.len) return null;
    if (!context.tokens[index + 1].is_punctuation(.paren_open)) return null;

    const offset = context.tokens[index].offset;
    var current = writes.owner_at(context, context.tokens[index + 1].offset) orelse return null;

    for (0..6) |_| {
        if (current.as_call()) |call| {
            const named = call.name_token() orelse return null;
            if (context.front_token(named).offset == offset) return call;
        }

        current = current.parent() orelse return null;
    }

    return null;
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

test "zig std.debug.assert carries release note while std.testing.expect omits it" {
    const debug_source = "const std = @import(\"std\");\nconst check = std.debug.assert;\n" ++
        "var counter: u32 = 0;\n\nfn bump() bool {\n    counter += 1;\n    return true;\n}\n\n" ++
        "pub fn f() void {\n    std.debug." ++ "assert(bump());\n    check(bump());\n}\n";

    var findings = try testing.analyze(assert_side_effects, .zig, debug_source);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 2), findings.count());
    try std.testing.expect(std.mem.find(u8, findings.message(0), "release builds") != null);
    try std.testing.expect(std.mem.find(u8, findings.message(1), "release builds") != null);

    const expect_source = "const std = @import(\"std\");\nconst expect = std.testing.expect;\n\n" ++
        "test \"t\" {\n    try expect(list.pop() != null);\n}\n";

    var exp_findings = try testing.analyze(assert_side_effects, .zig, expect_source);
    defer exp_findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), exp_findings.count());
    try std.testing.expect(std.mem.find(u8, exp_findings.message(0), "release builds") == null);
}

test "zig bufPrint, std.mem.replace, std.sort, and Random calls report under TS036" {
    const source = "const std = @import(\"std\");\nconst assert = std.debug.assert;\n\n" ++
        "pub fn f(out: []u8, input: []const u8, slice: []u8, prng: anytype) void {\n" ++
        "    assert((std.fmt." ++
        "bufPrint(out, \"{d}\", .{1}) catch unreachable).len == 1);\n" ++
        "    assert(std.mem.replace(u8, input, \"a\", \"b\", out) == 0);\n" ++
        "    assert(std.mem.collapseRepeatsLen(u8, slice, ' ') > 0);\n" ++
        "    assert(std.mem.copySentinel(u8, 0, out, \"ab\") > 0);\n" ++
        "    assert(prng.random().boolean());\n" ++
        "    assert(prng.random().int(u64) != 0);\n" ++
        "    assert(blk: { std.mem.replaceScalar(u8, slice, 'a', 'b'); break :blk true; });\n" ++
        "    assert(blk: { std.sort.pdq(u8, slice, {}, std.sort.asc(u8)); break :blk true; });\n" ++
        "}\n";

    try expect_count(.zig, source, 8);
}

test "rust atomic, cell, channel, vecdeque, io writers and release note macros report" {
    const writers = "fn f(a: &AtomicU32, c: &Cell<u32>, tx: &Sender<u32>, rx: &Receiver<u32>, " ++
        "q: &mut VecDeque<u32>, v: &mut Vec<u32>, r: &mut BufReader<File>, w: &mut File, " ++
        "s: &mut String) {\n" ++
        "    assert!(a.fetch_add(1, Ordering::SeqCst) < 10);\n" ++
        "    assert!(c.set(2) == ());\n" ++
        "    assert!(tx.send(1).is_ok());\n" ++
        "    assert!(rx.recv().is_ok());\n" ++
        "    assert!(q.pop_front().is_some());\n" ++
        "    assert!(v.swap_remove(0) > 0);\n" ++
        "    assert!(v.split_off(1).len() > 0);\n" ++
        "    assert!(r.read_line(s).is_ok());\n" ++
        "    assert!(w.flush().is_ok());\n" ++
        "    assert!({ a.store(1, Ordering::SeqCst); true });\n" ++
        "    assert!({ q.push_back(1); true });\n" ++
        "    assert!({ v.reverse(); true });\n" ++
        "    assert!({ v.sort_unstable(); true });\n" ++
        "    assert!({ v.dedup(); true });\n" ++
        "    assert!({ v.resize(3, 0); true });\n" ++
        "    assert!({ v.fill(0); true });\n" ++
        "    assert!({ v.extend_from_slice(&[1]); true });\n" ++
        "}\n";

    try expect_count(.rust, writers, 17);

    const macros = "fn f(items: &mut Vec<u32>) {\n" ++
        "    prop_assert!(items.pop().is_some());\n" ++
        "    assert_ok!(items.pop());\n" ++
        "    assert_err!(items.pop());\n" ++
        "    debug_assert!(items.pop().is_some());\n" ++
        "}\n";

    var findings = try testing.analyze(assert_side_effects, .rust, macros);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 4), findings.count());
    try std.testing.expect(std.mem.find(u8, findings.message(0), "release builds") != null);
    try std.testing.expect(std.mem.find(u8, findings.message(1), "release builds") != null);
    try std.testing.expect(std.mem.find(u8, findings.message(2), "release builds") != null);
    try std.testing.expect(std.mem.find(u8, findings.message(3), "release builds") == null);
}

test "unlisted same-file writers report in rust, go, python, javascript, and odin" {
    const rust_source = "static mut COUNTER: u32 = 0;\n" ++
        "struct Reader { filled: u32 }\n" ++
        "impl Reader {\n" ++
        "    pub fn advance(&mut self) -> bool { self.filled += 1; true }\n" ++
        "    pub fn peek(&self) -> u32 { self.filled }\n" ++
        "}\n" ++
        "fn bump() -> bool { unsafe { COUNTER += 1; } true }\n" ++
        "fn pure(x: u32) -> bool { let mut y = x; y += 1; y > 0 }\n" ++
        "fn f(reader: &mut Reader) {\n" ++
        "    assert!(reader.advance());\n" ++
        "    debug_assert!(reader.advance());\n" ++
        "    assert!(bump());\n" ++
        "    assert!(Reader::advance(reader));\n" ++
        "    assert!({ let mut local = Reader { filled: 0 }; local.advance() });\n" ++
        "    assert!(reader.peek() == 0);\n" ++
        "    assert!(pure(1));\n" ++
        "}\n";

    const go_source = "package demo\nvar counter int\n" ++
        "func bump() bool { counter++; return true }\n" ++
        "func pure(x int) bool { y := x; y++; return y > 0 }\n" ++
        "func f() {\n\tassert(bump())\n\tassert(pure(1))\n}\n";

    const py_source = "counter = 0\n\n" ++
        "def bump():\n    global counter\n    counter += 1\n    return True\n\n" ++
        "def pure(x):\n    y = x + 1\n    y += 1\n    return y > 0\n\n" ++
        "def f():\n    assert bump()\n    assert pure(1)\n";

    const js_source = "let counter = 0;\n" ++
        "function bump() { counter += 1; return true; }\n" ++
        "function pure(x) { let y = x; y += 1; return y > 0; }\n" ++
        "function f() {\n    assert(bump());\n    assert(pure(1));\n}\n";

    const odin_source = "package demo\ncounter: int\n" ++
        "bump :: proc() -> bool { counter += 1; return true }\n" ++
        "pure :: proc(x: int) -> bool { y := x; y += 1; return y > 0 }\n" ++
        "f :: proc() {\n\tassert(bump())\n\tassert(pure(1))\n}\n";

    try expect_count(.rust, rust_source, 4);
    try expect_count(.go, go_source, 1);
    try expect_count(.python, py_source, 1);
    try expect_count(.javascript, js_source, 1);
    try expect_count(.odin, odin_source, 1);
}

test "javascript, go, odin, and python expanded mutators and synchronous callbacks report" {
    const js_source = "function f(stream, storage, el, obj, buf, fs, crypto) {\n" ++
        "    assert(stream.write('x'));\n" ++
        "    assert(storage.setItem('k', 'v') === undefined);\n" ++
        "    assert(el.appendChild(obj));\n" ++
        "    assert(el.setAttribute('a', 'b') === undefined);\n" ++
        "    assert(Object.defineProperty(obj, 'k', { value: 1 }));\n" ++
        "    assert(Atomics.store(buf, 0, 1) === 1);\n" ++
        "    assert(fs.writeFileSync('a', 'b') === undefined);\n" ++
        "    assert(Reflect.deleteProperty(obj, 'k'));\n" ++
        "    assert(crypto.getRandomValues(buf));\n" ++
        "    assert(console.log('x') === undefined);\n" ++
        "    assert(Object.freeze(obj));\n" ++
        "    assert(Math.log(10) > 0);\n" ++
        "}\n";

    const js_callback = "function f(items) {\n    let counter = 0;\n" ++
        "    assert(items.findIndex((x) => x === counter++) >= 0);\n" ++
        "    assert(items.findLast((x) => x === counter++) !== undefined);\n" ++
        "    assert(items.findLastIndex((x) => x === counter++) >= 0);\n" ++
        "    assert(items.flatMap((x) => [counter++]).length > 0);\n" ++
        "    assert(items.reduceRight((a, x) => a + counter++, 0) >= 0);\n" ++
        "    assert(items.toSorted((a, b) => counter++ - a + b).length > 0);\n" ++
        "    assert(Array.from(items, (x) => counter++).length > 0);\n" ++
        "    assert(new Promise((resolve) => { counter++; resolve(); }));\n" ++
        "    assert(JSON.parse('{}', (k, v) => counter++));\n" ++
        "    assert(JSON.stringify({}, (k, v) => counter++));\n" ++
        "    assert('ab'.replace(/a/, () => counter++));\n" ++
        "    assert('ab'.replaceAll('a', () => counter++));\n" ++
        "}\n";

    const go_source = "package demo\n" ++
        "func TestMut(t *testing.T, buf *bytes.Buffer, sb *strings.Builder, sc *bufio.Scanner, " ++
        "r *bufio.Reader, w *bufio.Writer, l *list.List, m *sync.Map, n *int64) {\n" ++
        "\tassert.Greater(t, buf.WriteString(\"x\"), 0)\n" ++
        "\tassert.Nil(t, sb.WriteByte('x'))\n" ++
        "\tassert.True(t, sc.Scan())\n" ++
        "\tassert.NotEmpty(t, r.ReadString('\\n'))\n" ++
        "\tassert.NoError(t, w.Flush())\n" ++
        "\tassert.NotNil(t, l.PushBack(1))\n" ++
        "\tassert.True(t, m.CompareAndSwap(1, 2, 3))\n" ++
        "\tassert.NotNil(t, m.LoadOrStore(1, 2))\n" ++
        "\tassert.Greater(t, atomic.AddInt64(n, 1), int64(0))\n" ++
        "\tassert.NoError(t, os.Setenv(\"A\", \"B\"))\n" ++
        "\tassert.NoError(t, os.WriteFile(\"a\", nil, 0o600))\n" ++
        "}\n";

    const odin_source = "package demo\n" ++
        "f :: proc(dst, src: []u8, b: ^strings.Builder, n: ^int, mu: ^sync.Mutex) {\n" ++
        "\tassert(copy(dst, src) > 0)\n" ++
        "\tassert(mem.copy(raw_data(dst), raw_data(src), 8) != nil)\n" ++
        "\tassert(len(fmt.sbprint(b, \"x\")) > 0)\n" ++
        "\tassert(intrinsics.atomic_add(n, 1) >= 0)\n" ++
        "\tassert(sync.mutex_try_lock(mu))\n" ++
        "\tassert(rand.int_max(10) < 10)\n" ++
        "}\n";

    const py_source = "import random\nfrom queue import Queue\nfrom threading import Thread\n\n" ++
        "def f(self, cache, s, g, lock, it, db, cursor, done, d, sep, xs):\n" ++
        "    self.assertEqual(cache.incr('answer'), 42)\n" ++
        "    self.assertEqual(cache.decr('answer'), 41)\n" ++
        "    self.assertIsNone(cache.set_many({'a': 1}))\n" ++
        "    self.assertTrue(cache.touch('a'))\n" ++
        "    self.assertEqual(cache.get_or_set('a', 1), 1)\n" ++
        "    self.assertIsNone(cache.set('a', 1))\n" ++
        "    self.assertTrue(self.client.login(username='u', password='p'))\n" ++
        "    self.assertEqual(self.client.post('/x').status_code, 200)\n" ++
        "    self.assertEqual(self.client.patch('/x').status_code, 200)\n" ++
        "    assert s.randint(1000) == 684\n" ++
        "    assert g.integers(1000) >= 0\n" ++
        "    assert g.choice(10) >= 0\n" ++
        "    assert random.randint(0, 9) >= 0\n" ++
        "    assert random.choice(xs) is not None\n" ++
        "    assert lock.release() is None\n" ++
        "    assert it.__next__() == 1\n" ++
        "    assert db.execute('INSERT INTO t VALUES (1)').rowcount == 1\n" ++
        "    assert db.executemany('INSERT INTO t VALUES (?)', [(1,)]) is not None\n" ++
        "    assert db.commit() is None\n" ++
        "    assert db.rollback() is None\n" ++
        "    assert cursor.fetchone() is not None\n" ++
        "    assert done.wait(5)\n" ++
        "    jobs = Queue()\n" ++
        "    assert jobs.get(timeout=1) == 1\n" ++
        "    worker = Thread(target=f)\n" ++
        "    assert worker.join(5) is None\n" ++
        "    assert ','.join(xs) == 'a'\n" ++
        "    assert sep.join(xs) == 'a'\n" ++
        "    assert d.get('k') == 1\n";

    try expect_count(.typescript, js_source, 11);
    try expect_count(.typescript, js_callback, 12);
    try expect_count(.go, go_source, 11);
    try expect_count(.odin, odin_source, 6);
    try expect_count(.python, py_source, 24);
}

test "fresh values are quiet under TS036 in javascript, rust, and go" {
    const js_quiet = "function f(o, xs, s) {\n" ++
        "    expect(Object.keys(o).sort()).toEqual(['a', 'b']);\n" ++
        "    expect([...xs].sort()).toEqual([1, 2]);\n" ++
        "    expect(xs.slice().sort()).toEqual([1, 2]);\n" ++
        "    expect(Array.from(xs).sort()).toEqual([1, 2]);\n" ++
        "    expect(xs.filter((x) => x > 0).reverse()).toEqual([2, 1]);\n" ++
        "    expect('a,b'.split(',').reverse()).toEqual(['b', 'a']);\n" ++
        "    expect([...s].pop()).toBe('b');\n" ++
        "    expect(new Map().set(1, 2).size).toBe(1);\n" ++
        "}\n";

    const js_mut = "function f(xs) {\n    expect(xs.sort()).toEqual([1, 2]);\n}\n";

    const rust_quiet = "fn f(v: &[u32], s: &str, w: &Vec<u32>) {\n" ++
        "    assert!(v.iter().next().is_some());\n" ++
        "    assert_eq!(s.chars().next(), Some('a'));\n" ++
        "    assert!(s.split(',').next().is_some());\n" ++
        "    assert_eq!(s.lines().next(), Some(\"a\"));\n" ++
        "    assert!(vec![1u32].pop().is_some());\n" ++
        "    assert!(w.clone().pop().is_some());\n" ++
        "    assert!(Vec::<u32>::new().pop().is_none());\n" ++
        "}\n";

    const rust_mut = "fn f(v: &mut Vec<u32>) {\n    assert!(v.pop().is_some());\n}\n";

    const go_quiet = "package demo\nfunc TestFresh(t *testing.T, xs []int) {\n" ++
        "\tassert.Len(t, append([]int{}, 1), 1)\n" ++
        "\tassert.Len(t, append(xs[:0:0], 1), 1)\n" ++
        "}\n";

    const go_mut = "package demo\nfunc TestMut(t *testing.T, xs []int) {\n" ++
        "\tassert.Len(t, append(xs, 1), 1)\n" ++
        "\tassert.Len(t, append(xs[:0], 1), 1)\n" ++
        "}\n";

    try testing.expect_quiet(assert_side_effects, .typescript, js_quiet);
    try expect_count(.typescript, js_mut, 1);
    try testing.expect_quiet(assert_side_effects, .rust, rust_quiet);
    try expect_count(.rust, rust_mut, 1);
    try testing.expect_quiet(assert_side_effects, .go, go_quiet);
    try expect_count(.go, go_mut, 2);
}

test "panic idioms TS004 counts remain outside TS036 scope" {
    const go_source = "package demo\nfunc f(ch chan int, xs []int) {\n" ++
        "\tif <-ch < 0 {\n\t\tpanic(\"negative\")\n\t}\n" ++
        "\tif len(append(xs, 1)) == 0 {\n\t\tpanic(\"empty\")\n\t}\n" ++
        "}\n";

    const zig_source = "pub fn f(list: anytype) void {\n" ++
        "    if (list.pop() == null) @panic(\"empty\");\n}\n";

    try testing.expect_quiet(assert_side_effects, .go, go_source);
    try testing.expect_quiet(assert_side_effects, .zig, zig_source);
}

test "rust helper mutating only its own locals through mut methods stays quiet" {
    const local_state =
        \\struct Line {
        \\    items: Vec<u32>,
        \\}
        \\
        \\impl Line {
        \\    fn new() -> Self {
        \\        Line { items: Vec::new() }
        \\    }
        \\
        \\    fn add(&mut self, value: u32) -> u32 {
        \\        self.items.push(value);
        \\        value
        \\    }
        \\}
        \\
        \\fn simple(values: &[u32]) -> bool {
        \\    let mut line = Line::new();
        \\    for value in values {
        \\        line.add(*value);
        \\    }
        \\    line.items.len() == values.len()
        \\}
        \\
        \\fn swap_locals(mut a: u32, mut b: u32) -> bool {
        \\    std::mem::swap(&mut a, &mut b);
        \\    a >= b
        \\}
        \\
        \\fn check(values: &[u32]) {
        \\    assert!(simple(values));
        \\    assert!(swap_locals(1, 2));
        \\}
        \\
    ;

    const leaky_global =
        \\static mut TOTAL: u32 = 0;
        \\struct Line { items: Vec<u32> }
        \\impl Line {
        \\    fn new() -> Self { Line { items: Vec::new() } }
        \\    fn add(&mut self, value: u32) {
        \\        self.items.push(value);
        \\        unsafe { TOTAL += 1; }
        \\    }
        \\}
        \\fn leaky(values: &[u32]) -> bool {
        \\    let mut line = Line::new();
        \\    line.add(values[0]);
        \\    !line.items.is_empty()
        \\}
        \\fn check(values: &[u32]) {
        \\    assert!(leaky(values));
        \\}
        \\
    ;

    try testing.expect_quiet(assert_side_effects, .rust, local_state);
    try expect_count(.rust, leaky_global, 1);
}

test "javascript helper reassigning its own parameter is quiet while outer writes report" {
    const source =
        \\import assert from "node:assert";
        \\function near(a, b, tolerance) {
        \\    tolerance = tolerance || 0.0001;
        \\    return Math.abs(a - b) < tolerance;
        \\}
        \\function nearPlus(a, b, tolerance) {
        \\    tolerance ??= 0.0001;
        \\    return Math.abs(a - b) < tolerance;
        \\}
        \\function counted(a, count) {
        \\    count += 1;
        \\    return a > count;
        \\}
        \\function localOnly(a) {
        \\    let tolerance = 0.0001;
        \\    tolerance = tolerance * 2;
        \\    return a < tolerance;
        \\}
        \\let total = 0;
        \\function global(a) {
        \\    total += a;
        \\    return true;
        \\}
        \\function field(box) {
        \\    box.count = 1;
        \\    return true;
        \\}
        \\export function run() {
        \\    assert.ok(near(1, 1));
        \\    assert.ok(nearPlus(1, 1));
        \\    assert(counted(2, 0));
        \\    assert(localOnly(0));
        \\    assert(global(1));
        \\    assert(field({}));
        \\}
        \\
    ;

    try expect_count(.javascript, source, 2);
}

test "TIGER-1405 an odin core writer is reported by its import" {
    const source =
        \\package p
        \\
        \\import "base:intrinsics"
        \\import "core:math/rand"
        \\import r "core:math/rand"
        \\import m "core:mem"
        \\import "core:sync"
        \\
        \\writers :: proc(raw: []u8, n: ^int, barrier: ^sync.Barrier, sema: ^sync.Sema) {
        \\    assert(rand.int31_max(10) < 10)
        \\    assert(rand.uint_range(1, 10) < 10)
        \\    assert(rand.exp_float64() >= 0)
        \\    assert(rand.float64_normal(0, 1) < 100)
        \\    assert(rand.int127() >= 0)
        \\    assert(r.float64() < 1)
        \\    assert(m.set(raw_data(raw), 0, 8) != nil)
        \\    assert(sync.barrier_wait(barrier))
        \\    assert(sync.sema_wait_with_timeout(sema, 0))
        \\    assert(intrinsics.atomic_add(n, 1) >= 0)
        \\    assert(sync.atomic_load(n) >= 0)
        \\    assert(m.compare(raw, raw) == 0)
        \\}
        \\
    ;

    try testing.expect_anchors(assert_side_effects, .odin, source, &.{
        .{ 10, 12 },
        .{ 11, 12 },
        .{ 12, 12 },
        .{ 13, 12 },
        .{ 14, 12 },
        .{ 15, 12 },
        .{ 16, 12 },
        .{ 17, 12 },
        .{ 18, 12 },
        .{ 19, 12 },
    });
}

test "TIGER-1901 an odin wait is reported by the type of what it waits for" {
    const source =
        \\package p
        \\
        \\import "core:sync"
        \\import s "core:sync"
        \\import other "other/sync"
        \\
        \\Gate :: sync.Sema
        \\Pool :: struct { gate: Gate, group: sync.Wait_Group, sems: []sync.Sema, held: ^sync.Sema }
        \\
        \\counts :: proc(sema: ^sync.Sema, pool: ^Pool, atomic: ^s.Atomic_Sema) {
        \\    local: sync.Sema
        \\    assert(sync.wait_with_timeout(sema, 1))
        \\    assert(sync.wait_with_timeout(&local, 1))
        \\    assert(sync.wait_with_timeout(&pool.gate, 1))
        \\    assert(sync.wait_with_timeout(&pool.sems[0], 1))
        \\    assert(sync.wait_with_timeout(pool.held, 1))
        \\    assert(s.wait_with_timeout(atomic, 1))
        \\}
        \\
        \\waits :: proc(group: ^sync.Wait_Group, pool: ^Pool, futex: ^sync.Futex, any_: ^Any) {
        \\    local: sync.Wait_Group
        \\    assert(sync.wait_with_timeout(group, 1))
        \\    assert(sync.wait_with_timeout(&local, 1))
        \\    assert(sync.wait_with_timeout(&pool.group, 1))
        \\    assert(sync.wait_with_timeout(futex, 0, 1))
        \\    assert(sync.wait_with_timeout(any_, 1))
        \\    assert(sync.wait_with_timeout(made(), 1))
        \\}
        \\
        \\of_the_project :: proc(sema: ^other.Sema, held: ^sync.Sema) {
        \\    assert(sync.wait_with_timeout(sema, 1))
        \\    assert(other.wait_with_timeout(held, 1))
        \\}
        \\
    ;

    try testing.expect_anchors(assert_side_effects, .odin, source, &.{
        .{ 12, 12 },
        .{ 13, 12 },
        .{ 14, 12 },
        .{ 15, 12 },
        .{ 16, 12 },
        .{ 17, 12 },
    });
}

test "TIGER-1405 an odin package of the project named rand draws nothing by its name" {
    const source =
        \\package p
        \\
        \\import rand "../rand"
        \\
        \\reads :: proc() {
        \\    assert(rand.float64() < 1)
        \\}
        \\
    ;

    try testing.expect_quiet(assert_side_effects, .odin, source);
}

test "TIGER-1805 an odin ensure carries the release note and an assert does not" {
    const source =
        \\package p
        \\
        \\import "core:fmt"
        \\import "core:log"
        \\
        \\checks :: proc(items: ^[dynamic]int) {
        \\    assert(pop(items) > 0)
        \\    ensure(pop(items) > 0)
        \\    log.ensure(pop(items) > 0)
        \\    fmt.ensuref(pop(items) > 0, "bad")
        \\    log.assert(pop(items) > 0)
        \\    fmt.assertf(pop(items) > 0, "bad")
        \\}
        \\
    ;

    const reads = "the assertion calls pop, which changes state; an assertion only reads";
    const released = reads ++ ", and this one runs in release builds too";

    try testing.expect_findings(assert_side_effects, .odin, source, &.{
        reads,
        released,
        released,
        released,
        reads,
        reads,
    });
}
