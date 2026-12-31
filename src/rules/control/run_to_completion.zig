const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const naming = @import("../naming.zig");
const scan = scylla.scan;
const stream = scylla.stream;
const support = @import("../support.zig");
const testing = @import("../testing.zig");
const Category = scylla.View.Category;
const assert_side_effects = @import("../assertion.zig").assert_side_effects;
const Context = @import("../context.zig");
const Conventions = @import("../../linter.zig").Conventions;
const Domains = @import("../assertion.zig").Domains;
const Rule = scylla.Rule;
const Sink = scylla.rule.Sink;
const Span = scylla.Span;
const StandingChecks = @import("standing_checks.zig");
const TestScope = @import("../test_scope.zig");
const Token = scylla.Token;
const View = scylla.View;

const Placement = struct {
    check: u32,
    suspension: u32,
};

const Seen = struct {
    branches: u32,
    tokens: u32,
};

pub const rule: Rule = .{
    .citations = &.{
        .{
            .standard = "TigerStyle",
            .text = "\"Ensure that functions run to completion without suspending, so that " ++
                "precondition assertions are true throughout the lifetime of the function. " ++
                "These assertions are useful documentation without a suspend, but may be " ++
                "misleading otherwise.\"",
        },
    },
    .code = "TS054",
    .default_on = false,
    .description = "A function that has asserted does not suspend, so what it asserted still " ++
        "holds when the next line runs.",
    .explanation = "",
    .fix_title = "",
    .fixable = .never,
    .group = .stable,
    .name = "run-to-completion",
    .severity = .information,
    .summary = "A function must not suspend after asserting; run to completion",
    .url = "",
};

const arm_exit_words = [_][]const u8{ "break", "continue", "throw" };
const block_depth_max: u32 = 64;
const comptime_word = "comptime";
const const_word = "const";
const exit_words = [_][]const u8{ "raise", "throw" };

const io_receiver_methods = [_][]const u8{
    "futexWait",
    "futexWaitTimeout",
    "futexWaitUncancelable",
    "lockStderr",
    "sleep",
};

const io_word = "io";
const type_arguments_scan_max: u32 = 128;
const type_checking_names = [_][]const u8{"TYPE_CHECKING"};

pub fn run(context: *const Context, sink: *Sink) void {
    if (!suspends_anywhere(context.conventions)) return;

    const standing = context.standing_checks();
    var seen: Seen = .{ .branches = 0, .tokens = 0 };

    for (context.tokens, 0..) |token, position| {
        const index: u32 = @intCast(position);
        if (!suspends(context, index)) continue;

        const function = context.function_at(token.offset) orelse continue;

        checks_collect(context, standing, &seen, index);

        if (!checked_before(context, standing, function, token.offset)) continue;
        if (TestScope.holds(context, token.offset)) continue;

        assert(token.length > 0);
        assert(Token.is_significant(token.kind));

        sink.report(
            token.span(),
            "the function suspends after asserting; what it asserted may not hold when it resumes",
        );
    }
}

fn suspends_anywhere(conventions: *const Conventions) bool {
    assert(conventions.suspension_words_postfix.len <= conventions.suspension_words.len);

    if (conventions.suspension_words.len > 0) return true;
    if (conventions.suspension_methods.len > 0) return true;
    if (conventions.suspension_methods_io.len > 0) return true;
    return conventions.suspension_phrases.len > 0;
}

fn suspends(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    if (support.suspends_at(context, index)) return true;
    if (opens_a_suspending_phrase(context, index)) return true;
    return waits_on_the_io(context, index);
}

fn opens_a_suspending_phrase(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    const token = context.tokens[index];
    if (token.kind != .keyword) return false;
    if (context.conventions.suspension_phrases.len == 0) return false;

    const next = context.significant_after(index) orelse return false;
    const opener = context.text(token);
    const follower = context.text(context.tokens[next]);
    if (follower.len == 0) return false;

    assert(next > index);

    for (context.conventions.suspension_phrases) |phrase| {
        if (spells_the_phrase(phrase, &.{ .first = opener, .second = follower })) return true;
    }

    return false;
}

fn spells_the_phrase(
    phrase: []const u8,
    words: *const struct { first: []const u8, second: []const u8 },
) bool {
    assert(phrase.len > 0);
    assert(words.first.len > 0);
    assert(words.second.len > 0);

    if (phrase.len != words.first.len + 1 + words.second.len) return false;
    if (!std.mem.startsWith(u8, phrase, words.first)) return false;
    if (phrase[words.first.len] != ' ') return false;
    return std.mem.endsWith(u8, phrase, words.second);
}

fn waits_on_the_io(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    const token = context.tokens[index];
    const methods = context.conventions.suspension_methods_io;
    if (token.kind != .identifier) return false;

    const name = context.text(token);
    if (!scan.word_listed(methods, name)) return false;
    if (index == 0) return false;
    if (!context.tokens[index - 1].is_punctuation(.dot)) return false;

    const open = index + 1;
    if (open >= context.tokens.len) return false;
    if (!context.tokens[open].is_punctuation(.paren_open)) return false;

    const close = context.pairs.partner_of(open) orelse return false;

    assert(close > open);

    if (scan.word_in(&io_receiver_methods, name)) {
        if (receiver_names_the_io(context, index - 1)) return true;
    }

    const argument_end = context.pairs.argument_end(open + 1, .{ .first = open, .last = close });
    if (names_the_io(context, .{ .end = argument_end, .start = open + 1 })) return true;
    if (argument_end >= close) return false;
    if (!receiver_is_a_type(context, index - 1)) return false;

    const second_start = argument_end + 1;
    const second_end = context.pairs.argument_end(second_start, .{ .first = open, .last = close });

    return names_the_io(context, .{ .end = second_end, .start = second_start });
}

fn receiver_is_a_type(context: *const Context, dot: u32) bool {
    assert(dot < context.tokens.len);
    assert(context.tokens[dot].is_punctuation(.dot));

    const previous = stream.significant_previous(context.tokens, dot) orelse return false;
    const token = context.tokens[previous];

    const named = if (token.is_punctuation(.paren_close)) blk: {
        const open = context.pairs.partner_of(previous) orelse return false;

        break :blk stream.significant_previous(context.tokens, open) orelse return false;
    } else previous;

    const head = context.tokens[named];
    if (head.kind != .identifier) return false;

    const text = context.text(head);
    if (text.len == 0) return false;
    return std.ascii.isUpper(text[0]);
}

