const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const languages = @import("../../linter.zig").languages;
const scan = scylla.scan;
const support = @import("../support.zig");
const testing = @import("../testing.zig");
const Binding = scylla.Front.Bindings.Binding;
const Context = @import("../context.zig");
const HandOvers = @import("../hand_overs.zig");
const Language = scylla.Language;
const Overrides = @import("../overrides.zig");
const Rule = scylla.Rule;
const Sink = scylla.rule.Sink;
const Token = scylla.Token;
const View = scylla.View;
const words_module = @import("../../linter.zig").words;

pub const rule: Rule = .{
    .citations = &.{
        .{
            .standard = "TigerStyle",
            .text = "\"When a single function calls out to a helper function or callback, " ++
                "prefix the name of the helper function with the name of the calling function " ++
                "to show the call history. For example, `read_sector()` and " ++
                "`read_sector_callback()`.\"",
        },
    },
    .code = "TS057",
    .default_on = false,
    .description = "A callback is named after the function that hands it over, so the call " ++
        "history reads from the name alone.",
    .explanation = "",
    .fix_title = "",
    .fixable = .never,
    .group = .stable,
    .name = "callback-name-prefix",
    .severity = .information,
    .summary = "Name a callback after its caller: `read_sector_callback` for `read_sector`",
    .url = "",
};

const callback_suffixes = [_][]const u8{ "Callback", "_callback" };
const function_depth_max: u32 = 32;
const generic_scan_max: u32 = 128;

const go_builtin_types = [_][]const u8{
    "any",
    "bool",
    "byte",
    "comparable",
    "complex128",
    "complex64",
    "error",
    "float32",
    "float64",
    "int",
    "int16",
    "int32",
    "int64",
    "int8",
    "rune",
    "string",
    "uint",
    "uint16",
    "uint32",
    "uint64",
    "uint8",
    "uintptr",
};

const key_ignoring_case = "*";

pub fn run(context: *const Context, sink: *Sink) void {
    var functions = context.views(.function);

    for (0..functions.remaining) |_| {
        const node = functions.next() orelse break;
        const held = node.as_function() orelse continue;
        if (held.body() == null) continue;

        const named = name_of(node) orelse continue;
        const name = context.front_text(named);
        const raw = caller_of(name) orelse continue;

        assert(raw.len < name.len);
        assert(std.mem.startsWith(u8, name, raw));

        const caller = bare_name(raw);
        if (caller.len == 0) continue;
        if (Overrides.is_override(context, node)) continue;
        if (declares_a_function_named(context, caller)) continue;
        if (calls_a_function_named(context, caller)) continue;
        const handing = HandOvers.handing_of(context, node);
        if (helps_directly(context, node, handing.count > 0)) continue;
        if (handing.count != 1) continue;

        const owner = handing.owner orelse continue;
        const prefix = name_around(context, owner) orelse continue;
        const owner_name = bare_name(prefix);
        if (owner_name.len == 0) continue;
        if (opens_with_the_owner(&.{ .name = bare_name(name), .prefix = owner_name })) continue;

        sink.report(
            context.front_token(named).span(),
            "the callback is not named after a function in this file; prefix it with the name " ++
                "of the function that calls it",
        );
    }
}

fn helps_directly(context: *const Context, node: View, already_handed: bool) bool {
    assert(node.category() == .function);
    assert(node.span().end() <= context.source.len);

    if (already_handed) return false;

    if (!HandOvers.called_directly(context, node)) {
        if (!called_through_a_member(context, node)) return false;
    }

    return !HandOvers.handed_over(context, node);
}

fn name_around(context: *const Context, owner: View) ?[]const u8 {
    assert(owner.span().end() <= context.source.len);

    var function = owner;

    for (0..function_depth_max) |_| {
        if (support.bound_name_of(context, function)) |named| {
            const name = support.bound_name_text(context, named);

            assert(name.len > 0);

            return name;
        }

        function = function.enclosing_function() orelse return null;
    }

    return null;
}

fn opens_with_the_owner(options: *const struct { name: []const u8, prefix: []const u8 }) bool {
    assert(options.prefix.len > 0);
    assert(options.name.len > 0);

    var owner_words = words_module.word_parts(options.prefix);
    var name_words = words_module.word_parts(options.name);

    for (0..options.prefix.len + 1) |_| {
        const word = owner_words.next() orelse return true;
        const opening = name_words.next() orelse return false;
        if (!std.ascii.eqlIgnoreCase(word, opening)) return false;
    }

    unreachable;
}

fn called_through_a_member(context: *const Context, node: View) bool {
    assert(node.span().end() <= context.source.len);

    const named = name_of(node) orelse return false;
    const name = context.front_text(named);

    assert(name.len > 0);

    var members = context.listed(&.{ .name = name, .role = .member_call });

    for (0..members.remaining()) |_| {
        const position = members.next() orelse break;
        if (std.mem.eql(u8, context.text(context.tokens[position]), name)) return true;
    }

    return false;
}

pub fn names_a_member_call(context: *const Context, position: u32) bool {
    assert(position < context.tokens.len);
    assert(context.tokens[position].kind == .identifier);

    const tokens = context.tokens;

    if (position == 0) return false;
    if (position + 1 >= tokens.len) return false;
    if (!tokens[position - 1].is_punctuation(.dot)) return false;
    return opens_member_call(context, position + 1);
}

fn opens_member_call(context: *const Context, next: u32) bool {
    assert(next < context.tokens.len);
    assert(context.tokens[next].end() <= context.source.len);

    const token = context.tokens[next];
    if (token.is_punctuation(.paren_open)) return true;

    const script = context.front.language == .javascript or context.front.language == .typescript;
    if (!script) return false;
    if (opens_template_call(context, token)) return true;
    if (!token.is_punctuation(.less)) return false;

    const after = after_type_arguments(context, next) orelse return false;
    const follower = context.tokens[after];
    if (follower.is_punctuation(.paren_open)) return true;
    return opens_template_call(context, follower);
}

fn opens_template_call(context: *const Context, token: Token) bool {
    assert(token.end() <= context.source.len);
    assert(token.length <= context.source.len);

    if (token.kind != .string) return false;

    const text = context.text(token);
    if (text.len == 0) return false;
    return text[0] == '`';
}

