const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const safety = @import("../safety.zig");
const scan = scylla.scan;
const testing = @import("../testing.zig");
const Context = @import("../context.zig");
const Rule = scylla.Rule;
const Settings = @import("../../linter.zig").Settings;
const Sink = scylla.rule.Sink;
const Span = scylla.Span;
const TestScope = @import("../test_scope.zig");
const Token = scylla.Token;
const TokenRange = Context.TokenRange;

const Macro = struct {
    body: TokenRange,
    declares_tests: bool,
    keyword: u32,
    name: Span,
};

const Table = struct {
    count: u32,
    macros: [macro_count_max]Macro,

    fn held(table: *const Table) []const Macro {
        assert(table.count <= macro_count_max);

        const macros = table.macros[0..table.count];

        assert(macros.len == table.count);

        return macros;
    }
};

pub const rule: Rule = .{
    .citations = &.{
        .{
            .standard = "NASA",
            .text = "NASA P10 Rule 8: \"The use of the preprocessor must be limited to the " ++
                "inclusion of header files and simple macro definitions. Token pasting, " ++
                "variable argument lists (ellipses), and recursive macro calls are not allowed. " ++
                "All macros must expand into complete syntactic units.\"",
        },
    },
    .code = "TS018",
    .default_on = false,
    .description = "A macro stays small, because a reader cannot step through an expansion.",
    .explanation = "",
    .fix_title = "",
    .fixable = .never,
    .group = .stable,
    .name = "no-complex-macros",
    .severity = .warning,
    .summary = "A macro must not hide control flow from static analysis",
    .url = "",
};

const crate_roots = [_][]const u8{ "crate", "self", "super" };
const macro_count_max: u32 = 64;
const macro_word = "macro_rules";
const pasting_macros = [_][]const u8{ "concat_idents", "paste" };
const path_segment_max: u32 = 8;

const procedural_attributes = [_][]const u8{
    "proc_macro",
    "proc_macro_attribute",
    "proc_macro_derive",
};

const test_attribute_names = [_][]const u8{ "bench", "test" };

pub fn run(context: *const Context, sink: *Sink) void {
    var table: Table = .{ .count = 0, .macros = undefined };

    macros_collect(context, &table);

    assert(table.count <= macro_count_max);

    for (context.tokens, 0..) |token, position| {
        const index: u32 = @intCast(position);

        if (token.kind != .identifier) continue;

        const name = context.text(token);

        if (names_a_procedural_macro(context, index, name)) {
            sink.report(token.span(), "the procedural macro is an unrestricted expansion");

            continue;
        }

        const bang = context.significant_after(index) orelse continue;
        if (!context.tokens[bang].is_punctuation(.bang)) continue;

        if (scan.word_in(&pasting_macros, name)) {
            sink.report(token.span(), "the macro pastes tokens into new names");

            continue;
        }

        if (!std.mem.eql(u8, name, macro_word)) continue;
        if (!complex(context, table.held(), index)) continue;
        if (tabulates_tests(context, table.held(), index)) continue;

        assert(bang > index);

        sink.report(
            token.span(),
            "the macro is long or repeats; keep an expansion small enough to read",
        );
    }
}

fn complex(context: *const Context, table: []const Macro, index: u32) bool {
    assert(index < context.tokens.len);
    assert(table.len <= macro_count_max);

    const named = macro_name_after(context, index) orelse return false;
    const body = macro_body(context, named) orelse return false;
    const span = body_span(context, body);
    const lines = context.lines_of(span);

    assert(span.end() <= context.source.len);

    if (lines > context.settings.thresholds.function_lines_max) return true;
    if (has_repetition(context, body)) return true;
    if (invokes(context, body, context.text(context.tokens[named]))) return true;
    return reaches_itself(context, table, index);
}

fn tabulates_tests(context: *const Context, table: []const Macro, index: u32) bool {
    assert(index < context.tokens.len);
    assert(table.len <= macro_count_max);

    const origin = held_at(table, index) orelse return false;

    assert(origin < table.len);

    if (!expands_to_tests(context, table, origin)) return false;
    return TestScope.holds(context, context.tokens[index].offset);
}