fn receiver_names_the_io(context: *const Context, dot: u32) bool {
    assert(dot < context.tokens.len);
    assert(context.tokens[dot].is_punctuation(.dot));

    const previous = stream.significant_previous(context.tokens, dot) orelse return false;
    const receiver = context.tokens[previous];
    if (receiver.kind != .identifier) return false;
    return std.mem.eql(u8, context.text(receiver), io_word);
}

fn names_the_io(context: *const Context, arguments: Context.TokenRange) bool {
    assert(arguments.start <= arguments.end);
    assert(arguments.end <= context.tokens.len);

    const start = stream.significant_next(
        context.tokens,
        .{ .from = arguments.start, .until = arguments.end },
    ) orelse return false;

    const end = significant_end(context.tokens, .{ .end = arguments.end, .start = start });
    if (start >= end) return false;

    const last = context.tokens[end - 1];
    if (last.kind != .identifier) return false;
    if (!std.mem.eql(u8, context.text(last), io_word)) return false;

    for (context.tokens[start..end], 0..) |token, position| {
        if (!fits_a_field_path(token, @intCast(position))) return false;
    }

    return true;
}

fn significant_end(tokens: []const Token, range: Context.TokenRange) u32 {
    assert(range.start <= range.end);
    assert(range.end <= tokens.len);

    var end = range.end;

    for (0..range.end - range.start) |_| {
        if (Token.is_significant(tokens[end - 1].kind)) break;

        end -= 1;
    }

    assert(end >= range.start);
    assert(end <= range.end);

    return end;
}

fn fits_a_field_path(token: Token, position: u32) bool {
    assert(token.length > 0);

    if (position % 2 == 1) return token.is_punctuation(.dot);
    return token.kind == .identifier;
}

fn checks_collect(
    context: *const Context,
    standing: *StandingChecks,
    seen: *Seen,
    suspension: u32,
) void {
    assert(seen.tokens <= suspension);
    assert(suspension < context.tokens.len);

    const until = context.tokens[suspension].offset;

    for (context.tokens[seen.tokens..suspension], seen.tokens..) |token, position| {
        const index: u32 = @intCast(position);
        if (!asserts_at(context, index)) continue;

        guards_collect(context, standing, seen, .{ .before = token.offset, .until = until });
        assertion_collect(context, standing, .{ .index = index, .until = until });
    }

    seen.tokens = suspension;
    guards_collect(context, standing, seen, .{ .before = until, .until = until });
}

fn assertion_collect(
    context: *const Context,
    standing: *StandingChecks,
    options: struct { index: u32, until: u32 },
) void {
    assert(options.index < context.tokens.len);

    const token = context.tokens[options.index];

    assert(token.offset < options.until);

    const function = context.function_at(token.offset) orelse return;
    if (function.span().end() <= options.until) return;
    if (checked_at_compile_time(context, function, options.index)) return;

    const held = held_by(context, options.index);
    const held_end = if (held) |range| context.tokens[range.end - 1].end() else token.end();

    standing.push(&.{
        .asleep_until = held_end,
        .assertion = options.index,
        .function = function.index(),
        .offset = token.offset,
        .stands_until = path_end_of(context, function, token.offset),
    });
}

fn guards_collect(
    context: *const Context,
    standing: *StandingChecks,
    seen: *Seen,
    options: struct { before: u32, until: u32 },
) void {
    assert(options.before <= options.until);
    assert(options.until <= context.source.len);

    if (context.front.language != .python) return;

    for (context.front.nodes_of(.branch)[seen.branches..]) |position| {
        const branch = context.view(position);
        if (branch.span().offset >= options.before) return;

        seen.branches += 1;

        guard_collect(context, standing, branch, options.until);
    }
}

fn guard_collect(
    context: *const Context,
    standing: *StandingChecks,
    branch: View,
    until: u32,
) void {
    assert(branch.category() == .branch);

    const span = branch.span();

    assert(span.offset < until);

    const function = context.function_at(span.offset) orelse return;
    if (function.span().end() <= until) return;
    if (branch.index() <= function.index()) return;
    if (checks_type_checking(context, branch)) return;
    if (!Domains.is_guard(context, branch)) return;
    if (inside_type_checking(context, function, span.offset)) return;

    standing.push(&.{
        .asleep_until = span.end(),
        .assertion = null,
        .function = function.index(),
        .offset = span.offset,
        .stands_until = path_end_of(context, function, span.offset),
    });
}

fn checked_before(
    context: *const Context,
    standing: *StandingChecks,
    function: View,
    offset: u32,
) bool {
    assert(function.span().contains(offset));

    standing.drop_ended(offset);

    const checks = standing.held();

    for (0..checks.len) |behind| {
        const check = &checks[checks.len - 1 - behind];
        if (check.stands_until <= offset) continue;
        if (check.function != function.index()) return false;
        if (offset < check.asleep_until) continue;

        if (check.assertion) |index| {
            if (matcher_holds(context, .{ .index = index, .offset = offset })) continue;
        }

        check.asleep_until = exclusive_until(context, function, .{
            .check = check.offset,
            .suspension = offset,
        }) orelse return true;
    }

    return false;
}

fn asserts_at(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    if (!context.tokens[index].is_keyword(.assert)) {
        if (!context.calls_an_expectation_alias(index)) return false;
    }

    return !defines_a_function(context, index);
}

fn defines_a_function(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);
    assert(context.tokens[index].end() <= context.source.len);

    var before = context.significant_before(index) orelse return false;

    if (context.tokens[before].is_punctuation(.star)) {
        before = context.significant_before(before) orelse return false;
    }

    assert(before < index);

    return context.tokens[before].is_keyword(.function);
}

fn checked_at_compile_time(context: *const Context, function: View, index: u32) bool {
    assert(function.span().end() <= context.source.len);
    assert(index < context.tokens.len);

    return switch (context.front.language) {
        .python => inside_type_checking(context, function, context.tokens[index].offset),
        .rust => inside_rust_const(context, function, context.tokens[index].offset),
        .zig => checked_at_zig_comptime(context, function, index),
        .css, .go, .javascript, .markup, .odin, .typescript => false,
    };
}

fn checked_at_zig_comptime(context: *const Context, function: View, index: u32) bool {
    assert(function.span().end() <= context.source.len);
    assert(index < context.tokens.len);
    assert(context.front.language == .zig);

    const start = context.pairs.receiver_start(index);

    if (context.significant_before(start)) |before| {
        assert(before < start);

        if (std.mem.eql(u8, context.text(context.tokens[before]), comptime_word)) return true;
    }

    return inside_comptime_block(context, function, context.tokens[index].offset);
}

