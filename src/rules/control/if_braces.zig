const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const control = @import("../control.zig");
const languages = @import("../../linter.zig").languages;
const scan = scylla.scan;
const stream = scylla.stream;
const testing = @import("../testing.zig");
const Chains = RecentType(u32, bool);
const Context = @import("../context.zig");
const Language = scylla.Language;
const RecentType = @import("../recent.zig").RecentType;
const Rule = scylla.Rule;
const Sink = scylla.rule.Sink;
const Token = scylla.Token;
const View = scylla.View;

const Nesting = enum {
    closes,
    neither,
    opens,
};

pub const rule: Rule = .{
    .citations = &.{
        .{
            .standard = "TigerStyle",
            .text = "\"Add braces to the `if` statement unless it fits on a single line for " ++
                "consistency and defense in depth against \"goto fail;\" bugs.\"",
        },
    },
    .code = "TS030",
    .default_on = true,
    .description = "A branch that spans more than one line carries braces, so a later statement " ++
        "cannot join the body by accident.",
    .explanation = "",
    .fix_title = "",
    .fixable = .never,
    .group = .stable,
    .name = "if-braces",
    .severity = .warning,
    .summary = "A multi-line `if` needs braces",
    .url = "",
};

const piece_count: u32 = 24;
const round_count: u32 = 300;
const statement_prefix_count_max: u32 = 4;

const statement_prefix_words = [_][]const u8{
    "comptime",
    "defer",
    "errdefer",
    "nosuspend",
    "suspend",
};

pub fn run(context: *const Context, sink: *Sink) void {
    switch (context.front.language) {
        .javascript, .typescript, .zig => {},
        .css, .go, .markup, .odin, .python, .rust => return,
    }

    var chains: Chains = .empty;

    for (context.tokens, 0..) |token, position| {
        const index: u32 = @intCast(position);
        const anchor = anchor_of(context, index) orelse continue;

        assert(anchor >= index);
        assert(token.kind == .keyword);

        const body = body_after(context, capture_end(context, anchor) + 1) orelse continue;

        assert(body > anchor);

        if (opens_a_block(context, token, body)) continue;

        const anchor_line = context.line_of(context.tokens[anchor].offset);
        if (anchor_line == context.line_of(context.tokens[body].offset)) continue;
        if (!chain_opens_a_statement(context, &chains, index)) continue;

        sink.report(token.span(), "the branch body opens on a later line without braces");
    }
}

fn anchor_of(context: *const Context, index: u32) ?u32 {
    assert(index < context.tokens.len);

    const token = context.tokens[index];
    if (token.is_keyword(.branch)) return branch_anchor(context, index);
    if (!token.is_keyword(.branch_else)) return null;
    return index;
}

fn branch_anchor(context: *const Context, index: u32) ?u32 {
    assert(context.tokens[index].is_keyword(.branch));

    const group = control.header_group(context, index) orelse return null;

    assert(group.closed > index);

    return group.closed;
}

fn chain_opens_a_statement(context: *const Context, chains: *Chains, index: u32) bool {
    assert(index < context.tokens.len);

    const opens = link_opens_a_statement(context, chains, index);

    _ = chains.insert(index, opens);

    return opens;
}

fn link_opens_a_statement(context: *const Context, chains: *Chains, index: u32) bool {
    assert(index < context.tokens.len);

    var link = index;

    for (0..index + 1) |_| {
        if (chains.find(link)) |opens| return opens.*;

        if (context.tokens[link].is_keyword(.branch_else)) {
            const branch = branch_of(context, link) orelse
                return opens_a_statement(context, link);

            assert(branch < link);

            link = branch;
        } else {
            assert(context.tokens[link].is_keyword(.branch));

            if (opens_a_statement(context, link)) return true;

            const before = else_before(context, link) orelse return false;

            assert(before < link);

            link = before;
        }
    } else unreachable;
}