fn after_type_arguments(context: *const Context, opener: u32) ?u32 {
    assert(opener < context.tokens.len);
    assert(context.tokens[opener].is_punctuation(.less));

    var cursor = opener;
    var depth: u32 = 0;

    for (0..generic_scan_max) |_| {
        const token = context.tokens[cursor];

        if (token.kind == .punctuation) {
            const text = context.text(token);
            if (std.mem.allEqual(u8, text, '<')) depth += token.length;
            if (std.mem.allEqual(u8, text, '>')) depth -|= token.length;
        }

        if (depth == 0) return context.significant_after(cursor);

        cursor = context.significant_after(cursor) orelse return null;
    }

    return null;
}

fn name_of(node: View) ?u32 {
    assert(node.category() == .function);

    const function = node.as_function() orelse return null;

    return function.name_token();
}

fn caller_of(name: []const u8) ?[]const u8 {
    assert(name.len > 0);

    for (callback_suffixes) |suffix| {
        if (!std.mem.endsWith(u8, name, suffix)) continue;

        assert(name.len >= suffix.len);

        const caller = name[0 .. name.len - suffix.len];

        assert(caller.len + suffix.len == name.len);

        return caller;
    }

    return null;
}

fn bare_name(name: []const u8) []const u8 {
    assert(name.len <= std.math.maxInt(u32));

    const stripped = std.mem.trimStart(u8, std.mem.cutPrefix(u8, name, "#") orelse name, "_");

    assert(stripped.len <= name.len);
    if (stripped.len > 0) assert(stripped[0] != '_');

    return stripped;
}

fn calls_a_function_named(context: *const Context, caller: []const u8) bool {
    assert(caller.len > 0);
    assert(caller[0] != '_');

    const language = context.front.language;
    var calls = context.listed(&.{ .name = key_of(language, caller), .role = .bare_call });

    for (0..calls.remaining()) |_| {
        const call = context.view(calls.next() orelse return false);
        if (calls_a_type_or_constructor(context, call)) continue;

        for (names_called(context, call)) |called| {
            if (called.len == 0) continue;
            if (caller_matches(language, &.{ .caller = caller, .candidate = called })) return true;
        }
    }

    return false;
}

pub fn names_called(context: *const Context, call: View) [2][]const u8 {
    assert(call.category() == .call);
    assert(call.span().end() <= context.source.len);

    const invoked = call.as_call() orelse return .{ "", "" };
    const target = invoked.callee() orelse return .{ "", "" };
    const spelled = bare_name(path_tail(target.text(context.source)));
    const named = invoked.name_token() orelse return .{ spelled, "" };

    return .{ spelled, bare_name(context.front_text(named)) };
}

pub fn key_of(language: Language, name: []const u8) []const u8 {
    assert(name.len > 0);
    assert(languages.linted_set.contains(language));

    if (language == .go) return key_ignoring_case;
    return name;
}

fn calls_a_type_or_constructor(context: *const Context, call: View) bool {
    assert(call.category() == .call);
    assert(call.span().end() <= context.source.len);

    if (call == .javascript) {
        if (call.javascript.kind() == .new_expression) return true;
    }

    const invoked = call.as_call() orelse return false;
    if (invoked.receiver() != null) return false;

    const target = invoked.callee() orelse return false;
    const bindings = context.front.bindings();

    if (bindings.reference_bound_named(target.span())) |reference| {
        const binding = bindings.at(bindings.reference_at(reference).resolution.bound);
        return binding_is_type(context, binding);
    }

    if (invoked.name_token()) |named| {
        const token_span = context.front_token(named).span();

        if (bindings.reference_bound_named(token_span)) |reference| {
            const binding = bindings.at(bindings.reference_at(reference).resolution.bound);
            return binding_is_type(context, binding);
        }
    }

    if (context.front.language != .go) return false;

    const name = if (invoked.name_token()) |named|
        context.front_text(named)
    else
        scan.trim_ascii(target.text(context.source));

    if (name.len == 0) return false;
    if (scan.word_in(&go_builtin_types, name)) return true;
    return declares_a_type_named(context, name);
}

fn binding_is_type(context: *const Context, binding: Binding) bool {
    assert(binding.name.end() <= context.source.len);
    assert(context.source.len <= std.math.maxInt(u32));

    return switch (binding.class) {
        .type, .variant => true,
        .constant => binding.node < context.front.node_count() and
            context.view(binding.node).declaring_of().declares_a_container(),
        else => false,
    };
}

fn declares_a_type_named(context: *const Context, name: []const u8) bool {
    assert(name.len > 0);
    assert(context.source.len <= std.math.maxInt(u32));

    const bindings = context.front.bindings();
    var namesakes = context.names().bindings_named(name);

    for (0..bindings.count()) |_| {
        const binding = bindings.at(namesakes.next() orelse return false);
        if (binding.class != .type) continue;
        if (std.mem.eql(u8, context.span_text(binding.name), name)) return true;
    }

    return false;
}

fn path_tail(path: []const u8) []const u8 {
    assert(path.len <= std.math.maxInt(u32));

    const dot = std.mem.findScalarLast(u8, path, '.');
    const colon = std.mem.findScalarLast(u8, path, ':');

    const separator = if (dot) |dot_index|
        (if (colon) |colon_index| @max(dot_index, colon_index) else dot_index)
    else
        colon;

    const tail = if (separator) |index| path[index + 1 ..] else path;

    assert(tail.len <= path.len);

    return tail;
}

fn declares_a_function_named(context: *const Context, caller: []const u8) bool {
    assert(caller.len > 0);
    assert(caller[0] != '_');

    const language = context.front.language;
    var functions = context.listed(&.{ .name = key_of(language, caller), .role = .bare_function });

    for (0..functions.remaining()) |_| {
        const function = context.view(functions.next() orelse return false);
        const declared = name_declared(context, function);
        if (declared.len == 0) continue;
        if (caller_matches(language, &.{ .caller = caller, .candidate = declared })) return true;
    }

    return false;
}