fn inside_rust_const(context: *const Context, function: View, offset: u32) bool {
    assert(function.span().contains(offset));
    assert(context.front.language == .rust);

    if (inside_rust_const_block(context, function, offset)) return true;

    var current = context.front.enclosing(.declaration, offset);

    for (0..context.front.node_count()) |_| {
        const declaration = current orelse return false;
        if (declaration.index() <= function.index()) return false;

        switch (declaration.rust.kind()) {
            .impl_item_const, .item_const, .item_static, .trait_item_const => return true,
            else => {},
        }

        current = declaration.ancestor_of(.declaration);
    }

    return false;
}

fn inside_rust_const_block(context: *const Context, function: View, offset: u32) bool {
    assert(function.span().contains(offset));
    assert(context.front.language == .rust);

    var block = innermost_block(context, function, offset) orelse return false;

    for (0..block_depth_max) |_| {
        if (block.index() <= function.index()) return false;
        if (block.rust.kind() == .expr_const) return true;

        const open = context.lexer_index_from(block.span().offset);

        if (context.significant_before(open)) |before| {
            if (std.mem.eql(u8, context.text(context.tokens[before]), const_word)) return true;
        }

        block = block.ancestor_of(.block) orelse return false;
    }

    return false;
}

fn inside_comptime_block(context: *const Context, function: View, offset: u32) bool {
    assert(function.span().contains(offset));
    assert(context.front.language == .zig);

    var block = innermost_block(context, function, offset) orelse return false;

    for (0..block_depth_max) |_| {
        if (block.index() <= function.index()) return false;
        if (block.zig.kind() == .@"comptime") return true;

        const open = context.lexer_index_from(block.span().offset);

        if (context.significant_before(open)) |before| {
            if (std.mem.eql(u8, context.text(context.tokens[before]), comptime_word)) return true;
        }

        block = block.ancestor_of(.block) orelse return false;
    }

    return false;
}

fn inside_type_checking(context: *const Context, function: View, offset: u32) bool {
    assert(function.span().contains(offset));

    var current = context.front.enclosing(.branch, offset);

    for (0..context.front.node_count()) |_| {
        const branch = current orelse return false;
        if (branch.index() <= function.index()) return false;

        if (checks_type_checking(context, branch)) {
            if (branch.child_first_of(.block)) |body| {
                if (body.span().contains(offset)) return true;
            }
        }

        current = branch.ancestor_of(.branch);
    }

    return false;
}

fn checks_type_checking(context: *const Context, branch: View) bool {
    assert(branch.span().end() <= context.source.len);
    assert(context.front.language == .python);

    const tokens = context.tokens_in(branch.span());
    if (tokens.len < 3) return false;
    if (tokens[0].kind != .keyword) return false;
    if (!std.mem.eql(u8, context.text(tokens[0]), "if")) return false;

    var count: u32 = 0;
    var first: ?Token = null;
    var last: ?Token = null;

    for (tokens[1..]) |token| {
        if (!Token.is_significant(token.kind)) continue;
        if (token.is_punctuation(.colon)) break;

        if (count % 2 == 0) {
            if (token.kind != .identifier) return false;
        } else {
            if (!token.is_punctuation(.dot)) return false;
            if (!std.mem.eql(u8, context.text(token), ".")) return false;
        }

        if (first == null) first = token;

        last = token;
        count += 1;
    }

    if (count % 2 == 0) return false;

    const head = first orelse return false;
    const tail = last orelse return false;

    assert(head.offset <= tail.offset);

    const condition: Span = .{ .length = tail.end() - head.offset, .offset = head.offset };

    return naming.python_resolve_symbol(context, condition, &.{
        .modules = &naming.python_typing_modules,
        .targets = &type_checking_names,
    }) != null;
}

fn matcher_holds(context: *const Context, bounds: struct { index: u32, offset: u32 }) bool {
    assert(bounds.index < context.tokens.len);
    assert(bounds.offset <= context.source.len);

    switch (context.front.language) {
        .javascript, .typescript => {},
        else => return false,
    }

    var ranges: [assert_side_effects.matcher_range_count_max]Context.TokenRange = undefined;
    const count = assert_side_effects.js_assertion_ranges(context, bounds.index, &ranges);

    for (ranges[0..count]) |range| {
        if (bounds.offset < context.tokens[range.start].offset) continue;
        if (bounds.offset < context.tokens[range.end - 1].end()) return true;
    }

    return false;
}

fn held_by(context: *const Context, index: u32) ?Context.TokenRange {
    assert(index < context.tokens.len);

    if (!spans_its_statement(context, index)) {
        return support.assert_arguments(context, index) orelse
            script_assert_arguments(context, index);
    }

    const end = stream.statement_end(context.tokens, index + 1);
    if (end <= index + 1) return null;

    return .{ .end = end, .start = index + 1 };
}

fn script_assert_arguments(context: *const Context, index: u32) ?Context.TokenRange {
    assert(index < context.tokens.len);
    assert(context.tokens[index].end() <= context.source.len);

    if (context.front.language != .javascript) {
        if (context.front.language != .typescript) return null;
    }

    var open = context.significant_after(index) orelse return null;

    for (0..2) |_| {
        if (!context.tokens[open].is_punctuation(.dot)) break;

        const member = context.significant_after(open) orelse return null;
        if (context.tokens[member].kind != .identifier) return null;

        open = context.significant_after(member) orelse return null;
    }

    if (context.tokens[open].is_punctuation(.less)) {
        open = after_type_arguments(context, open) orelse return null;
    }

    if (!context.tokens[open].is_punctuation(.paren_open)) return null;

    const group = context.pairs.arguments_of(open) orelse return null;

    assert(group.first == open);

    return .{ .end = group.last + 1, .start = open };
}