fn opens_a_statement(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    switch (context.front.language) {
        .javascript, .typescript => return true,
        else => {},
    }

    if (context.front.language == .zig) {
        if (context.tokens[index].is_keyword(.branch)) {
            if (context.view_at(.branch, context.tokens[index].offset)) |branch| {
                return zig_branch_opens_a_statement(context, branch);
            }
        }
    }

    const start = statement_start(context, index);

    assert(start <= index);

    if (!stream.opens_a_statement(context.tokens, start)) return false;

    const before = stream.significant_previous(context.tokens, start) orelse return true;

    assert(before < start);

    const brace = switch (context.tokens[before].kind) {
        .block_start => before,
        .block_end => context.pairs.partner_of(before) orelse return true,
        else => return true,
    };

    assert(brace <= before);

    if (brace == 0) return true;
    return !context.tokens[brace - 1].is_punctuation(.dot);
}

fn zig_branch_opens_a_statement(context: *const Context, view: View) bool {
    assert(context.front.language == .zig);
    assert(view.span().end() <= context.source.len);

    const walk_max = view.ancestors().remaining;
    var held = view;

    for (0..walk_max) |_| {
        if (held.category() == .branch) held = context.branch_first(held);

        const parent = held.parent() orelse return true;
        const kind = parent.zig.kind();

        assert(parent.index() < held.index());

        switch (kind) {
            .block, .container_decl, .@"defer", .@"errdefer", .root, .test_decl => return true,
            .@"comptime", .@"nosuspend", .@"suspend" => {},
            .@"if", .@"catch", .@"orelse" => {
                if (is_first_child(&.{ .child = held, .parent = parent })) return false;
            },
            .@"for", .@"while" => {
                if (!starts_after_loop_header(context, &.{ .child = held, .loop = parent })) {
                    return false;
                }
            },
            .switch_case => {
                if (!is_last_child(&.{ .child = held, .parent = parent })) return false;
            },
            .@"switch" => {
                if (held.zig.kind() != .switch_case) return false;
            },
            else => return false,
        }

        held = parent;
    }

    return false;
}

fn is_first_child(options: *const struct { child: View, parent: View }) bool {
    assert(options.parent.index() < options.child.index());
    assert(options.parent.span().contains(options.child.span().offset));

    const first = options.parent.child_first() orelse return false;

    return first.index() == options.child.index();
}

fn is_last_child(options: *const struct { child: View, parent: View }) bool {
    assert(options.parent.index() < options.child.index());
    assert(options.parent.span().contains(options.child.span().offset));

    const last = options.parent.children().last() orelse return false;

    return last.index() == options.child.index();
}

fn starts_after_loop_header(
    context: *const Context,
    options: *const struct { child: View, loop: View },
) bool {
    assert(options.loop.index() < options.child.index());
    assert(options.loop.span().contains(options.child.span().offset));

    const keyword = loop_keyword_of(context, options.loop) orelse return false;
    const group = control.header_group(context, keyword) orelse return false;
    const after_capture = capture_end(context, group.closed);
    const body_start = continue_group_end(context, after_capture);

    assert(body_start >= group.closed);

    return options.child.span().offset > context.tokens[body_start].offset;
}

fn loop_keyword_of(context: *const Context, loop: View) ?u32 {
    assert(loop.span().end() <= context.source.len);
    assert(context.tokens.len <= std.math.maxInt(u32));

    var cursor = context.lexer_index_from(loop.span().offset);

    for (0..statement_prefix_count_max) |_| {
        if (cursor >= context.tokens.len) return null;

        const token = context.tokens[cursor];
        if (token.is_keyword(.loop)) return cursor;
        if (token.is_keyword(.loop_unbounded)) return cursor;

        cursor = control.significant_after(context, cursor + 1) orelse return null;
    }

    return null;
}

fn continue_group_end(context: *const Context, after_capture: u32) u32 {
    assert(after_capture < context.tokens.len);

    const colon = control.significant_after(context, after_capture + 1) orelse return after_capture;
    if (!context.tokens[colon].is_punctuation(.colon)) return after_capture;

    const open = control.significant_after(context, colon + 1) orelse return after_capture;
    if (!context.tokens[open].is_punctuation(.paren_open)) return after_capture;

    const close = context.pairs.partner_of(open) orelse return after_capture;

    assert(close > open);

    return close;
}