fn expands_to_tests(context: *const Context, table: []const Macro, origin: usize) bool {
    assert(origin < table.len);
    assert(table.len <= macro_count_max);

    if (table[origin].declares_tests) return true;

    const declared = for (table) |held| {
        if (held.declares_tests) break true;
    } else false;

    if (!declared) return false;

    const reached = reached_from(context, table, origin);

    for (table, reached[0..table.len]) |held, touched| {
        if (!touched) continue;
        if (held.declares_tests) return true;
    }

    return false;
}

fn holds_a_test(context: *const Context, body: TokenRange) bool {
    assert(body.start <= body.end);
    assert(body.end < context.tokens.len);

    const tokens = context.tokens;

    for (body.start + 1..body.end) |position| {
        const index: u32 = @intCast(position);
        const token = tokens[index];
        if (!token.is_punctuation(.other)) continue;
        if (!std.mem.eql(u8, context.text(token), "#")) continue;

        const open = significant_after_in(context, .{
            .index = index,
            .limit = body.end,
        }) orelse continue;

        if (!tokens[open].is_punctuation(.bracket_open)) continue;

        const ident = significant_after_in(context, .{
            .index = open,
            .limit = body.end,
        }) orelse continue;

        if (tokens[ident].kind != .identifier) continue;
        if (!scan.word_in(&test_attribute_names, context.text(tokens[ident]))) continue;

        const close = significant_after_in(context, .{
            .index = ident,
            .limit = body.end,
        }) orelse continue;

        if (tokens[close].is_punctuation(.bracket_close)) return true;
    }

    return false;
}

fn names_a_procedural_macro(context: *const Context, index: u32, name: []const u8) bool {
    assert(index < context.tokens.len);

    if (!scan.word_in(&procedural_attributes, name)) return false;
    if (index == 0) return false;

    const bracket = context.tokens[index - 1];
    if (!bracket.is_punctuation(.bracket_open)) return false;

    assert(bracket.offset <= context.tokens[index].offset);

    return safety.attribute_marked(context, bracket.offset);
}

fn macros_collect(context: *const Context, table: *Table) void {
    assert(table.count == 0);

    for (context.tokens, 0..) |token, position| {
        const index: u32 = @intCast(position);

        if (table.count == macro_count_max) break;
        if (token.kind != .identifier) continue;
        if (!std.mem.eql(u8, context.text(token), macro_word)) continue;

        const named = macro_name_after(context, index) orelse continue;
        const body = macro_body(context, named) orelse continue;

        table.macros[table.count] = .{
            .body = body,
            .declares_tests = holds_a_test(context, body),
            .keyword = index,
            .name = context.tokens[named].span(),
        };

        table.count += 1;
    }

    assert(table.count <= macro_count_max);
}

fn reaches_itself(context: *const Context, table: []const Macro, index: u32) bool {
    assert(index < context.tokens.len);
    assert(table.len <= macro_count_max);

    const origin = held_at(table, index) orelse return false;

    assert(origin < table.len);

    return reached_from(context, table, origin)[origin];
}

fn held_at(table: []const Macro, index: u32) ?usize {
    assert(table.len <= macro_count_max);
    assert(index < std.math.maxInt(u32));

    for (table, 0..) |held, position| {
        if (held.keyword == index) return position;
    }

    return null;
}

fn reached_from(
    context: *const Context,
    table: []const Macro,
    origin: usize,
) [macro_count_max]bool {
    assert(origin < table.len);
    assert(table.len <= macro_count_max);

    var reached: [macro_count_max]bool = @splat(false);
    var stack: [macro_count_max]usize = @splat(0);
    var depth: u32 = 1;

    stack[0] = origin;

    for (0..macro_count_max * macro_count_max) |_| {
        if (depth == 0) break;

        depth -= 1;

        const body = table[stack[depth]].body;

        for (table, 0..) |held, target| {
            if (reached[target]) continue;
            if (!invokes(context, body, context.span_text(held.name))) continue;

            assert(depth < macro_count_max);

            reached[target] = true;
            stack[depth] = target;
            depth += 1;
        }
    }

    return reached;
}

fn has_repetition(context: *const Context, body: TokenRange) bool {
    assert(body.start <= body.end);
    assert(body.end < context.tokens.len);

    const tokens = context.tokens;

    for (body.start + 1..body.end) |position| {
        const index: u32 = @intCast(position);
        if (!is_dollar(context, tokens[index])) continue;

        const next = significant_after_in(context, .{
            .index = index,
            .limit = body.end,
        }) orelse continue;

        if (tokens[next].is_punctuation(.paren_open)) return true;
    }

    return false;
}