fn after_type_arguments(context: *const Context, opener: u32) ?u32 {
    assert(opener < context.tokens.len);
    assert(context.tokens[opener].is_punctuation(.less));

    var cursor = opener;
    var depth: u32 = 0;

    for (0..type_arguments_scan_max) |_| {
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

fn spans_its_statement(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    if (!context.conventions.assertions_omit_parentheses) return false;
    return context.tokens[index].is_keyword(.assert);
}

fn path_end_of(context: *const Context, function: View, offset: u32) u32 {
    assert(function.span().contains(offset));

    var end = function.span().end();

    if (exiting_case_of(context, function, offset)) |clause| end = @min(end, clause.span().end());

    var block = innermost_block(context, function, offset) orelse return end;

    for (0..block_depth_max) |_| {
        if (block.index() <= function.index()) break;
        if (ends_in_an_exit(context, block)) return @min(end, block.span().end());

        block = block.ancestor_of(.block) orelse break;
    }

    return end;
}

fn exiting_case_of(context: *const Context, function: View, offset: u32) ?View {
    assert(function.span().contains(offset));

    if (context.front.language != .javascript) {
        if (context.front.language != .typescript) return null;
    }

    var current = context.front.enclosing(.branch, offset);

    for (0..context.front.node_count()) |_| {
        const branch = current orelse return null;
        if (branch.index() <= function.index()) return null;
        if (case_ends_in_an_exit(context, branch, offset)) return branch;

        current = branch.ancestor_of(.branch);
    }

    return null;
}

fn case_ends_in_an_exit(context: *const Context, clause: View, assertion: u32) bool {
    assert(clause == .javascript);
    assert(clause.span().contains(assertion));

    const kind = clause.javascript.kind();

    if (kind != .switch_case) {
        if (kind != .switch_default) return false;
    }

    var children = clause.children();

    if (kind == .switch_case) {
        const label = children.next() orelse return false;
        if (assertion < label.span().end()) return false;
    }

    const statement = children.last() orelse return false;
    return statement_exits_function(context, statement);
}

fn statement_exits_function(context: *const Context, statement: View) bool {
    assert(statement.span().end() <= context.source.len);
    assert(statement.index() < context.front.node_count());

    var current = statement;

    for (0..block_depth_max) |_| {
        if (current.category() == .@"return") return true;

        if (current.category() == .block) {
            current = current.children().last() orelse return false;

            continue;
        }

        const first = context.lexer_index_from(current.span().offset);
        if (first >= context.tokens.len) return false;
        return scan.word_listed(&exit_words, context.text(context.tokens[first]));
    }

    return false;
}

fn innermost_block(context: *const Context, function: View, offset: u32) ?View {
    assert(function.span().contains(offset));

    const block = context.front.enclosing(.block, offset) orelse return null;
    if (block.index() <= function.index()) return null;
    return block;
}

fn ends_in_an_exit(context: *const Context, block: View) bool {
    assert(block.category() == .block);

    const children = block.children();
    const statement = children.last() orelse return false;
    if (statement.category() == .@"return") return true;

    const first = context.lexer_index_from(statement.span().offset);
    if (first >= context.tokens.len) return false;
    return scan.word_listed(&exit_words, context.text(context.tokens[first]));
}

fn exclusive_until(context: *const Context, function: View, placement: Placement) ?u32 {
    assert(placement.check < placement.suspension);
    assert(function.span().contains(placement.suspension));

    const split = split_of(context, function, placement) orelse return null;

    assert(split.index() > function.index());

    if (!alternates(split)) return null;
    if (repeats_inside(&.{ .function = function, .split = split })) return null;

    const holder = arms_holder_of(split, placement.suspension);
    const first = arm_holding(holder, placement.check) orelse return null;
    const last = arm_holding(holder, placement.suspension) orelse return null;
    if (first.index() == last.index()) return null;

    const is_exclusive = if (holder.index() == split.index())
        first.index() != holder.child_first().?.index()
    else
        exits_between(context, holder, .{ .first = first, .last = last });

    return if (is_exclusive) split.span().end() else null;
}

fn split_of(context: *const Context, function: View, placement: Placement) ?View {
    assert(placement.check < placement.suspension);
    assert(function.span().contains(placement.suspension));

    const branch = holding_both(context, function, .branch, placement);
    const match = holding_both(context, function, .match, placement);
    const held = branch orelse return match;
    const other = match orelse return branch;
    if (held.index() > other.index()) return held;
    return other;
}

fn holding_both(
    context: *const Context,
    function: View,
    category: Category,
    placement: Placement,
) ?View {
    assert(function.span().contains(placement.check));
    assert(placement.check < placement.suspension);

    var current = context.front.enclosing(category, placement.check);

    for (0..context.front.node_count()) |_| {
        const held = current orelse return null;
        if (held.index() <= function.index()) return null;
        if (held.span().contains(placement.suspension)) return held;

        current = held.ancestor_of(category);
    }

    return null;
}

fn alternates(split: View) bool {
    assert(split.index() < split.node_count());

    if (split.category() == .match) return true;

    assert(split.category() == .branch);

    return !split.is_an_arm();
}

fn repeats_inside(options: *const struct { function: View, split: View }) bool {
    assert(options.split.index() > options.function.index());

    const loop = options.split.ancestor_of(.loop) orelse return false;

    return loop.index() > options.function.index();
}

fn arms_holder_of(split: View, offset: u32) View {
    assert(split.span().contains(offset));

    if (split.category() != .match) return split;

    const child = arm_holding(split, offset) orelse return split;

    return if (child.category() == .block) child else split;
}

fn arm_holding(holder: View, offset: u32) ?View {
    assert(holder.span().contains(offset));

    const arm = holder.child_covering(.{ .length = 1, .offset = offset }) orelse return null;

    assert(arm.span().contains(offset));

    return arm;
}

fn exits_between(
    context: *const Context,
    holder: View,
    arms: struct { first: View, last: View },
) bool {
    assert(holder.category() == .block);
    assert(arms.first.index() < arms.last.index());

    if (arm_exits(context, arms.first)) return true;

    var children = holder.children();

    for (0..children.remaining) |_| {
        const arm = children.next() orelse return false;
        if (arm.index() <= arms.first.index()) continue;
        if (arm.index() >= arms.last.index()) return false;
        if (arm_exits(context, arm)) return true;
    }

    return false;
}

fn arm_exits(context: *const Context, arm: View) bool {
    assert(arm.span().end() <= context.source.len);

    var current = arm;

    for (0..block_depth_max) |_| {
        const children = current.children();
        const last = children.last() orelse return false;

        if (last.category() == .@"return") return true;
        if (last.category() != .block) return opens_with_an_arm_exit(context, last);

        current = last;
    }

    return false;
}

fn opens_with_an_arm_exit(context: *const Context, statement: View) bool {
    assert(statement.span().end() <= context.source.len);

    const first = context.lexer_index_from(statement.span().offset);
    if (first >= context.tokens.len) return false;
    return scan.word_listed(&arm_exit_words, context.text(context.tokens[first]));
}

test "an assertion on a path that returns before the suspension is quiet" {
    const returns = "async def handle(self, scope, context):\n    if context is not None:\n" ++
        "        assert context.app is not None\n        await context.app(scope)\n" ++
        "        return\n    await super().handle(scope)\n";

    const continues = "async def handle(self, scope, context):\n    if context is not None:\n" ++
        "        assert context.app is not None\n        log(scope)\n" ++
        "    await super().handle(scope)\n";

    var findings = try testing.analyze(@This(), .python, returns);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), findings.count());

    try testing.expect_findings(@This(), .python, continues, &.{
        "the function suspends after asserting; what it asserted may not hold when it resumes",
    });
}