fn statement_start(context: *const Context, index: u32) u32 {
    assert(index < context.tokens.len);

    var start = index;

    for (0..statement_prefix_count_max) |_| {
        const before = stream.significant_previous(context.tokens, start) orelse break;
        if (!is_statement_prefix(context, before)) break;

        assert(before < start);

        start = before;
    }

    assert(start <= index);

    return start;
}

fn is_statement_prefix(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    const token = context.tokens[index];
    if (!token.is_keyword(.other)) return false;
    return scan.word_in(&statement_prefix_words, context.text(token));
}

fn opens_a_block(context: *const Context, token: Token, body: u32) bool {
    assert(body < context.tokens.len);
    assert(token.kind == .keyword);

    const opened = context.tokens[body];
    if (opened.kind == .block_start) return true;
    if (opens_a_labeled_block(context, body)) return true;
    if (!token.is_keyword(.branch_else)) return false;
    return opened.is_keyword(.branch);
}

fn opens_a_labeled_block(context: *const Context, body: u32) bool {
    assert(body < context.tokens.len);
    assert(context.tokens.len <= std.math.maxInt(u32));

    if (context.front.language != .zig) return false;
    if (context.tokens[body].kind != .identifier) return false;

    const colon = control.significant_after(context, body + 1) orelse return false;
    if (!context.tokens[colon].is_punctuation(.colon)) return false;

    const brace = control.significant_after(context, colon + 1) orelse return false;

    return context.tokens[brace].kind == .block_start;
}

fn else_before(context: *const Context, index: u32) ?u32 {
    assert(index < context.tokens.len);

    const before = stream.significant_previous(context.tokens, index) orelse return null;

    assert(before < index);

    if (!context.tokens[before].is_keyword(.branch_else)) return null;
    return before;
}

fn body_after(context: *const Context, start: u32) ?u32 {
    assert(start <= context.tokens.len);

    var body = control.significant_after(context, start) orelse return null;
    const held = context.tokens[body];
    const synthetic = held.kind == .block_start and held.length == 0;

    if (synthetic) {
        body = control.significant_after(context, body + 1) orelse return null;
    }

    assert(body >= start);
    assert(body < context.tokens.len);

    return body;
}

fn capture_end(context: *const Context, anchor: u32) u32 {
    assert(anchor < context.tokens.len);

    const open = control.significant_after(context, anchor + 1) orelse return anchor;
    if (!control.captures(context, open)) return anchor;

    assert(open > anchor);

    for (context.tokens[open + 1 ..], open + 1..) |token, offset| {
        if (control.captures(context, @intCast(offset))) {
            assert(token.is_punctuation(.other));

            return @intCast(offset);
        }

        switch (token.kind) {
            .block_end, .block_start, .newline => return anchor,
            else => {},
        }
    }

    return anchor;
}

fn branch_of(context: *const Context, index: u32) ?u32 {
    assert(index < context.tokens.len);

    var depth: u32 = 0;

    for (0..index) |step| {
        const offset: u32 = @intCast(index - 1 - step);
        const token = context.tokens[offset];

        switch (nesting_of(token)) {
            .closes => {
                depth += 1;

                continue;
            },
            .opens => {
                if (depth == 0) return null;

                depth -= 1;

                continue;
            },
            .neither => {},
        }

        if (depth > 0) continue;

        assert(offset < index);

        if (token.is_keyword(.branch)) return offset;
        if (stops_the_search(token)) return null;
    }

    return null;
}

fn nesting_of(token: Token) Nesting {
    assert(token.length <= std.math.maxInt(u32) - token.offset);

    const nesting: Nesting = switch (token.kind) {
        .block_end => .closes,
        .block_start => .opens,
        .punctuation => |punctuation| switch (punctuation) {
            .paren_close => .closes,
            .paren_open => .opens,
            else => .neither,
        },
        .comment, .identifier, .keyword, .newline, .number, .string => .neither,
    };

    if (nesting != .neither) assert(token.kind != .keyword);

    return nesting;
}