pub fn name_declared(context: *const Context, function: View) []const u8 {
    assert(function.category() == .function);
    assert(function.span().end() <= context.source.len);

    const named = name_of(function) orelse return "";

    return bare_name(context.front_text(named));
}

fn caller_matches(
    language: Language,
    options: *const struct { caller: []const u8, candidate: []const u8 },
) bool {
    assert(options.candidate.len > 0);
    assert(options.caller.len > 0);

    if (language == .go) {
        return names_match_ignore_case(&.{ .left = options.candidate, .right = options.caller });
    }

    return std.mem.eql(u8, options.candidate, options.caller);
}

fn names_match_ignore_case(pair: *const struct { left: []const u8, right: []const u8 }) bool {
    assert(pair.left.len > 0);
    assert(pair.right.len > 0);

    var left_words = words_module.word_parts(pair.left);
    var right_words = words_module.word_parts(pair.right);

    for (0..@max(pair.left.len, pair.right.len) + 1) |_| {
        const left_word = left_words.next();
        const right_word = right_words.next();

        if (left_word == null) return right_word == null;

        const right_part = right_word orelse return false;
        if (!std.ascii.eqlIgnoreCase(left_word.?, right_part)) return false;
    }

    unreachable;
}

fn expect_count(language: scylla.Language, source: []const u8, expected: u32) !void {
    assert(languages.linted_set.contains(language));
    assert(source.len > 0);
    assert(expected <= testing.limits.diagnostic_count_max);

    var findings = try testing.analyze(@This(), language, source);
    defer findings.deinit();

    if (findings.count() != expected) findings.print();

    try std.testing.expectEqual(expected, findings.count());
}

test "TIGER-592 a python truth or membership test hands nothing over" {
    const head = "def flush_callback():\n    return 1\n\n\ndef commit(registry, rows):\n";

    const quiet = [_][]const u8{
        "    return flush_callback in registry\n",
        "    return flush_callback not in registry\n",
        "    return not flush_callback\n",
        "    if flush_callback:\n        return 1\n",
        "    if rows and (flush_callback or registry):\n        return 1\n",
        "    while flush_callback:\n        rows.pop()\n",
        "    return 1 if flush_callback else 2\n",
        "    return [row for row in rows if flush_callback]\n",
    };

    const reported = [_][]const u8{
        "    submit(flush_callback)\n",
        "    submit(rows and flush_callback)\n",
        "    return flush_callback if rows else None\n",
        "    return [flush_callback for row in rows]\n",
        "    if submit(flush_callback):\n        return 1\n",
    };

    inline for (quiet) |body| {
        try testing.expect_quiet(@This(), .python, head ++ body);
    }

    inline for (reported) |body| {
        try testing.expect_anchors(@This(), .python, head ++ body, &.{.{ 1, 5 }});
    }

    const tested = "\n\ndef check(registry):\n    if flush_callback:\n        return 1\n\n" ++
        "    return flush_callback in registry\n";

    const handed = head ++ "    submit(flush_callback)\n" ++ tested;

    try testing.expect_anchors(@This(), .python, handed, &.{.{ 1, 5 }});
}

test "a callback named after a function in the file is quiet" {
    const source = "fn read_sector() {\n    submit(read_sector_callback);\n}\n\n" ++
        "fn read_sector_callback() {\n}\n";

    try testing.expect_quiet(@This(), .rust, source);
}

test "a callback named after a called function is quiet" {
    const source = "fn run(disk: Disk) {\n    disk.read(write_callback);\n    write();\n}\n\n" ++
        "fn write_callback() {\n}\n";

    try testing.expect_quiet(@This(), .rust, source);
}

test "a callback named after a called method is quiet" {
    const source = "fn run(disk: Disk) {\n    disk.read(write_callback);\n" ++
        "    disk.write();\n}\n\nfn write_callback() {\n}\n";

    try testing.expect_quiet(@This(), .rust, source);
}

test "a function the file only calls is a helper rather than a callback" {
    const called = "fn hooked(at: u32) bool {\n    return hooked_callback(at);\n}\n\n" ++
        "fn hooked_callback(at: u32) bool {\n    return at > 0;\n}\n";

    const handed = "fn run() {\n    submit(flush_callback);\n    flush_callback();\n}\n\n" ++
        "fn flush_callback() {\n}\n";

    try testing.expect_quiet(@This(), .zig, called);

    var findings = try testing.analyze(@This(), .rust, handed);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
}

test "a callback named after nothing in the file is reported" {
    const source = "fn run() {\n    submit(flush_callback);\n}\n\nfn flush_callback() {\n}\n";
    var findings = try testing.analyze(@This(), .rust, source);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
    try std.testing.expect(std.mem.find(u8, findings.message(0), "prefix it") != null);
}

test "an odin procedure type or a foreign declaration declares no function" {
    const source = "package p\n\nBad_Free_Callback :: proc(memory: rawptr)\n\n" ++
        "Tracker :: struct {\n\tcallback: Bad_Free_Callback,\n}\n\n" ++
        "foreign import lib \"system:c\"\n\nforeign lib {\n" ++
        "\tsignal_callback :: proc(code: i32) ---\n}\n\nrun :: proc() {\n" ++
        "\tsubmit(flush_callback)\n\tinstall(signal_callback)\n}\n\n" ++
        "flush_callback :: proc() {\n}\n";

    try testing.expect_anchors(@This(), .odin, source, &.{.{ 20, 1 }});
}

test "a method the file calls through a member is a helper" {
    const source = "const Surface = struct {\n    fn update(surface: *Surface) void {\n" ++
        "        surface.colorSchemeCallback(1);\n    }\n\n" ++
        "    fn colorSchemeCallback(surface: *Surface, scheme: u32) void {\n" ++
        "        _ = surface;\n        _ = scheme;\n    }\n};\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "a method handed over as a value is still a callback" {
    const source = "const Surface = struct {\n    fn update(surface: *Surface) void {\n" ++
        "        register(Surface.colorSchemeCallback);\n        _ = surface;\n    }\n\n" ++
        "    fn colorSchemeCallback(surface: *Surface, scheme: u32) void {\n" ++
        "        _ = surface;\n        _ = scheme;\n    }\n};\n";

    var findings = try testing.analyze(@This(), .zig, source);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
}