test "a suspension after an assertion is reported" {
    const source = "async function f(a) {\n    assert(a);\n    await g(a);\n}\n";

    try testing.expect_findings(@This(), .javascript, source, &.{
        "the function suspends after asserting; what it asserted may not hold when it resumes",
    });
}

test "an assertion in a closure the suspension runs outside is quiet" {
    const closure = "async fn read(s: &Semaphore) -> u32 {\n" ++
        "    let acquire = async {\n        s.acquire(1).await.unwrap_or_else(|_| {\n" ++
        "            unreachable!()\n        })\n    };\n\n    acquire.await\n}\n";

    const awaited = "async fn write(s: &Semaphore, count: u32) -> u32 {\n" ++
        "    let acquire = async {\n        debug_assert_ne!(count, 0);\n" ++
        "        s.acquire(count).await\n    };\n\n    acquire.await\n}\n";

    try testing.expect_quiet(@This(), .rust, closure);
    try testing.expect_anchors(@This(), .rust, awaited, &.{ .{ 4, 26 }, .{ 7, 13 } });
}

test "an assertion whose arguments hold the suspension runs after it resumes" {
    const enclosing = "async fn run(stream: &mut Stream) {\n" ++
        "    assert_eq!(Some(1), stream.next().await);\n}\n";

    const preceding = "async fn run(stream: &mut Stream) {\n    assert!(stream.ready());\n" ++
        "    assert_eq!(Some(1), stream.next().await);\n}\n";

    try testing.expect_quiet(@This(), .rust, enclosing);
    try testing.expect_anchors(@This(), .rust, preceding, &.{.{ 3, 39 }});
}

test "a comptime assertion is no precondition a suspension can break" {
    const proven = "fn load(group: *Group, io: Io) !void {\n" ++
        "    errdefer comptime unreachable;\n\n    try group.await(io);\n}\n";

    const checked = "fn load(group: *Group, io: Io) !void {\n    assert(group.count > 0);\n\n" ++
        "    try group.await(io);\n}\n";

    try testing.expect_quiet(@This(), .zig, proven);
    try testing.expect_anchors(@This(), .zig, checked, &.{.{ 4, 15 }});
}

test "a rust await written outside its postfix is no suspension" {
    const quiet = "fn parse(p: &mut Parser) {\n    assert!(p.at(DOT));\n\n" ++
        "    if p.nth(1) == T![await] {\n        p.bump(T![await]);\n    }\n}\n";

    const postfix = "async fn wait(s: &Signal) {\n    assert!(s.ready());\n\n" ++
        "    s.changed().await;\n}\n";

    try testing.expect_quiet(@This(), .rust, quiet);
    try testing.expect_anchors(@This(), .rust, postfix, &.{.{ 4, 17 }});
}

test "a suspension before any assertion is quiet" {
    const source = "async function f(a) {\n    await g(a);\n    assert(a);\n}\n";

    try testing.expect_quiet(@This(), .javascript, source);
}

test "a zig enum literal named await is not a suspension" {
    const source = "fn f(kind: Kind) void {\n    assert(kind != .yield);\n\n" ++
        "    switch (kind) {\n        .await => {},\n        else => {},\n    }\n}\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "a zig await call is a suspension" {
    const source = "fn f(group: *Group, io: Io) !void {\n    assert(group.count > 0);\n\n" ++
        "    try group.await(io);\n}\n";

    try testing.expect_findings(@This(), .zig, source, &.{
        "the function suspends after asserting; what it asserted may not hold when it resumes",
    });
}

test "a member named after a suspending keyword is not a suspension" {
    const source = "async function f(a) {\n    assert(a);\n    return a.await;\n}\n";

    try testing.expect_quiet(@This(), .javascript, source);
}

test "an assertion through a zig file alias counts as one" {
    const aliased = "const std = @import(\"std\");\nconst expect = std.testing.expect;\n" ++
        "const Group = std.Io.Group;\nconst Io = std.Io;\n\n" ++
        "fn f(group: *Group, io: Io, x: u8) !void {\n    try expect(x > 0);\n" ++
        "    try group.await(io);\n}\n";

    const spelled = "const std = @import(\"std\");\nconst Group = std.Io.Group;\n" ++
        "const Io = std.Io;\n\nfn f(group: *Group, io: Io, x: u8) !void {\n" ++
        "    try std.testing.expect(x > 0);\n    try group.await(io);\n}\n";

    try testing.expect_anchors(@This(), .zig, aliased, &.{.{ 8, 15 }});
    try testing.expect_anchors(@This(), .zig, spelled, &.{.{ 7, 15 }});
}

test "a suspension in test scope is quiet" {
    const tested = "const std = @import(\"std\");\nconst assert = std.debug.assert;\n" ++
        "const Group = std.Io.Group;\n\ntest \"s\" {\n    var group: Group = .init;\n" ++
        "    const io = std.testing.io;\n    const x: u8 = 1;\n\n    assert(x > 0);\n" ++
        "    try group.await(io);\n}\n";

    const shipped = "const std = @import(\"std\");\nconst assert = std.debug.assert;\n" ++
        "const Group = std.Io.Group;\nconst Io = std.Io;\n\n" ++
        "pub fn s(group: *Group, io: Io, x: u8) !void {\n    assert(x > 0);\n" ++
        "    try group.await(io);\n}\n";

    try testing.expect_quiet(@This(), .zig, tested);
    try testing.expect_anchors(@This(), .zig, shipped, &.{.{ 8, 15 }});
}