fn invokes(context: *const Context, body: TokenRange, name: []const u8) bool {
    assert(body.start <= body.end);
    assert(body.end < context.tokens.len);
    assert(name.len > 0);

    const tokens = context.tokens;

    for (body.start + 1..body.end) |position| {
        const index: u32 = @intCast(position);
        const token = tokens[index];
        if (token.kind != .identifier) continue;
        if (!std.mem.eql(u8, context.text(token), name)) continue;

        const after = significant_after_in(context, .{
            .index = index,
            .limit = body.end,
        }) orelse continue;

        if (!tokens[after].is_punctuation(.bang)) continue;

        if (significant_before_in(context, .{ .index = index, .open = body.start })) |before| {
            if (is_dollar(context, tokens[before])) continue;
        }

        if (!rooted_elsewhere(context, .{ .open = body.start, .start = index })) return true;
    }

    return false;
}

fn rooted_elsewhere(context: *const Context, bounds: struct { open: u32, start: u32 }) bool {
    assert(bounds.open < bounds.start);
    assert(bounds.start < context.tokens.len);

    const tokens = context.tokens;

    const initial = significant_before_in(context, .{
        .index = bounds.start,
        .open = bounds.open,
    }) orelse return false;

    if (!context.is_path_separator(tokens[initial])) return false;

    var separator = initial;

    for (0..path_segment_max) |_| {
        const segment = significant_before_in(context, .{
            .index = separator,
            .open = bounds.open,
        }) orelse return true;

        const token = tokens[segment];
        if (!is_path_segment(context, token)) return true;

        const previous = significant_before_in(context, .{ .index = segment, .open = bounds.open });

        if (previous) |held| {
            if (context.is_path_separator(tokens[held])) {
                separator = held;

                continue;
            }
        }

        const root = context.text(token);

        if (previous) |held| {
            if (is_dollar(context, tokens[held])) return !std.mem.eql(u8, root, "crate");
        }

        return !scan.word_in(&crate_roots, root);
    }

    return true;
}

fn is_dollar(context: *const Context, token: Token) bool {
    assert(token.end() <= context.source.len);

    if (!token.is_punctuation(.other)) return false;
    return std.mem.eql(u8, context.text(token), "$");
}

fn is_path_segment(context: *const Context, token: Token) bool {
    assert(token.end() <= context.source.len);

    if (token.kind == .identifier) return true;
    if (token.kind != .keyword) return false;
    return scan.word_in(&crate_roots, context.text(token));
}

fn significant_after_in(context: *const Context, bounds: struct { index: u32, limit: u32 }) ?u32 {
    assert(bounds.index < bounds.limit);
    assert(bounds.limit <= context.tokens.len);

    for (context.tokens[bounds.index + 1 .. bounds.limit], bounds.index + 1..) |token, position| {
        if (Token.is_significant(token.kind)) return @intCast(position);
    }

    return null;
}

fn significant_before_in(context: *const Context, bounds: struct { index: u32, open: u32 }) ?u32 {
    assert(bounds.open < bounds.index);
    assert(bounds.index <= context.tokens.len);

    const steps = bounds.index - bounds.open - 1;

    for (0..steps) |step| {
        const cursor = bounds.index - 1 - @as(u32, @intCast(step));

        if (Token.is_significant(context.tokens[cursor].kind)) {
            assert(cursor > bounds.open);

            return cursor;
        }
    }

    return null;
}

fn macro_name_after(context: *const Context, keyword: u32) ?u32 {
    assert(keyword < context.tokens.len);

    const bang = context.significant_after(keyword) orelse return null;
    if (!context.tokens[bang].is_punctuation(.bang)) return null;

    const named = context.significant_after(bang) orelse return null;
    if (context.tokens[named].kind != .identifier) return null;

    assert(named > keyword);

    return named;
}

fn macro_body(context: *const Context, named: u32) ?TokenRange {
    assert(named < context.tokens.len);

    const open = context.significant_after(named) orelse return null;
    if (!context.tokens[open].opens_a_group_or_block()) return null;

    const close = context.pairs.partner_of(open) orelse @as(u32, @intCast(context.tokens.len - 1));
    if (close < open) return null;

    assert(close < context.tokens.len);

    return .{ .end = close, .start = open };
}