test "a callback the file never hands over is out of reach" {
    const source = "const Surface = struct {\n" ++
        "    pub fn sizeCallback(surface: *Surface, size: u32) void {\n" ++
        "        _ = surface;\n        _ = size;\n    }\n};\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "a callback two functions hand over has no single caller" {
    const several = "fn start(timer: *Timer) void {\n    timer.run(tickCallback);\n}\n\n" ++
        "fn drain(timer: *Timer) void {\n    timer.reset(tickCallback);\n}\n\n" ++
        "fn tickCallback() void {\n}\n";

    const single = "fn start(timer: *Timer) void {\n    timer.run(tickCallback);\n}\n\n" ++
        "fn tickCallback() void {\n}\n";

    try testing.expect_quiet(@This(), .zig, several);

    var findings = try testing.analyze(@This(), .zig, single);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
}

test "a callback only a test block hands over has no function to be named after" {
    const tested = "test \"a field call\" {\n    const S = struct {\n" ++
        "        fn keyCallback(key: i32) i32 {\n            return key;\n        }\n    };\n\n" ++
        "    held = Held{ .key = S.keyCallback };\n}\n";

    const helped = "test \"a field call\" {\n    const S = struct {\n" ++
        "        fn keyCallback(key: i32) i32 {\n            return key;\n        }\n\n" ++
        "        fn run() void {\n            register(keyCallback);\n        }\n    };\n\n" ++
        "    S.run();\n}\n";

    const nested = "function listen(node) {\n    node.each((held) => {\n" ++
        "        held.on(\"key\", listenCallback);\n    });\n}\n\n" ++
        "function listenCallback(event) {\n    return event;\n}\n";

    const strayed = "function listen(node) {\n    node.each((held) => {\n" ++
        "        held.on(\"key\", pressCallback);\n    });\n}\n\n" ++
        "function pressCallback(event) {\n    return event;\n}\n";

    try testing.expect_quiet(@This(), .zig, tested);
    try testing.expect_quiet(@This(), .javascript, nested);
    try expect_count(.zig, helped, 1);
    try expect_count(.javascript, strayed, 1);
}

test "a callback that hands itself over still has its one caller" {
    const source = "fn start(timer: *Timer) void {\n    timer.run(tickCallback);\n}\n\n" ++
        "fn tickCallback(timer: *Timer) void {\n    timer.run(tickCallback);\n}\n";

    var findings = try testing.analyze(@This(), .zig, source);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
}

test "a callback named through its anonymous container is handed over" {
    const source = "fn open(grid: *Grid) void {\n    grid.open(struct {\n" ++
        "        fn grid_ready_callback(_: *Grid) void {}\n    }.grid_ready_callback);\n}\n";

    var findings = try testing.analyze(@This(), .zig, source);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
}

test "a callback that opens with the name of its one caller carries the call history" {
    const qualified = "fn scan(tree: *Tree) void {\n" ++
        "    tree.lookup(scan_lookup_callback);\n}\n\nfn scan_lookup_callback() void {}\n";

    const camel = "fn scan(tree: *Tree) void {\n    tree.lookup(scanLookupCallback);\n}\n\n" ++
        "fn scanLookupCallback() void {}\n";

    const unrelated = "fn run_query(tree: *Tree) void {\n" ++
        "    tree.lookup(scan_lookup_callback);\n}\n\nfn scan_lookup_callback() void {}\n";

    try testing.expect_quiet(@This(), .zig, qualified);
    try testing.expect_quiet(@This(), .zig, camel);

    var findings = try testing.analyze(@This(), .zig, unrelated);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
}

test "a callback whose words open with its one caller's words in another case carries it" {
    const returned = "pub fn NoopCallback(comptime T: type) Callback(T) {\n" ++
        "    return (struct {\n        fn noopCallback(_: ?*anyopaque) void {}\n" ++
        "    }).noopCallback;\n}\n";

    const exported = "package fixture\n\nfunc Scan(tree *Tree) {\n" ++
        "\ttree.Lookup(scanLookupCallback)\n}\n\nfunc scanLookupCallback() {\n}\n";

    const unrelated = "pub fn Wrap(comptime T: type) Callback(T) {\n" ++
        "    return (struct {\n        fn noopCallback(_: ?*anyopaque) void {}\n" ++
        "    }).noopCallback;\n}\n";

    try testing.expect_quiet(@This(), .zig, returned);
    try testing.expect_quiet(@This(), .go, exported);

    var findings = try testing.analyze(@This(), .zig, unrelated);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
}

test "a callback handed over through its own instance or container has its one caller" {
    const instance = "class J:\n    def tick_callback(self):\n        pass\n\n" ++
        "    def arm(self):\n        submit(self.tick_callback)\n";

    const aliased = "const W = struct {\n    const Self = " ++ "@This();\n\n" ++
        "    fn seek_callback() void {}\n\n    fn arm() void {\n" ++
        "        register(Self.seek_callback);\n    }\n};\n";

    const builtin = "fn open_callback() void {}\n\npub fn arm() void {\n" ++
        "    register(@This().open_callback);\n}\n";

    try testing.expect_anchors(@This(), .python, instance, &.{.{ 2, 9 }});
    try testing.expect_anchors(@This(), .zig, aliased, &.{.{ 4, 8 }});
    try testing.expect_anchors(@This(), .zig, builtin, &.{.{ 1, 4 }});
}

test "a callback handed over through the container's own name for itself has its one caller" {
    const rust = "struct W;\n\nimpl W {\n    fn seek_callback() {}\n\n    fn arm() {\n" ++
        "        register(Self::seek_callback);\n    }\n}\n";

    const typescript = "class W {\n    seekCallback(): void {}\n\n    arm(): void {\n" ++
        "        register(this.seekCallback);\n    }\n}\n";

    const go = "package p\n\ntype W struct{}\n\nfunc (w *W) seekCallback() {}\n\n" ++
        "func (w *W) arm() {\n\tregister(w.seekCallback)\n}\n";

    try testing.expect_anchors(@This(), .rust, rust, &.{.{ 4, 8 }});
    try testing.expect_anchors(@This(), .typescript, typescript, &.{.{ 2, 5 }});
    try testing.expect_anchors(@This(), .go, go, &.{.{ 5, 13 }});
}