test "an assertion on an arm the suspension does not share runs on another path" {
    const zig = "const std = @import(\"std\");\nconst assert = std.debug.assert;\n" ++
        "const Group = std.Io.Group;\nconst Io = std.Io;\n\n" ++
        "fn branched(x: u8, group: *Group, io: Io) !void {\n    if (x == 0) {\n" ++
        "        assert(x == 0);\n    } else {\n        try group.await(io);\n    }\n}\n\n" ++
        "fn switched(x: u8, group: *Group, io: Io) !void {\n    switch (x) {\n" ++
        "        0 => assert(x == 0),\n        else => try group.await(io),\n    }\n}\n\n" ++
        "fn looped(items: []const u8, group: *Group, io: Io) !void {\n" ++
        "    for (items) |x| {\n        if (x == 0) {\n            assert(x == 0);\n" ++
        "        } else {\n            try group.await(io);\n        }\n    }\n}\n";

    const python = "async def branched(x, work):\n    if x == 0:\n        assert x == 0\n" ++
        "    elif x == 1:\n        assert x == 1\n    else:\n        await work()\n\n\n" ++
        "async def matched(x, work):\n    match x:\n        case 0:\n" ++
        "            assert x == 0\n        case _:\n            await work()\n\n\n" ++
        "async def looped(items, work):\n    for x in items:\n        if x == 0:\n" ++
        "            assert x == 0\n        else:\n            await work()\n";

    const rust = "async fn matched(x: u32) {\n    match x {\n        0 => assert!(x == 0),\n" ++
        "        _ => work().await,\n    }\n}\n";

    try testing.expect_anchors(@This(), .zig, zig, &.{.{ 26, 23 }});
    try testing.expect_anchors(@This(), .python, python, &.{.{ 23, 13 }});
    try testing.expect_quiet(@This(), .rust, rust);
}

test "a javascript case that falls through shares the path of the next one" {
    const source = "async function parted(x) {\n    switch (x) {\n        case 0:\n" ++
        "            assert(x === 0);\n            break;\n        default:\n" ++
        "            await work();\n    }\n}\n\nasync function fallen(x) {\n" ++
        "    switch (x) {\n        case 0:\n            assert(x === 0);\n" ++
        "        default:\n            await work();\n    }\n}\n";

    try testing.expect_anchors(@This(), .javascript, source, &.{.{ 16, 13 }});
}

test "a python async with or async for suspends at its async" {
    const source = "async def entered(lock, x):\n    assert x\n    async with lock:\n" ++
        "        pass\n\n\nasync def iterated(stream, x):\n    assert x\n" ++
        "    async for item in stream:\n        print(item)\n\n\n" ++
        "async def comprehended(stream, x):\n    assert x\n" ++
        "    return [item async for item in stream]\n\n\nasync def defined(x):\n" ++
        "    assert x\n\n    async def inner():\n        pass\n\n    return inner\n";

    try testing.expect_anchors(@This(), .python, source, &.{ .{ 3, 5 }, .{ 9, 5 }, .{ 15, 18 } });
}

test "a zig cancel handed the io waits as await does" {
    const source = "const std = @import(\"std\");\nconst assert = std.debug.assert;\n" ++
        "const Group = std.Io.Group;\nconst Io = std.Io;\n\n" ++
        "const Server = struct {\n    group: Group,\n    io: Io,\n};\n\n" ++
        "const Trace = struct {\n    count: u8,\n\n" ++
        "    fn cancel(trace: *Trace, event: Event) void {\n        _ = event;\n\n" ++
        "        trace.count = 0;\n    }\n};\n\nconst Event = enum { commit };\n\n" ++
        "fn work(x: u8) u8 {\n    return x;\n}\n\nfn future_cancel(x: u8, io: Io) u8 {\n" ++
        "    assert(x > 0);\n\n    var future = io.async(work, .{x});\n\n" ++
        "    return future.cancel(io);\n}\n\nfn group_cancel(server: *Server) void {\n" ++
        "    assert(server.group.state == 0);\n\n    server.group.cancel(server.io);\n}\n\n" ++
        "fn trace_cancel(trace: *Trace) void {\n    assert(trace.count > 0);\n\n" ++
        "    trace.cancel(.commit);\n}\n";

    try testing.expect_anchors(@This(), .zig, source, &.{ .{ 32, 19 }, .{ 38, 18 } });
}

test "a zig wait under another std.Io name is a suspension" {
    const source = "const std = @import(\"std\");\nconst assert = std.debug.assert;\n" ++
        "const Io = std.Io;\n\nfn batched(batch: *Io.Batch, io: Io, x: u8) !void {\n" ++
        "    assert(x > 0);\n\n    try batch.awaitConcurrent(io, .none);\n}\n\n" ++
        "fn selected(select: *Io.Select(u8), x: u8) void {\n    assert(x > 0);\n\n" ++
        "    select.cancelDiscard();\n}\n";

    try testing.expect_anchors(@This(), .zig, source, &.{ .{ 8, 15 }, .{ 14, 12 } });
}

test "a python assert holds every suspension its statement spells" {
    const python = "async def parenless(stream):\n    assert await stream.next()\n\n\n" ++
        "async def messaged(x, describe):\n    assert x, await describe()\n\n\n" ++
        "async def later(stream):\n    assert stream\n    await stream.next()\n";

    const javascript = "async function f(stream) {\n    assert.ok(await stream.next());\n}\n\n" ++
        "async function g(stream) {\n    assert.ok(stream);\n    await stream.next();\n}\n";

    try testing.expect_anchors(@This(), .python, python, &.{.{ 11, 5 }});
    try testing.expect_anchors(@This(), .javascript, javascript, &.{.{ 7, 5 }});
}

test "a python raise guard asserts as an assert statement does" {
    const source = "async def asserted(user, fetch):\n    assert user.is_active\n" ++
        "    return await fetch(user)\n\n\nasync def guarded(user, fetch):\n" ++
        "    if not user.is_active:\n        raise PermissionError(\"inactive\")\n" ++
        "    return await fetch(user)\n\n\nasync def checked(user, fetch):\n" ++
        "    if not await fetch(user):\n        raise PermissionError(\"inactive\")\n\n\n" ++
        "async def branched(user, fetch, log):\n    if not user.is_active:\n" ++
        "        raise PermissionError(\"inactive\")\n    else:\n        log(user)\n" ++
        "    return await fetch(user)\n";

    try testing.expect_anchors(@This(), .python, source, &.{ .{ 3, 12 }, .{ 9, 12 } });
}

test "a python type-checking assertion and a zig comptime block assertion are quiet" {
    const python = "from typing import TYPE_CHECKING\nimport typing\n\n\n" ++
        "def gen(parent):\n    if TYPE_CHECKING:\n        assert parent is not None\n" ++
        "    yield parent\n\n\n" ++
        "def qualified(parent):\n    if typing.TYPE_CHECKING:\n" ++
        "        assert parent is not None\n    yield parent\n\n\n" ++
        "def negated(parent):\n    if not TYPE_CHECKING:\n" ++
        "        assert parent is not None\n    yield parent\n\n\n" ++
        "def else_arm(parent):\n    if TYPE_CHECKING:\n        pass\n    else:\n" ++
        "        assert parent is not None\n    yield parent\n";

    const zig = "const std = @import(\"std\");\nconst assert = std.debug.assert;\n\n" ++
        "fn run(group: *std.Io.Group, io: std.Io, comptime n: u32) !void {\n" ++
        "    comptime {\n        assert(n > 0);\n    }\n\n" ++
        "    try group.await(io);\n}\n";

    try testing.expect_anchors(@This(), .python, python, &.{ .{ 20, 5 }, .{ 28, 5 } });
    try testing.expect_quiet(@This(), .zig, zig);
}