fn body_span(context: *const Context, body: TokenRange) Span {
    assert(body.start <= body.end);
    assert(body.end < context.tokens.len);

    const start = context.tokens[body.start].offset;
    const stop = context.tokens[body.end].end();

    assert(stop >= start);

    return .between(.{ .start = start, .stop = stop });
}

fn macro_lines(
    gpa: std.mem.Allocator,
    options: *const struct { line: []const u8, opening: []const u8 },
    count: u32,
) ![]u8 {
    assert(count > 0);
    assert(options.line.len > 0);

    var source: std.ArrayList(u8) = .empty;
    errdefer source.deinit(gpa);

    try source.appendSlice(gpa, options.opening);

    for (0..count) |_| try source.appendSlice(gpa, options.line);

    return source.toOwnedSlice(gpa);
}

fn expect_count(source: []const u8, expected: u32) !void {
    assert(source.len > 0);
    assert(expected <= testing.limits.diagnostic_count_max);

    var findings = try testing.analyze(@This(), .rust, source);
    defer findings.deinit();

    if (findings.count() != expected) findings.print();

    try std.testing.expectEqual(expected, findings.count());
}

test "a long macro inside a test module is reported" {
    const gpa = std.testing.allocator;
    const opening = "#[cfg(test)]\nmod tests {\n    macro_rules! cases {\n";
    const lines = Settings.Thresholds.default.function_lines_max;

    const body = try macro_lines(
        gpa,
        &.{ .line = "        () => {};\n", .opening = opening },
        lines,
    );

    defer gpa.free(body);

    const source = try std.mem.concat(gpa, u8, &.{ body, "    }\n}\n" });
    defer gpa.free(source);

    try expect_count(source, 1);
}

test "a test table in test code is quiet" {
    const source = "#[cfg(test)]\nmod tests {\n    macro_rules! cases {\n" ++
        "        ($name:ident) => {\n            cases!($name, 1);\n        };\n" ++
        "        ($name:ident, $value:expr) => {\n            #[test]\n" ++
        "            fn $name() {\n                assert_eq!($value, 1);\n" ++
        "            }\n        };\n    }\n\n    macro_rules! each {\n" ++
        "        ($($name:ident),*) => {\n            $(cases!($name);)*\n" ++
        "        };\n    }\n\n    macro_rules! timed {\n" ++
        "        ($($name:ident),*) => {\n            $(#[bench]\n" ++
        "            fn $name(bencher: &mut Bencher) {})*\n        };\n    }\n}\n";

    try testing.expect_quiet(@This(), .rust, source);
}

test "a test table outside test code and a recursive test helper are reported" {
    const table = "macro_rules! cases {\n    ($name:ident) => {\n        cases!($name, 1);\n" ++
        "    };\n    ($name:ident, $value:expr) => {\n        #[test]\n" ++
        "        fn $name() {\n            assert_eq!($value, 1);\n        }\n    };\n}\n";

    const helper = "#[cfg(test)]\nmod tests {\n    macro_rules! check {\n" ++
        "        () => {};\n        ($head:expr $(, $rest:expr)*) => {\n" ++
        "            assert!($head);\n            check!($($rest),*);\n        };\n" ++
        "    }\n}\n";

    try expect_count(table, 1);
    try expect_count(helper, 1);
}

test "a macro within the function line budget is quiet" {
    const gpa = std.testing.allocator;
    const lines = @divFloor(Settings.Thresholds.default.function_lines_max, 2);

    const body = try macro_lines(
        gpa,
        &.{ .line = "    () => {};\n", .opening = "macro_rules! cases {\n" },
        lines,
    );

    defer gpa.free(body);

    const source = try std.mem.concat(gpa, u8, &.{ body, "}\n" });
    defer gpa.free(source);

    try testing.expect_quiet(@This(), .rust, source);
}

test "a macro over the function line budget is reported" {
    const gpa = std.testing.allocator;
    const lines = Settings.Thresholds.default.function_lines_max;

    const body = try macro_lines(
        gpa,
        &.{ .line = "    () => {};\n", .opening = "macro_rules! cases {\n" },
        lines,
    );

    defer gpa.free(body);

    const source = try std.mem.concat(gpa, u8, &.{ body, "}\n" });
    defer gpa.free(source);

    try expect_count(source, 1);
}