fn stops_the_search(token: Token) bool {
    assert(token.length <= std.math.maxInt(u32) - token.offset);

    const stops = switch (token.kind) {
        .keyword => |keyword| switch (keyword) {
            .loop, .loop_unbounded => true,
            else => false,
        },
        .punctuation => |punctuation| punctuation == .semicolon,
        .block_end, .block_start, .comment, .identifier, .newline, .number, .string => false,
    };

    if (stops) assert(token.kind != .identifier);

    return stops;
}

fn expect_count(language: Language, source: []const u8, expected: u32) !void {
    assert(languages.linted_set.contains(language));
    assert(source.len > 0);
    assert(expected <= testing.limits.diagnostic_count_max);

    var findings = try testing.analyze(@This(), language, source);
    defer findings.deinit();

    if (findings.count() != expected) findings.print();

    try std.testing.expectEqual(expected, findings.count());
}

fn source_drawn(gpa: std.mem.Allocator, random: std.Random) ![]u8 {
    const pieces = [_][]const u8{
        "if (a) ", "if (a)\n",   "if (a) |b| ", "else ", "else\n",     "else |b| ",
        "1 ",      "{ ",         "} ",          ";\n",   "(",          ") ",
        "return ", "const c = ", "a orelse ",   "x ",    "while (a) ", ", ",
    };

    var source: std.ArrayList(u8) = .empty;
    errdefer source.deinit(gpa);

    try source.appendSlice(gpa, "fn run() void {\n    ");

    for (0..piece_count) |_| {
        try source.appendSlice(gpa, pieces[random.uintLessThan(u32, pieces.len)]);
    }

    return source.toOwnedSlice(gpa);
}

test "TIGER-1896 a remembered chain gives a branch the answer of a new walk" {
    const gpa = std.testing.allocator;
    var random_source: std.Random.DefaultPrng = .init(1896);
    const random = random_source.random();
    var opens_count: u32 = 0;

    for (0..round_count) |_| {
        const source = try source_drawn(gpa, random);
        defer gpa.free(source);

        errdefer std.debug.print("{s}\n", .{source});

        var fixture: testing.Fixture = undefined;
        try fixture.init(.zig, source);
        defer fixture.deinit();

        const context = &fixture.context;
        var chains: Chains = .empty;

        for (context.tokens, 0..) |token, position| {
            const index: u32 = @intCast(position);
            const is_a_link = token.is_keyword(.branch) or token.is_keyword(.branch_else);
            if (!is_a_link) continue;

            var alone: Chains = .empty;
            const opens = chain_opens_a_statement(context, &chains, index);

            try std.testing.expectEqual(chain_opens_a_statement(context, &alone, index), opens);

            opens_count += @intFromBool(opens);
        }
    }

    try std.testing.expect(opens_count > round_count);
}

test "a braceless branch that throws is reported" {
    const source = "function run(a, b) {\n    if (a === b)\n        throw a;\n    return " ++
        "b;\n}\n";

    const braced = "function run(a, b) {\n    if (a === b) {\n        throw a;\n    }\n" ++
        "\n    return b;\n}\n";

    try expect_count(.javascript, source, 1);
    try testing.expect_quiet(@This(), .javascript, braced);
}

test "a payload capture does not hide an unbraced body" {
    try expect_count(.zig, "fn f() void {\n    if (maybe) |value|\n        use(value);\n}\n", 1);
}

test "a payload capture with a same line body is quiet" {
    const source = "fn f() void {\n    if (maybe) |value| use(value);\n}\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "an else after an unterminated body is reported" {
    const source = "fn f() u64 {\n    if (ready)\n        return one()\n    else\n" ++
        "return two();\n}\n";

    try expect_count(.zig, source, 2);
}