test "a zig std.Io sleep, queue, event, condition, semaphore, or mutex wait is a suspension" {
    const waiting = "const std = @import(\"std\");\nconst assert = std.debug.assert;\n" ++
        "const Io = std.Io;\n\n" ++
        "fn sleeper(io: Io, x: u8) !void {\n    assert(x > 0);\n\n" ++
        "    try io.sleep(.fromMilliseconds(5), .awake);\n}\n\n" ++
        "fn queued(queue: *Io.Queue(u8), io: Io, x: u8) !u8 {\n    assert(x > 0);\n\n" ++
        "    return try queue.getOne(io);\n}\n\n" ++
        "fn waited(event: *Io.Event, cond: *Io.Condition, mutex: *Io.Mutex, " ++
        "sem: *Io.Semaphore, io: Io, x: u8) !void {\n    assert(x > 0);\n\n" ++
        "    try event.wait(io);\n    try cond.wait(io, mutex);\n    try sem.wait(io);\n}\n";

    const unrelated = "const std = @import(\"std\");\nconst assert = std.debug.assert;\n\n" ++
        "fn local(map: anytype, key: u32, val: u32) !void {\n    assert(key > 0);\n\n" ++
        "    _ = map.get(key);\n    try map.put(key, val);\n}\n";

    try testing.expect_anchors(@This(), .zig, waiting, &.{
        .{ 8, 12 },
        .{ 14, 22 },
        .{ 20, 15 },
        .{ 21, 14 },
        .{ 22, 13 },
    });
    try testing.expect_quiet(@This(), .zig, unrelated);
}

test "a qualified zig comptime assertion behaves like its bare alias" {
    const quiet = "const std = @import(\"std\");\nconst debug = std.debug;\n" ++
        "const assert = std.debug.assert;\n\n" ++
        "fn qualified(group: *std.Io.Group, io: std.Io) !void {\n" ++
        "    comptime std.debug." ++ "assert(@sizeOf(u32) == 4);\n\n" ++
        "    try group.await(io);\n}\n\n" ++
        "fn shorthand(group: *std.Io.Group, io: std.Io) !void {\n" ++
        "    comptime debug.assert(@sizeOf(u32) == 4);\n\n" ++
        "    try group.await(io);\n}\n\n" ++
        "fn imported(group: *std.Io.Group, io: std.Io) !void {\n" ++
        "    comptime @import(\"std\").debug.assert(@sizeOf(u32) == 4);\n\n" ++
        "    try group.await(io);\n}\n\n" ++
        "fn bare(group: *std.Io.Group, io: std.Io) !void {\n" ++
        "    comptime assert(@sizeOf(u32) == 4);\n\n" ++
        "    try group.await(io);\n}\n\n" ++
        "fn blocked(group: *std.Io.Group, io: std.Io) !void {\n" ++
        "    comptime {\n        std.debug." ++ "assert(@sizeOf(u32) == 4);\n    }\n\n" ++
        "    try group.await(io);\n}\n";

    const runtime = "const std = @import(\"std\");\n\n" ++
        "fn checked(group: *std.Io.Group, io: std.Io, count: u32) !void {\n" ++
        "    std.debug." ++ "assert(count > 0);\n\n    try group.await(io);\n}\n\n" ++
        "fn after_comptime(group: *std.Io.Group, io: std.Io, count: u32) !void {\n" ++
        "    comptime {\n        _ = @sizeOf(u32);\n    }\n\n" ++
        "    std.debug." ++ "assert(count > 0);\n\n    try group.await(io);\n}\n";

    try testing.expect_quiet(@This(), .zig, quiet);
    try testing.expect_anchors(@This(), .zig, runtime, &.{ .{ 6, 15 }, .{ 16, 15 } });
}

test "a python type checking alias from typing or typing extensions is quiet while others report" {
    const quiet = "from typing import TYPE_CHECKING as _TYPE_CHECKING\n" ++
        "from typing_extensions import TYPE_CHECKING as _EXT_TYPE_CHECKING\n" ++
        "import typing as t\nimport typing_extensions as te\n\n\n" ++
        "def aliased(parent):\n    if _TYPE_CHECKING:\n        assert parent is not None\n" ++
        "    yield parent\n\n\n" ++
        "def extended(parent):\n    if _EXT_TYPE_CHECKING:\n" ++
        "        assert parent is not None\n    yield parent\n\n\n" ++
        "def module_alias(parent):\n    if t.TYPE_CHECKING:\n" ++
        "        assert parent is not None\n    yield parent\n\n\n" ++
        "def ext_module_alias(parent):\n    if te.TYPE_CHECKING:\n" ++
        "        assert parent is not None\n    yield parent\n\n\n" ++
        "async def guarded(user, fetch):\n    if _TYPE_CHECKING:\n" ++
        "        if not user.is_active:\n            raise PermissionError(\"inactive\")\n" ++
        "    return await fetch(user)\n";

    const reported = "from myapp import FLAG as _TYPE_CHECKING\n" ++
        "from myapp import TYPE_CHECKING as _LOCAL_TC\n" ++
        "from typing import TYPE_CHECKING as _TYPING_TC\nimport myapp as m\n\n\n" ++
        "def wrong_symbol(parent):\n    if _TYPE_CHECKING:\n" ++
        "        assert parent is not None\n    yield parent\n\n\n" ++
        "def wrong_module(parent):\n    if _LOCAL_TC:\n" ++
        "        assert parent is not None\n    yield parent\n\n\n" ++
        "def wrong_mod_attr(parent):\n    if m.TYPE_CHECKING:\n" ++
        "        assert parent is not None\n    yield parent\n\n\n" ++
        "def negated(parent):\n    if not _TYPING_TC:\n" ++
        "        assert parent is not None\n    yield parent\n\n\n" ++
        "def else_arm(parent):\n    if _TYPING_TC:\n        pass\n    else:\n" ++
        "        assert parent is not None\n    yield parent\n";

    try testing.expect_quiet(@This(), .python, quiet);

    try testing.expect_anchors(@This(), .python, reported, &.{
        .{ 10, 5 },
        .{ 16, 5 },
        .{ 22, 5 },
        .{ 28, 5 },
        .{ 36, 5 },
    });
}