test "mutually recursive macros are reported" {
    const source = "macro_rules! ping {\n    () => {\n        pong!()\n    };\n}\n\n" ++
        "macro_rules! pong {\n    () => {\n        ping!()\n    };\n}\n";

    try expect_count(source, 2);
}

test "a macro invoking a namesake through another crate is quiet" {
    const source = "macro_rules! trace {\n    ($op:expr) => {\n" ++
        "        tracing::trace!(op = $op);\n        ::log::trace!(\"{}\", $op);\n    };\n}\n";

    try testing.expect_quiet(@This(), .rust, source);
}

test "a macro invoking itself through its own crate is reported" {
    const rooted = "macro_rules! count {\n    () => {\n        0\n    };\n" ++
        "    ($head:tt) => {\n        1 + $crate::count!()\n    };\n}\n";

    const relative = "macro_rules! count {\n    () => {\n        0\n    };\n" ++
        "    ($head:tt) => {\n        1 + self::count!()\n    };\n}\n";

    try expect_count(rooted, 1);
    try expect_count(relative, 1);
}

test "a macro invoking a leaf macro is quiet" {
    const source = "macro_rules! leaf {\n    () => {\n        1\n    };\n}\n\n" ++
        "macro_rules! trunk {\n    () => {\n        leaf!()\n    };\n}\n";

    try testing.expect_quiet(@This(), .rust, source);
}

test "a procedural macro is reported" {
    const source = "#[proc_macro_derive(Builder)]\npub fn builder(input: TokenStream) -> " ++
        "TokenStream {\n    input\n}\n";

    try expect_count(source, 1);
}

test "strings, comments, and metavariables are ignored while spaced repetition reports" {
    const quiet =
        \\macro_rules! greet { () => { println!("greet!") }; }
        \\macro_rules! apply { ($apply:ident) => { $apply!() }; }
        \\macro_rules! show { () => { println!("use $(x) here") }; }
        \\macro_rules! comment_mention {
        \\    () => {
        \\        // see comment_mention! and $(x) for the shape
        \\        0
        \\    };
        \\}
        \\
    ;

    const spaced_repetition = "macro_rules! spaced { ($ ($x:expr),*) => { 0 }; }\n";
    const spaced_self = "macro_rules! spaced_self { () => { spaced_self !() }; }\n";

    try testing.expect_quiet(@This(), .rust, quiet);
    try expect_count(spaced_repetition, 1);
    try expect_count(spaced_self, 1);
}

test "parenthesized and bracketed macro_rules bodies read every arm" {
    const paren_rep = "macro_rules! paren_form ( () => { 1 }; ($($x:expr),*) => { 0 }; );\n";
    const bracket_rep = "macro_rules! bracket_form [ () => { 1 }; ($($x:expr),*) => { 0 }; ];\n";
    const paren_self = "macro_rules! paren_rec ( () => { 1 }; ($x:expr) => { paren_rec!() }; );\n";
    const paren_quiet = "macro_rules! paren_ok ( () => { 1 }; ($x:expr) => { $x }; );\n";

    try expect_count(paren_rep, 1);
    try expect_count(bracket_rep, 1);
    try expect_count(paren_self, 1);
    try testing.expect_quiet(@This(), .rust, paren_quiet);
}

test "duplicate cfg-gated macro_rules definitions are judged by their own bodies" {
    const direct =
        \\#[cfg(feature = "a")]
        \\macro_rules! pick {
        \\    () => { pick!(1) };
        \\    ($x:expr) => { $x };
        \\}
        \\#[cfg(not(feature = "a"))]
        \\macro_rules! pick {
        \\    () => { 0 };
        \\}
        \\
    ;

    const mutual =
        \\#[cfg(feature = "a")]
        \\macro_rules! pick {
        \\    () => { helper!() };
        \\}
        \\#[cfg(not(feature = "a"))]
        \\macro_rules! pick {
        \\    () => { 0 };
        \\}
        \\macro_rules! helper {
        \\    () => { pick!() };
        \\}
        \\
    ;

    try testing.expect_anchors(@This(), .rust, direct, &.{.{ 2, 1 }});
    try testing.expect_anchors(@This(), .rust, mutual, &.{ .{ 2, 1 }, .{ 9, 1 } });
}