test "an else inside a value expression stays out of a statement" {
    const source = "fn f() u64 {\n    const value = if (ready)\n        one\n" ++
        "else\n        two;\n    return value;\n}\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "an else if inside a value expression stays out of a statement" {
    const source = "fn f() u64 {\n    const value = if (first)\n        one\n" ++
        "    else if (second)\n        two\n    else\n        three;\n    return value;\n}\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "a value chain after a typed literal stays out of a statement" {
    const source = "fn f() T {\n    return if (first)\n        T{}\n    else if (second)\n" ++
        "        one\n    else\n        two;\n}\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "a value chain after a labeled block stays out of a statement" {
    const source = "fn f() u8 {\n    const value = if (first) block: {\n" ++
        "        break :block 1;\n    } else\n        2;\n    return value;\n}\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "a value chain after a switch arm stays out of a statement" {
    const source = "fn f() u8 {\n    const value = if (first) switch (kind) {\n" ++
        "        .a => 1,\n        else => 2,\n    } else if (second)\n        3\n" ++
        "    else\n        4;\n    return value;\n}\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "a statement chain after a switch arm is reported" {
    const source = "fn f() void {\n    if (first) switch (kind) {\n        .a => one(),\n" ++
        "        else => two(),\n    } else if (second)\n        three()\n    else\n" ++
        "        four();\n}\n";

    try expect_count(.zig, source, 2);
}

test "an else after an anonymous literal arm stays out of a statement" {
    const value = "fn f(ready: bool) Action {\n    return if (ready)\n" ++
        "        .{ .submitted = {} }\n    else\n        .{ .failed = {} };\n}\n";

    const statement = "fn f(ready: bool) void {\n    if (ready) {\n        submit();\n" ++
        "    } else\n        fail();\n}\n";

    try testing.expect_quiet(@This(), .zig, value);
    try expect_count(.zig, statement, 1);
}

test "a value if inside an anonymous literal stays out of a statement" {
    const source = "fn f(first: bool) Range {\n    return .{\n        if (first)\n" ++
        "            one\n        else\n            0,\n        two,\n    };\n}\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "a braceless multiline branch is reported" {
    try expect_count(.zig, "fn f() void {\n    if (ready)\n        work();\n}\n", 1);
}

test "a single line branch is quiet" {
    try testing.expect_quiet(@This(), .zig, "fn f() void {\n    if (ready) work();\n}\n");
}

test "an else if without braces is reported" {
    const source = "function f(a, b) {\n    if (a) {\n        one();\n    } else if (b)\n" ++
        "two();\n}\n";

    try expect_count(.javascript, source, 1);
}

test "each arm of a braceless else if statement is reported" {
    const source = "fn f() void {\n    if (first)\n        one()\n    else if (second)\n" ++
        "        two()\n    else\n        three();\n}\n";

    try expect_count(.zig, source, 3);
}

test "each arm of a braceless else if statement that tries is reported" {
    const source = "fn f() !void {\n    if (first)\n        try one()\n    else if (second)\n" ++
        "        try two()\n    else\n        try three();\n}\n";

    try expect_count(.zig, source, 3);
}

test "odin is inapplicable because a multiline do body does not parse" {
    const multiline = "package main\n\nf :: proc(a: bool) {\n    if a do\n        work()\n}\n";

    const same_line = "package main\n\nf :: proc(a: bool) {\n    if a do work()\n    if a {\n" ++
        "work()\n    }\n}\n";

    try testing.expect_quiet(@This(), .odin, multiline);
    try testing.expect_quiet(@This(), .odin, same_line);
}

test "a braceless branch behind defer, errdefer, or comptime is reported" {
    const deferred = "fn deferred(a: bool) void {\n    defer if (a)\n        work();\n}\n";

    const error_deferred = "fn error_deferred(a: bool) !void {\n    errdefer if (a)\n" ++
        "        work();\n    try fail(a);\n}\n";

    const compile_time = "fn compile_time() void {\n    comptime if (true)\n        work();\n}\n";

    const chained = "fn chained(a: bool) void {\n    defer if (a)\n        one()\n    else\n" ++
        "        two();\n}\n";

    try expect_count(.zig, deferred, 1);
    try expect_count(.zig, error_deferred, 1);
    try expect_count(.zig, compile_time, 1);
    try expect_count(.zig, chained, 2);
}