test "a javascript function or method named like an assert is not an assertion" {
    const source = "async function assertWritableOutput(outputPath, overwrite) {\n" ++
        "    const outputStats = await lstat(outputPath);\n    return outputStats;\n}\n\n" ++
        "class Injected {\n    async expect(element, options) {\n" ++
        "        return await check(element, options);\n    }\n}\n\n" ++
        "async function* assertStream(source) {\n    yield await read(source);\n}\n";

    try testing.expect_quiet(@This(), .javascript, source);
    try testing.expect_quiet(@This(), .typescript, source);
}

test "javascript unlisted assert helpers are quiet while generic assertions count" {
    const helpers = "function* walk(current, debugListId) {\n" ++
        "    OpList.assertIsOwned(current, debugListId);\n    yield current;\n}\n\n" ++
        "async function load(filePath) {\n    assertValidFilePath(filePath);\n" ++
        "    return await readFile(filePath);\n}\n";

    const generic_before = "async function checked(value: unknown) {\n" ++
        "    assert<string>(value);\n    await use(value);\n}\n";

    const generic_holding = "async function holding_generic(stream: Stream) {\n" ++
        "    assert<string>(await stream.next());\n}\n\n" ++
        "async function holding_strict(stream: Stream) {\n" ++
        "    assert.strict.ok(await stream.next());\n}\n";

    try testing.expect_quiet(@This(), .typescript, helpers);
    try testing.expect_anchors(@This(), .typescript, generic_before, &.{.{ 3, 5 }});
    try testing.expect_quiet(@This(), .typescript, generic_holding);
}

test "a javascript case clause that returns or throws and ternary arms are quiet" {
    const quiet = "async function returning(v, x, y) {\n    switch (v) {\n" ++
        "        case 1:\n            assert(x);\n            return;\n" ++
        "        default:\n            assert(x);\n            throw new Error();\n" ++
        "    }\n    await y;\n}\n\nasync function ternary(x, y) {\n" ++
        "    return x ? assert(x) : await y;\n}\n";

    const reported = "async function breaking(v, x, y) {\n    switch (v) {\n" ++
        "        case 1:\n            assert(x);\n            break;\n" ++
        "    }\n    await y;\n}\n\nasync function condition(x, y, z) {\n" ++
        "    return assert(x) ? await y : z;\n}\n\nasync function case_label(v, x, y) {\n" ++
        "    switch (v) {\n        case assert(x):\n            return;\n    }\n" ++
        "    await y;\n}\n";

    try testing.expect_quiet(@This(), .javascript, quiet);

    try testing.expect_anchors(@This(), .javascript, reported, &.{
        .{ 7, 5 },
        .{ 11, 24 },
        .{ 19, 5 },
    });
}

test "a rust compile-time const or static assertion is quiet while a runtime one reports" {
    const quiet = "async fn inline_block(x: u32) -> u32 {\n" ++
        "    const { assert!(1 > 0) };\n    run().await;\n    x\n}\n\n" ++
        "async fn value_block(x: u32) -> u32 {\n" ++
        "    let _ = const { assert!(1 > 0); 1 };\n    run().await;\n    x\n}\n\n" ++
        "async fn const_item(x: u32) -> u32 {\n" ++
        "    const _: () = assert!(1 > 0);\n" ++
        "    const CHECK: () = assert!(u32::BITS == 32);\n    run().await;\n    x\n}\n\n" ++
        "async fn static_item(x: u32) -> u32 {\n" ++
        "    static CHECK: () = assert!(1 > 0);\n    run().await;\n    x\n}\n";

    const reported = "async fn after_const(x: u32) -> u32 {\n" ++
        "    const { assert!(1 > 0) };\n    assert!(x > 0);\n    run().await;\n    x\n}\n";

    try testing.expect_quiet(@This(), .rust, quiet);
    try testing.expect_anchors(@This(), .rust, reported, &.{.{ 4, 11 }});
}

test "a zig std.Io suspension called through its type passes the io after the receiver" {
    const reported = "const std = @import(\"std\");\nconst assert = std.debug.assert;\n" ++
        "const Io = std.Io;\n\n" ++
        "fn through_types(\n    d: Io.Clock.Duration,\n    t: Io.Timeout,\n" ++
        "    m: *Io.Mutex,\n    q: *Io.Queue(u8),\n    io: Io,\n    x: u8,\n) !void {\n" ++
        "    assert(x > 0);\n\n" ++
        "    try std.Io.Clock.Duration.sleep(d, io);\n" ++
        "    try std.Io.Timeout.sleep(t, io);\n" ++
        "    try Io.Mutex.lock(m, io);\n" ++
        "    _ = try std.Io.Queue(u8).getOne(q, io);\n}\n";

    const quiet = "const std = @import(\"std\");\nconst assert = std.debug.assert;\n" ++
        "const Io = std.Io;\n\n" ++
        "fn unrelated(\n    map: anytype,\n    key: u32,\n    io: Io,\n" ++
        "    d: Io.Clock.Duration,\n    other: u32,\n) !void {\n" ++
        "    assert(key > 0);\n\n" ++
        "    try map.put(key, io);\n" ++
        "    try std.Io.Clock.Duration.sleep(d, other);\n}\n";

    try testing.expect_anchors(@This(), .zig, reported, &.{
        .{ 15, 31 },
        .{ 16, 24 },
        .{ 17, 18 },
        .{ 18, 30 },
    });
    try testing.expect_quiet(@This(), .zig, quiet);
}

test "a suspension in a matcher's argument is held by its expectation" {
    const quiet =
        \\async function f(x, y) {
        \\    expect(x).toBe(await y);
        \\    return x;
        \\}
        \\async function g(x, y) {
        \\    expect(x).not.toEqual([1, await y]);
        \\}
        \\async function h(x, y) {
        \\    await expect(x).resolves.toBe(await y);
        \\}
        \\
    ;

    const reported =
        \\async function f(x, y) {
        \\    expect(x).toBe(1);
        \\    await y;
        \\}
        \\async function g(x, y, z) {
        \\    expect(x).toBe(1);
        \\    expect(x).toBe(await y);
        \\}
        \\async function h(x, y) {
        \\    use(expect(x), await y);
        \\}
        \\
    ;

    try testing.expect_quiet(@This(), .javascript, quiet);
    try testing.expect_quiet(@This(), .typescript, quiet);
    try testing.expect_anchors(@This(), .javascript, reported, &.{
        .{ 3, 5 },
        .{ 7, 20 },
        .{ 10, 20 },
    });
}