test "a callback handed over only outside a function has no caller to take a prefix from" {
    const field_default = "const Runner = struct {\n" ++
        "    callback: *const fn () void = noop_callback,\n};\n\nfn noop_callback() void {}\n";

    const table = "const handlers = .{ .key = key_callback };\n\nfn key_callback() void {}\n";

    const exported = "comptime {\n    @export(&key_callback, .{ .name = \"key\" });\n}\n\n" ++
        "fn key_callback() callconv(.c) void {}\n";

    const atexit = "import atexit\n\n\ndef flush_callback():\n    pass\n\n\n" ++
        "atexit.register(flush_callback)\n";

    const signal = "def order_saved_callback(sender, instance):\n    return instance\n\n\n" ++
        "post_save.connect(order_saved_callback, sender=Order)\n";

    const mapping = "def key_callback():\n    pass\n\n\nHANDLERS = {\"key\": key_callback}\n";
    const module_inline = "process.on(\"exit\", function flushCallback() {});\n";

    const zig_function = "fn start() void {\n    register(noop_callback);\n}\n\n" ++
        "fn noop_callback() void {}\n";

    const py_function = "def start():\n    atexit.register(flush_callback)\n\n\n" ++
        "def flush_callback():\n    pass\n";

    const js_named = "function listen(node) {\n" ++
        "    node.on(\"key\", function listenKeyCallback(event) {\n        return event;\n" ++
        "    });\n}\n";

    const js_strayed = "function listen(node) {\n" ++
        "    node.on(\"key\", function pressCallback(event) {\n        return event;\n" ++
        "    });\n}\n";

    try testing.expect_quiet(@This(), .zig, field_default);
    try testing.expect_quiet(@This(), .zig, table);
    try testing.expect_quiet(@This(), .zig, exported);
    try testing.expect_quiet(@This(), .python, atexit);
    try testing.expect_quiet(@This(), .python, signal);
    try testing.expect_quiet(@This(), .python, mapping);
    try testing.expect_quiet(@This(), .javascript, module_inline);
    try testing.expect_quiet(@This(), .javascript, js_named);
    try expect_count(.zig, zig_function, 1);
    try expect_count(.python, py_function, 1);
    try expect_count(.javascript, js_strayed, 1);
}

test "TIGER-1685 an expression that is returned, yielded, or an element is not in place" {
    const expression = "function pressCallback(event) {\n        return event;\n    }";

    const quiet = [_][]const u8{
        "function wire() {\n    return " ++ expression ++ ";\n}\n",
        "function wire() {\n    return [" ++ expression ++ "];\n}\n",
        "function* wire() {\n    yield " ++ expression ++ ";\n}\n",
        "function wire() {\n    return <A render={" ++ expression ++ "} />;\n}\n",
    };

    const reported = [_][]const u8{
        "function wire(node) {\n    node.on(\"key\", " ++ expression ++ ");\n}\n",
        "function wire() {\n    return { press: " ++ expression ++ " };\n}\n",
        "function wire(node) {\n    node.press = " ++ expression ++ ";\n}\n",
    };

    for (quiet) |source| try testing.expect_quiet(@This(), .javascript, source);
    for (reported) |source| try expect_count(.javascript, source, 1);
}

test "a property read, attribute access, or comparison hands nothing over" {
    const property = "class Client:\n    @property\n    def error_callback(self):\n" ++
        "        return self._error_callback\n\n    @error_callback.setter\n" ++
        "    def error_callback(self, value):\n        self._error_callback = value\n\n" ++
        "    def run(self):\n        submit(self.error_callback)\n";

    const cached = "class Client:\n    @cached_property\n    def error_callback(self):\n" ++
        "        return self._error_callback\n\n    def run(self):\n" ++
        "        submit(self.error_callback)\n";

    const attributes = "def flush_callback():\n    pass\n\n\ndef run():\n" ++
        "    flush_callback.cache_clear()\n    return flush_callback.__name__\n";

    const identity = "def flush_callback():\n    pass\n\n\ndef run(handler):\n" ++
        "    return handler is flush_callback or handler is not flush_callback\n";

    const identity_left = "def flush_callback():\n    pass\n\n\ndef run(handler):\n" ++
        "    return flush_callback is handler or flush_callback is not handler\n";

    const zig_compared = "fn run(callback: *const fn () void) bool {\n" ++
        "    return callback == &key_callback or callback != &key_callback;\n}\n\n" ++
        "fn key_callback() void {}\n";

    const method_handed = "class Client:\n    def error_callback(self):\n        pass\n\n" ++
        "    def run(self):\n        submit(self.error_callback)\n";

    const zig_handed = "fn run() void {\n    register(&key_callback);\n}\n\n" ++
        "fn key_callback() void {}\n";

    try testing.expect_quiet(@This(), .python, property);
    try testing.expect_quiet(@This(), .python, cached);
    try testing.expect_quiet(@This(), .python, attributes);
    try testing.expect_quiet(@This(), .python, identity);
    try testing.expect_quiet(@This(), .python, identity_left);
    try testing.expect_quiet(@This(), .zig, zig_compared);
    try expect_count(.python, method_handed, 1);
    try expect_count(.zig, zig_handed, 1);
}

test "a python method call on a function does not hand it over" {
    const cleared = "def area(width: int, height: int) -> int:\n    return width * height\n\n\n" ++
        "def reset():\n    area.cache_clear()\n";

    const handed = "def area(width: int, height: int) -> int:\n    return width * height\n\n\n" ++
        "def run():\n    submit(area)\n";

    var clear_fixture: testing.Fixture = undefined;
    var clear_hand_overs: HandOvers = undefined;

    try clear_fixture.init(.python, cleared);
    defer clear_fixture.deinit();

    clear_hand_overs.begin();

    var clear_functions = clear_fixture.context.views(.function);
    const clear_area = clear_functions.next().?;

    try std.testing.expect(!clear_hand_overs.covers(&clear_fixture.context, clear_area));
    try std.testing.expect(!HandOvers.handed_over(&clear_fixture.context, clear_area));

    var hand_fixture: testing.Fixture = undefined;
    var hand_overs: HandOvers = undefined;

    try hand_fixture.init(.python, handed);
    defer hand_fixture.deinit();

    hand_overs.begin();

    var hand_functions = hand_fixture.context.views(.function);
    const handed_area = hand_functions.next().?;

    try std.testing.expect(hand_overs.covers(&hand_fixture.context, handed_area));
    try std.testing.expect(HandOvers.handed_over(&hand_fixture.context, handed_area));
}