test "a prefixed branch on one line or in a value stays quiet" {
    const same_line = "fn same_line(a: bool) void {\n    defer if (a) work();\n}\n";

    const value = "fn value() u8 {\n    const v = comptime if (true)\n        1\n    else\n" ++
        "        2;\n    return v;\n}\n";

    try testing.expect_quiet(@This(), .zig, same_line);
    try testing.expect_quiet(@This(), .zig, value);
}

test "a zig braceless branch inside a statement switch, loop, or catch is reported" {
    const switch_statement = "fn f(state: State, ready: bool) void {\n    switch (state) {\n" ++
        "        .open => if (ready)\n            use(1),\n        else => {},\n    }\n}\n";

    const switch_else = "fn f(state: State, ready: bool) void {\n    switch (state) {\n" ++
        "        .open => if (ready)\n            use(1)\n        else\n" ++
        "            use(2),\n        else => {},\n    }\n}\n";

    const switch_value = "fn f(state: State, ready: bool) u32 {\n" ++
        "    return switch (state) {\n        .open => if (ready)\n            1\n" ++
        "        else\n            2,\n        else => 0,\n    };\n}\n";

    const loop_body = "fn f(items: []const u32) void {\n    for (items) |item| if (item > 0)\n" ++
        "        use(item);\n}\n";

    const caught = "fn f() void {\n    read() catch |err| if (@intFromError(err) != 0)\n" ++
        "        retry();\n}\n";

    const caught_value = "fn f() u32 {\n" ++
        "    return read() catch |err| if (@intFromError(err) != 0)\n" ++
        "        1\n    else\n        2;\n}\n";

    try expect_count(.zig, switch_statement, 1);
    try expect_count(.zig, switch_else, 2);
    try testing.expect_quiet(@This(), .zig, switch_value);
    try expect_count(.zig, loop_body, 1);
    try expect_count(.zig, caught, 1);
    try testing.expect_quiet(@This(), .zig, caught_value);
}

test "a zig labeled block on its own line carries braces" {
    const wrapped = "fn f(first: bool, second: bool) void {\n    if (first and\n" ++
        "        second)\n    blk: {\n        work();\n        break :blk;\n    } else\n" ++
        "    alt: {\n        other();\n        break :alt;\n    }\n}\n";

    try testing.expect_quiet(@This(), .zig, wrapped);
}

test "a javascript if after a case, label, loop header, do, or asi line is measured" {
    const cases = "function f(x, a) {\n    switch (x) {\n        case 1:\n            if (a)\n" ++
        "                b();\n        default:\n            if (a)\n                b();\n" ++
        "    }\n}\n";

    const loops = "function f(a) {\n    outer:\n    if (a)\n        b();\n    for (;;)\n" ++
        "        if (a)\n            b();\n    do\n        if (a)\n            b();\n" ++
        "    while (false);\n}\n";

    const asi = "function f(a) {\n    let y = 1\n    if (a)\n        b()\n    else\n" ++
        "        c()\n}\n";

    const comment_header = "function f(a) {\n    if /* c */ (a)\n        b();\n}\n";

    try testing.expect_anchors(@This(), .javascript, cases, &.{ .{ 4, 13 }, .{ 7, 13 } });
    try testing.expect_anchors(@This(), .typescript, cases, &.{ .{ 4, 13 }, .{ 7, 13 } });
    try testing.expect_anchors(@This(), .javascript, loops, &.{
        .{ 3, 5 },
        .{ 6, 9 },
        .{ 9, 9 },
    });
    try testing.expect_anchors(@This(), .javascript, asi, &.{ .{ 3, 5 }, .{ 5, 5 } });
    try testing.expect_anchors(@This(), .javascript, comment_header, &.{.{ 2, 5 }});
}