test "a leading underscore on a private callback or caller is ignored when matching" {
    const called = "class Runner:\n    def _read_callback(self):\n        pass\n\n" ++
        "    def run(self):\n        self.disk.read(self._read_callback)\n";

    const declared_private = "def flush():\n    pass\n\n\ndef _flush_callback():\n    pass\n\n" ++
        "\ndef run():\n    submit(_flush_callback)\n";

    const declared_reverse = "def _flush():\n    pass\n\n\ndef flush_callback():\n    pass\n\n" ++
        "\ndef run():\n    submit(flush_callback)\n";

    const bare = "def __callback():\n    pass\n\n\ndef run():\n    submit(__callback)\n";

    const unrelated = "def _other_callback():\n    pass\n\n\ndef run():\n" ++
        "    submit(_other_callback)\n";

    try testing.expect_quiet(@This(), .python, called);
    try testing.expect_quiet(@This(), .python, declared_private);
    try testing.expect_quiet(@This(), .python, declared_reverse);
    try testing.expect_quiet(@This(), .python, bare);
    try expect_count(.python, unrelated, 1);
}

test "a method call receiver is not part of the called function name" {
    const outer_done = "def other(outer):\n    return outer.done()\n\n\n" ++
        "def shield(outer):\n    submit(outer_done_callback)\n\n\n" ++
        "def outer_done_callback():\n    return 1\n";

    const disk_read = "class Runner:\n    def run(self):\n        self.disk.read()\n" ++
        "        submit(disk_read_callback)\n\n\n" ++
        "def disk_read_callback():\n    return 1\n";

    const bare_method = "class Runner:\n    def run(self):\n        self.disk.read()\n" ++
        "        submit(read_callback)\n\n\n" ++
        "def read_callback():\n    return 1\n";

    try expect_count(.python, outer_done, 1);
    try expect_count(.python, disk_read, 1);
    try testing.expect_quiet(@This(), .python, bare_method);
}

test "javascript typeof, checks, instanceof, getters, and tagged templates hand nothing over" {
    const source = "function tickCallback() {}\n" ++
        "export function check() {\n    return typeof tickCallback;\n}\n" ++
        "export function test() {\n    if (tickCallback) {\n        return !tickCallback;\n" ++
        "    }\n    return tickCallback instanceof Function;\n}\n" ++
        "export function arm(timer) {\n    timer.run(tickCallback);\n}\n" ++
        "function formatCallback(strings) {\n    return strings.join(\"\");\n}\n" ++
        "export function render() {\n    return formatCallback`text`;\n}\n" ++
        "export class Player {\n    get valueCallback() {\n        return () => 1;\n    }\n" ++
        "    start(timer) {\n        timer.run(this.valueCallback);\n    }\n}\n";

    try testing.expect_anchors(@This(), .javascript, source, &.{.{ 1, 10 }});
}

test "javascript object literal method and in-place function expressions report" {
    const object_method = "const handlers = {\n    pressCallback(event) {\n" ++
        "        return event;\n    },\n};\nexport function listen(node) {\n" ++
        "    node.on(\"key\", handlers.pressCallback);\n}\n";

    const object_this = "const handlers = {\n    pressCallback(event) {\n" ++
        "        return event;\n    },\n    listen(node) {\n" ++
        "        node.on(\"key\", this.pressCallback);\n    },\n};\n";

    const assigned_in_place = "function wire(agent) {\n" ++
        "    agent.callback = function wrapCallback(request) {\n        return request;\n" ++
        "    };\n}\n";

    const bound_anonymous = "function listen(node) {\n" ++
        "    const pressHandlerCallback = function (event) {\n        return event;\n    };\n" ++
        "    node.on(\"key\", pressHandlerCallback);\n}\n";

    try testing.expect_anchors(@This(), .javascript, object_method, &.{.{ 2, 5 }});
    try testing.expect_anchors(@This(), .javascript, object_this, &.{.{ 2, 5 }});
    try testing.expect_anchors(@This(), .javascript, assigned_in_place, &.{.{ 2, 31 }});
    try testing.expect_quiet(@This(), .javascript, bound_anonymous);
}

test "TIGER-1589 go claimed caller matching ignores case across exported and unexported names" {
    const declared_exported = "package p\n\ntype Disk struct{}\n\n" ++
        "func (d *Disk) Read() {}\n\n" ++
        "func (d *Disk) Tick() { submit(readCallback) }\n\n" ++
        "func readCallback() {}\n";

    const called_exported = "package p\n\ntype Disk struct{}\n\n" ++
        "func (d *Disk) Tick(file *File) {\n\tfile.Read(nil)\n\tsubmit(readCallback)\n}\n\n" ++
        "func readCallback() {}\n";

    const exported_callback = "package p\n\ntype Disk struct{}\n\n" ++
        "func (d *Disk) read() {}\n\n" ++
        "func (d *Disk) Tick() { submit(ReadCallback) }\n\n" ++
        "func ReadCallback() {}\n";

    const unrelated = "package p\n\ntype Disk struct{}\n\n" ++
        "func (d *Disk) Write() {}\n\n" ++
        "func (d *Disk) Tick() { submit(readCallback) }\n\n" ++
        "func readCallback() {}\n";

    try testing.expect_quiet(@This(), .go, declared_exported);
    try testing.expect_quiet(@This(), .go, called_exported);
    try testing.expect_quiet(@This(), .go, exported_callback);
    try expect_count(.go, unrelated, 1);
}

test "TIGER-1438 rust callbacks handed over in macros report while macro calls stay quiet" {
    const vector_macro = "struct Worker;\n\nimpl Worker {\n" ++
        "    pub fn tick(&self) {\n        let list: Vec<fn()> = vec![macro_callback];\n" ++
        "        submit(list[0]);\n    }\n}\n\nfn macro_callback() {}\n";

    const print_macro = "pub fn tick() {\n    println!(\"{:?}\", print_callback as fn());\n}\n\n" ++
        "fn print_callback() {}\n";

    const method_macro = "struct Worker;\n\nimpl Worker {\n    fn seek_callback() {}\n\n" ++
        "    pub fn tick(&self) {\n        let list = vec![Self::seek_callback];\n" ++
        "        submit(list[0]);\n    }\n}\n";

    const prefixed_quiet = "pub fn tick() {\n    let list = vec![tick_callback];\n" ++
        "    submit(list[0]);\n}\n\nfn tick_callback() {}\n";

    const direct_macro_call = "pub fn tick() {\n    dbg!(helper_callback());\n" ++
        "    assert!(other == helper_callback);\n    let _ = stringify!(helper_callback);\n" ++
        "}\n\nfn helper_callback() -> u32 {\n    1\n}\n";

    try testing.expect_anchors(@This(), .rust, vector_macro, &.{.{ 10, 4 }});
    try testing.expect_anchors(@This(), .rust, print_macro, &.{.{ 5, 4 }});
    try testing.expect_anchors(@This(), .rust, method_macro, &.{.{ 4, 8 }});
    try testing.expect_quiet(@This(), .rust, prefixed_quiet);
    try testing.expect_quiet(@This(), .rust, direct_macro_call);
}

test "a rust callback that an equality assertion compares is not handed over" {
    const quiet = [_][]const u8{
        "assert_eq!(f, held_callback as fn());",
        "assert_ne!(held_callback as fn(), f, \"message {}\", 1);",
        "debug_assert_eq!(f, held_callback as fn(),);",
        "debug_assert_ne!(f, held_callback as fn());",
        "std::assert_eq!(f, crate::held_callback as fn());",
        "assert_eq! { f, held_callback as fn() }",
        "assert_eq!(f, (held_callback as fn()));",
        "assert_eq!((f, 1), (held_callback as fn(), 1));",
        "assert_eq!([f, f], [held_callback as fn(), f]);",
        "assert_eq!(&f, &(held_callback as fn()));",
        "let local = held_callback; assert_eq!(f, local as fn());",
        "assert!(std::ptr::fn_addr_eq(f, held_callback as fn()));",
        "if std::ptr::fn_addr_eq(held_callback as fn(), f) {}",
    };

    const reported = [_][]const u8{
        "assert_eq!(f, f, \"{:?}\", held_callback as fn());",
        "assert_eq!((), submit(held_callback));",
        "assert_eq!(Some(f), Some(held_callback as fn()));",
        "assert_eq!(f, f); submit(held_callback);",
        "let local = held_callback; assert_eq!(f, f, \"{:?}\", local as fn());",
    };

    var buffer: [256]u8 = undefined;
    const source = "fn held_callback() {{}}\n\npub fn run(f: fn()) {{\n    {s}\n}}\n";

    for (quiet) |statement| {
        errdefer std.debug.print("{s}\n", .{statement});

        const written = try std.mem.print(&buffer, source, .{statement});

        try testing.expect_quiet(@This(), .rust, written);
    }

    for (reported) |statement| {
        errdefer std.debug.print("{s}\n", .{statement});

        const written = try std.mem.print(&buffer, source, .{statement});

        try testing.expect_anchors(@This(), .rust, written, &.{.{ 1, 4 }});
    }
}

test "TIGER-1587 local alias hand-overs attribute the callback to the declaring function" {
    const zig_reported = "fn flush(replica: *Replica) void {\n" ++
        "    const handler = &write_callback;\n" ++
        "    replica.storage.submit(handler);\n}\n\nfn write_callback() void {}\n";

    const zig_chained = "fn flush(replica: *Replica) void {\n" ++
        "    const first = &write_callback;\n" ++
        "    const second = first;\n" ++
        "    replica.storage.submit(second);\n}\n\nfn write_callback() void {}\n";

    const zig_prefixed = "fn flush(replica: *Replica) void {\n" ++
        "    const handler = &flush_write_callback;\n" ++
        "    replica.storage.submit(handler);\n}\n\nfn flush_write_callback() void {}\n";

    const zig_called_only = "fn flush(replica: *Replica) void {\n" ++
        "    const handler = &write_callback;\n" ++
        "    handler(replica);\n}\n\nfn write_callback(replica: *Replica) void { _ = replica; }\n";

    const py_reported = "def flush(storage):\n    handler = write_callback\n" ++
        "    storage.submit(handler)\n\n\ndef write_callback():\n    pass\n";

    const js_reported = "function flush(storage) {\n    const handler = writeCallback;\n" ++
        "    storage.submit(handler);\n}\n\nfunction writeCallback() {}\n";

    const go_reported = "package p\n\nfunc flush(storage *Storage) {\n" ++
        "\thandler := writeCallback\n\tstorage.Submit(handler)\n}\n\nfunc writeCallback() {}\n";

    const rust_reported = "fn flush(storage: &Storage) {\n    let handler = write_callback;\n" ++
        "    storage.submit(handler);\n}\n\nfn write_callback() {}\n";

    const rust_macro_alias = "fn flush() {\n    let handler = write_callback;\n" ++
        "    let list = vec![handler];\n    submit(list[0]);\n}\n\nfn write_callback() {}\n";

    const odin_reported = "package p\n\nflush :: proc(storage: ^Storage) {\n" ++
        "\thandler := write_callback\n\tsubmit(storage, handler)\n}\n\n" ++
        "write_callback :: proc() {}\n";

    try testing.expect_anchors(@This(), .zig, zig_reported, &.{.{ 6, 4 }});
    try testing.expect_anchors(@This(), .zig, zig_chained, &.{.{ 7, 4 }});
    try testing.expect_quiet(@This(), .zig, zig_prefixed);
    try testing.expect_quiet(@This(), .zig, zig_called_only);
    try testing.expect_anchors(@This(), .python, py_reported, &.{.{ 6, 5 }});
    try testing.expect_anchors(@This(), .javascript, js_reported, &.{.{ 6, 10 }});
    try testing.expect_anchors(@This(), .typescript, js_reported, &.{.{ 6, 10 }});
    try testing.expect_anchors(@This(), .go, go_reported, &.{.{ 8, 6 }});
    try testing.expect_anchors(@This(), .rust, rust_reported, &.{.{ 6, 4 }});
    try testing.expect_anchors(@This(), .rust, rust_macro_alias, &.{.{ 7, 4 }});
    try testing.expect_anchors(@This(), .odin, odin_reported, &.{.{ 8, 1 }});
}

test "TIGER-1692 class and type calls do not satisfy a callback's claimed caller" {
    const py_local_class = "class Error:\n    def __init__(self, msg):\n        self.msg = msg\n" ++
        "\n\ndef error_callback(msg):\n    print(msg)\n\n\ndef tick(register):\n" ++
        "    register(error_callback)\n    return Error(\"bad\")\n";

    const py_imported_class = "from errors import Warning\n\n\ndef warning_callback(msg):\n" ++
        "    print(msg)\n\n\ndef tick(register):\n    register(warning_callback)\n" ++
        "    return Warning()\n";

    const py_lowercase_class = "class error:\n    pass\n\n\ndef error_callback():\n" ++
        "    pass\n\n\ndef tick(register):\n    register(error_callback)\n    return error()\n";

    const py_real_function = "def warning():\n    return 1\n\n\ndef warning_callback(msg):\n" ++
        "    print(msg)\n\n\ndef tick(register):\n    register(warning_callback)\n" ++
        "    return warning()\n";

    const js_new_class = "import { Warning } from \"./errors.mjs\";\n\n" ++
        "function warningCallback(msg) {\n    console.log(msg);\n}\n\n" ++
        "export function tick(register) {\n    register(warningCallback);\n" ++
        "    return new Warning();\n}\n";

    const js_new_lower = "function warningCallback(msg) {\n    console.log(msg);\n}\n\n" ++
        "export function tick(register) {\n    register(warningCallback);\n" ++
        "    return new warning();\n}\n";

    const js_real_function = "function warningCallback(msg) {\n    console.log(msg);\n}\n\n" ++
        "export function tick(register) {\n    register(warningCallback);\n" ++
        "    return warning();\n}\n";

    const go_type_conversion = "package p\n\ntype Status int\n\nfunc submit(f func()) {}\n\n" ++
        "func statusCallback() {}\n\nfunc Tick(raw int) Status {\n    submit(statusCallback)\n" ++
        "    return Status(raw)\n}\n";

    const go_builtin_conversion = "package p\n\nfunc submit(f func()) {}\n\n" ++
        "func errorCallback() {}\n\nfunc Tick(raw error) error {\n    submit(errorCallback)\n" ++
        "    return error(raw)\n}\n";

    const go_method_beside_type = "package p\n\ntype Status int\n\nfunc submit(f func()) {}\n\n" ++
        "func statusCallback() {}\n\nfunc Tick(source Source) {\n    source.Status()\n" ++
        "    submit(statusCallback)\n}\n";

    const rust_tuple_struct = "struct Error(u32);\n\nfn error_callback() {}\n\n" ++
        "fn tick() -> Error {\n    submit(error_callback);\n    Error(1)\n}\n";

    try testing.expect_anchors(@This(), .python, py_local_class, &.{.{ 6, 5 }});
    try testing.expect_anchors(@This(), .python, py_imported_class, &.{.{ 4, 5 }});
    try testing.expect_anchors(@This(), .python, py_lowercase_class, &.{.{ 5, 5 }});
    try testing.expect_quiet(@This(), .python, py_real_function);
    try testing.expect_anchors(@This(), .javascript, js_new_class, &.{.{ 3, 10 }});
    try testing.expect_anchors(@This(), .typescript, js_new_class, &.{.{ 3, 10 }});
    try testing.expect_anchors(@This(), .javascript, js_new_lower, &.{.{ 1, 10 }});
    try testing.expect_quiet(@This(), .javascript, js_real_function);
    try testing.expect_anchors(@This(), .go, go_type_conversion, &.{.{ 7, 6 }});
    try testing.expect_anchors(@This(), .go, go_builtin_conversion, &.{.{ 5, 6 }});
    try testing.expect_quiet(@This(), .go, go_method_beside_type);
    try testing.expect_anchors(@This(), .rust, rust_tuple_struct, &.{.{ 3, 4 }});
}

test "TIGER-1022 the hash of a private name is no part of the words compared" {
    const quiet =
        \\class Player {
        \\    #seekCallback() {}
        \\    seek(timer) {
        \\        timer.run(this.#seekCallback);
        \\    }
        \\    #tickCallback() {}
        \\    #tick(timer) {
        \\        timer.run(this.#tickCallback);
        \\    }
        \\    openCallback() {}
        \\    #open(timer) {
        \\        timer.run(this.openCallback);
        \\    }
        \\}
        \\
    ;

    const reported =
        \\class Player {
        \\    #seekCallback() {}
        \\    move(timer) {
        \\        timer.run(this.#seekCallback);
        \\    }
        \\}
        \\
    ;

    try testing.expect_quiet(@This(), .javascript, quiet);
    try testing.expect_anchors(@This(), .javascript, reported, &.{.{ 2, 5 }});
}

test "TIGER-1904 the name that a base class declares is quiet without a prefix" {
    const python =
        \\from typing import override
        \\
        \\
        \\class Child(Base):
        \\    @override
        \\    def read_callback(self):
        \\        return self
        \\
        \\    def write_callback(self):
        \\        return self
        \\
        \\    def submit(self):
        \\        self.queue.put(self.read_callback)
        \\        self.queue.put(self.write_callback)
        \\
    ;

    const typescript =
        \\class Child extends Base {
        \\    override readCallback(): void {
        \\        console.log(this);
        \\    }
        \\
        \\    writeCallback(): void {
        \\        console.log(this);
        \\    }
        \\
        \\    submit(): void {
        \\        this.queue.put(this.readCallback);
        \\        this.queue.put(this.writeCallback);
        \\    }
        \\}
        \\
    ;

    try testing.expect_anchors(@This(), .python, python, &.{.{ 9, 9 }});
    try testing.expect_anchors(@This(), .typescript, typescript, &.{.{ 6, 5 }});
}
