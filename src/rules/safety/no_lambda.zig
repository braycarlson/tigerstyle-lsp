const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const languages = @import("../../linter.zig").languages;
const support = @import("../support.zig");
const scan = scylla.scan;
const stream = scylla.stream;
const testing = @import("../testing.zig");
const Context = @import("../context.zig");
const JsView = scylla.javascript.View;
const Language = scylla.Language;
const MacroBodies = @import("../macro_bodies.zig");
const MacroOpeners = @import("../macro_openers.zig");
const Rule = scylla.Rule;
const Sink = scylla.rule.Sink;
const Span = scylla.Span;
const Token = scylla.Token;

pub const rule: Rule = .{
    .citations = &.{
        .{
            .standard = "TigerStyle",
            .text = "\"Get the nouns and verbs just right. Great names are the essence of " ++
                "great code, they capture what a thing is or does, and provide a crisp, " ++
                "intuitive mental model.\"",
        },
        .{
            .standard = "TigerStyle",
            .text = "\"All control flow should be handled by _one_ function, the rest " ++
                "shouldn't care about control flow at all. In other words, \"push `if`s up and " ++
                "`for`s down\".\"",
        },
    },
    .code = "TS015",
    .default_on = true,
    .description = "A named function carries a name in the traceback, where a lambda carries none.",
    .explanation = "",
    .fix_title = "",
    .fixable = .never,
    .group = .stable,
    .name = "no-lambda",
    .severity = .warning,
    .summary = "An anonymous function cannot be named or tested; use a named one",
    .url = "",
};

const Group = struct {
    assigns: bool,
    from: u32,
    open: ?u32,

    fn before(tokens: []const Token, held: *?Group, from: u32) Group {
        assert(from < tokens.len);

        const group: Group = .scan(tokens, held, from);

        held.* = group;

        return group;
    }

    fn scan(tokens: []const Token, held: *const ?Group, from: u32) Group {
        assert(from < tokens.len);
        if (held.*) |*known| assert(known.from < tokens.len);

        var group: Group = .{ .assigns = false, .from = from, .open = null };
        var depth: u32 = 0;
        var offset = from;

        for (0..from) |_| {
            if (depth == 0) {
                if (held.*) |*known| {
                    if (known.from == offset) return .{
                        .assigns = group.assigns or known.assigns,
                        .from = from,
                        .open = known.open,
                    };
                }
            }

            offset -= 1;

            const token = tokens[offset];

            if (token.closes_a_group_or_block()) {
                depth += 1;
            } else if (token.opens_a_group_or_block()) {
                if (depth == 0) {
                    group.open = offset;

                    return group;
                }

                depth -= 1;
            } else if (depth == 0) {
                if (stops_an_argument(token)) return group;
                if (token.is_punctuation(.assign)) group.assigns = true;
            } else {}
        }

        assert(offset == 0);

        return group;
    }
};

const Groups = [group_count_max]?Group;
const arm_arrow = "=>";
const async_word = "async";
const deferring_words = [_][]const u8{ "defer", "go" };
const directive_mark = "#";
const group_count_max: u32 = 2;
const group_depth_max: u32 = 64;
const parameter_bar = "|";
const piece_count: u32 = 24;
const procedure_binding = ":=";
const round_count: u32 = 300;
const unnamed_message = "the expression is an unnamed function";

pub fn run(context: *const Context, sink: *Sink) void {
    const tokens = context.tokens;

    assert(tokens.len <= std.math.maxInt(u32));

    if (is_script(context.front.language)) {
        javascript_run(context, sink);

        return;
    }

    var groups: Groups = @splat(null);

    for (tokens, 0..) |token, position| {
        const index: u32 = @intCast(position);

        if (opens_an_arrow(context, index)) {
            arrow_report(context, sink, &groups, index);

            continue;
        }

        if (!token.is_keyword(.lambda)) {
            if (!binds_a_procedure_literal(context, index)) continue;
        }

        if (!carries_a_body(context, index)) continue;
        if (fills_a_constant(context, token)) continue;
        if (separates_alternatives(context, index)) continue;
        if (inside_a_signature(context, token.offset)) continue;
        if (passed_as_an_argument(context, &groups, index)) continue;
        if (invoked_immediately(context, index)) continue;

        const start = context.pairs.modifier_start(context.source, .{
            .index = index,
            .skip_count_max = support.modifier_count_max,
        });

        assert(start <= index);

        if (invoked_in_parentheses(context, start)) continue;

        sink.report(tokens[start].span(), unnamed_message);
    }
}

fn is_script(language: Language) bool {
    const script = language == .javascript or language == .typescript;

    if (language == .javascript) assert(script);
    if (language == .python) assert(!script);

    return script;
}

fn javascript_run(context: *const Context, sink: *Sink) void {
    assert(is_script(context.front.language));

    const lambdas = context.front.nodes_of(.lambda);
    const functions = context.front.nodes_of(.function);
    var lambda_index: usize = 0;
    var function_index: usize = 0;

    assert(lambdas.len <= context.front.node_count());
    assert(functions.len <= context.front.node_count());

    for (0..lambdas.len + functions.len) |_| {
        const pick_lambda = pick_lambda: {
            if (lambda_index == lambdas.len) break :pick_lambda false;
            if (function_index == functions.len) break :pick_lambda true;

            break :pick_lambda lambdas[lambda_index] < functions[function_index];
        };

        const position = if (pick_lambda) lambdas[lambda_index] else functions[function_index];

        if (pick_lambda) lambda_index += 1 else function_index += 1;

        const view = context.view(position);

        assert(view == .javascript);

        javascript_check(context, sink, view.javascript);
    }

    assert(lambda_index == lambdas.len);
    assert(function_index == functions.len);
}

fn javascript_check(context: *const Context, sink: *Sink, node: JsView) void {
    assert(is_script(context.front.language));
    assert(node.index() < context.front.node_count());

    const anchor = javascript_anchor(node) orelse return;
    if (javascript_exempt(node)) return;

    sink.report(anchor, unnamed_message);
}

fn javascript_anchor(node: JsView) ?Span {
    assert(node.index() < node.node_count());

    switch (node.kind()) {
        .arrow_function => {
            const start = node.token_start();
            const end = node.token_end();

            assert(start <= end);

            for (start..end) |offset| {
                const position: u32 = @intCast(offset);
                if (node.token_kind(position) == .comment) continue;
                return node.token_at(position).span();
            }

            return null;
        },
        .function_expression, .generator_function => {
            const function = node.as_function() orelse return null;
            if (function.name_token() != null) return null;

            const keyword = node.token_first(.function_keyword) orelse return null;
            return node.token_at(keyword).span();
        },
        else => return null,
    }
}

fn javascript_exempt(node: JsView) bool {
    assert(node.index() < node.node_count());
    assert(
        node.kind() == .arrow_function or
            node.kind() == .function_expression or
            node.kind() == .generator_function,
    );

    var held = node;

    for (0..group_depth_max) |_| {
        const parent = held.parent() orelse return false;

        switch (parent.kind()) {
            .parenthesized_expression => {
                held = parent;

                continue;
            },
            .as_expression, .satisfies_expression => {
                const first = parent.child_first() orelse return false;
                if (first.index() != held.index()) return false;

                held = parent;

                continue;
            },
            .type_assertion => {
                const last = parent.children().last() orelse return false;
                if (last.index() != held.index()) return false;

                held = parent;

                continue;
            },
            .arguments => {
                const owner = parent.parent() orelse return false;
                return owner.kind() == .call_expression or owner.kind() == .new_expression;
            },
            .call_expression, .new_expression => {
                const call = parent.as_call() orelse return false;
                const callee = call.callee() orelse return false;
                return callee.index() == held.index();
            },
            .template_substitution => return javascript_tagged_substitution(parent),
            else => return false,
        }
    }

    return false;
}

fn javascript_tagged_substitution(substitution: JsView) bool {
    assert(substitution.kind() == .template_substitution);
    assert(substitution.index() < substitution.node_count());

    const template = substitution.parent() orelse return false;
    if (template.kind() != .template_string) return false;

    const owner = template.parent() orelse return false;
    if (owner.kind() != .call_expression) return false;

    const call = owner.as_call() orelse return false;
    const callee = call.callee() orelse return false;
    return callee.index() != template.index();
}

fn separates_alternatives(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    if (context.front.language != .rust) return false;
    if (opens_a_parsed_closure(context, index)) return false;
    if (!MacroBodies.holds(context, index)) return true;
    return !closes_its_parameters(context, index);
}

fn opens_a_parsed_closure(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    const function = context.function_at(context.tokens[index].offset) orelse return false;
    if (function.category() != .lambda) return false;

    const start = context.lexer_index_from(function.span().offset);

    assert(start <= index);

    for (context.tokens[start..index]) |token| {
        if (token.is_keyword(.lambda)) return false;
    }

    return true;
}

fn closes_its_parameters(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    if (context.tokens[index].length > parameter_bar.len) return true;

    var depth: u32 = 0;

    for (context.tokens[index + 1 ..]) |token| {
        if (token.closes_a_group_or_block()) {
            if (depth == 0) return false;

            depth -= 1;
        }

        if (depth == 0) {
            const text = context.text(token);
            if (std.mem.eql(u8, text, parameter_bar)) return true;
            if (std.mem.eql(u8, text, arm_arrow)) return false;
            if (token.is_punctuation(.semicolon)) return false;
        }

        if (token.opens_a_group_or_block()) depth += 1;
    }

    return false;
}

fn opens_an_arrow(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    const token = context.tokens[index];

    if (!context.conventions.arrows_open_lambdas) return false;
    if (!token.is_punctuation(.other)) return false;

    const arrow = std.mem.eql(u8, context.text(token), arm_arrow);

    if (arrow) assert(token.length == arm_arrow.len);

    return arrow;
}

fn binds_a_procedure_literal(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    if (!context.tokens[index].is_keyword(.function)) return false;
    if (index == 0) return false;

    const before = context.tokens[directives_start(context, index) -| 1];
    if (!before.is_punctuation(.assign_declare)) return false;

    const binds = std.mem.eql(u8, context.text(before), procedure_binding);

    if (binds) assert(before.length == procedure_binding.len);

    return binds;
}

fn directives_start(context: *const Context, index: u32) u32 {
    assert(index > 0);
    assert(index < context.tokens.len);

    var start = index;

    for (0..support.modifier_count_max) |_| {
        const before = context.significant_before(start) orelse break;
        if (!std.mem.startsWith(u8, context.text(context.tokens[before]), directive_mark)) break;

        start = before;
    }

    assert(start <= index);

    return start;
}

fn fills_a_constant(context: *const Context, token: Token) bool {
    assert(token.end() <= context.source.len);

    if (context.front.language != .odin) return false;

    const literal = context.view_at(.lambda, token.offset) orelse return false;
    const holder = literal.parent() orelse return false;
    if (holder.category() != .declaration) return false;

    const declaration = holder.as_declaration() orelse return false;
    if (!declaration.is_constant()) return false;

    assert(holder.span().contains(token.offset));

    return true;
}

fn arrow_report(context: *const Context, sink: *Sink, groups: *Groups, arrow: u32) void {
    assert(arrow < context.tokens.len);

    const start = arrow_start(context, arrow) orelse return;
    const token = context.tokens[start];

    assert(start < arrow);

    if (inside_a_signature(context, token.offset)) return;
    if (passed_as_an_argument(context, groups, start)) return;
    if (invoked_in_parentheses(context, start)) return;

    sink.report(token.span(), unnamed_message);
}

fn arrow_start(context: *const Context, arrow: u32) ?u32 {
    assert(arrow < context.tokens.len);

    if (arrow == 0) return null;

    const previous = arrow - 1;
    const token = context.tokens[previous];

    const start = start: {
        if (token.kind == .identifier) break :start previous;
        if (!token.is_punctuation(.paren_close)) return null;

        break :start context.pairs.open_of(previous) orelse return null;
    };

    assert(start <= previous);

    if (start == 0) return start;

    const asynchronous = std.mem.eql(u8, context.text(context.tokens[start - 1]), async_word);
    const first = if (asynchronous) start - 1 else start;

    assert(first < arrow);

    return first;
}

fn invoked_in_parentheses(context: *const Context, start: u32) bool {
    assert(start < context.tokens.len);

    if (start == 0) return false;

    const before = start - 1;
    if (!context.tokens[before].is_punctuation(.paren_open)) return false;

    const close = context.pairs.partner_of(before) orelse return false;

    assert(close > before);

    if (close + 1 >= context.tokens.len) return false;
    return context.tokens[close + 1].is_punctuation(.paren_open);
}

fn carries_a_body(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    const tokens = context.tokens;
    if (index + 1 >= tokens.len) return true;
    if (!tokens[index + 1].is_punctuation(.paren_open)) return true;

    if (index > 0) {
        if (tokens[index - 1].is_punctuation(.bracket_close)) return false;
    }

    const arguments = context.pairs.arguments_of(index) orelse return true;

    assert(arguments.first < arguments.last);

    var depth: u32 = 0;

    for (tokens[arguments.last + 1 ..]) |token| {
        if (token.kind == .block_start) return depth == 0;

        if (token.opens_a_group()) {
            depth += 1;
        } else if (token.closes_a_group()) {
            if (depth == 0) return false;

            depth -= 1;
        } else if (depth == 0) {
            if (stops_a_signature(token)) return false;
        } else {}
    }

    return false;
}

fn invoked_immediately(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    const tokens = context.tokens;
    if (index + 1 >= tokens.len) return false;
    if (!tokens[index + 1].is_punctuation(.paren_open)) return false;

    const arguments = context.pairs.arguments_of(index) orelse return false;

    assert(arguments.first < arguments.last);

    var depth: u32 = 0;

    for (tokens[arguments.last + 1 ..], arguments.last + 1..) |token, offset| {
        if (depth == 0) {
            if (token.is_punctuation(.semicolon)) return false;
        }

        if (token.kind == .block_start) depth += 1;
        if (token.kind != .block_end) continue;
        if (depth == 0) return false;

        depth -= 1;

        if (depth > 0) continue;
        if (offset + 1 >= tokens.len) return false;
        return tokens[offset + 1].is_punctuation(.paren_open);
    }

    return false;
}

fn stops_a_signature(token: Token) bool {
    assert(token.length <= std.math.maxInt(u32) - token.offset);

    const stops = switch (token.kind) {
        .block_end, .newline => true,
        .punctuation => |punctuation| switch (punctuation) {
            .comma, .semicolon => true,
            else => false,
        },
        else => false,
    };

    if (stops) assert(token.kind != .identifier);
    if (stops) assert(!token.opens_a_group_or_block());

    return stops;
}

fn inside_a_signature(context: *const Context, offset: u32) bool {
    assert(offset <= context.source.len);

    if (context.view_at(.lambda, offset)) |lambda| {
        assert(lambda.category() == .lambda);

        return false;
    }

    if (context.inside(.parameters, offset)) return true;
    return context.inside(.type, offset);
}

fn passed_as_an_argument(context: *const Context, groups: *Groups, index: u32) bool {
    assert(index < context.tokens.len);

    if (context.front.language == .python) return python_passed_as_an_argument(context, index);

    const tokens = context.tokens;

    if (index > 0) {
        if (scan.word_in(&deferring_words, context.text(tokens[index - 1]))) return true;
    }

    var bound = false;
    var from = index;

    for (groups) |*held| {
        const group = Group.before(tokens, held, from);
        const open = group.open orelse return false;

        if (group.assigns) bound = true;
        if (tokens[open].kind == .block_start) return !bound and opens_a_macro(context, open);
        if (open == 0) return false;

        if (calls(tokens[open - 1])) {
            return !opens_a_parameter_list(context, .{ .index = index, .open = open });
        }

        if (!wraps_a_lambda_argument(context, .{ .index = index, .open = open })) return false;

        from = open;
    }

    return false;
}

fn python_passed_as_an_argument(context: *const Context, index: u32) bool {
    assert(context.front.language == .python);
    assert(index < context.tokens.len);

    const view = context.view_at(.lambda, context.tokens[index].offset) orelse return false;

    assert(view == .python);

    var held = view.python;

    for (0..group_depth_max) |_| {
        const parent = held.parent() orelse return false;

        if (parent.kind() == .parenthesized) {
            held = parent;

            continue;
        }

        if (parent.kind() == .call) {
            const call = parent.as_call() orelse return false;
            const callee = call.callee() orelse return false;
            return callee.index() != held.index();
        }

        if (parent.kind() == .keyword) {
            const keyword = parent.as_keyword() orelse return false;
            if (keyword.name_token() == null) return false;

            const owner = parent.parent() orelse return false;
            return owner.kind() == .call or owner.kind() == .class_def;
        }

        if (parent.kind() == .subscript) {
            const target = parent.child_first() orelse return false;
            return target.index() != held.index();
        }

        if (parent.kind() == .tuple) {
            if (parent.token_first(.paren_open) != null) return false;

            const owner = parent.parent() orelse return false;
            if (owner.kind() != .subscript) return false;

            const target = owner.child_first() orelse return false;
            return target.index() != parent.index();
        }

        return false;
    }

    return false;
}

fn opens_a_macro(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);
    assert(context.tokens[index].kind == .block_start);

    if (!context.conventions.macros_invoke_with_bang) return false;
    return MacroOpeners.opens_a_macro(context.tokens, index);
}

fn wraps_a_lambda_argument(
    context: *const Context,
    options: struct { index: u32, open: u32 },
) bool {
    assert(options.open < options.index);
    assert(options.index < context.tokens.len);

    const tokens = context.tokens;

    if (options.open == 0) return false;
    if (!tokens[options.open].is_punctuation(.paren_open)) return false;
    if (!opens_an_argument(context, options.open - 1)) return false;

    const close = context.pairs.partner_of(options.open) orelse return false;

    assert(close > options.open);

    if (close + 1 >= tokens.len) return false;
    if (!closes_an_argument(tokens[close + 1])) return false;

    const start = context.pairs.modifier_start(context.source, .{
        .index = options.index,
        .skip_count_max = support.modifier_count_max,
    });

    const lambda = context.view_at(.lambda, tokens[start].offset) orelse
        context.view_at(.lambda, tokens[options.index].offset) orelse return false;

    const end = context.lexer_index_from(lambda.span().end());

    assert(start <= options.index);

    if (start != options.open + 1) return false;
    return end == close;
}

fn opens_a_parameter_list(context: *const Context, options: struct { index: u32, open: u32 }) bool {
    assert(options.open < options.index);
    assert(options.index < context.tokens.len);

    const tokens = context.tokens;
    const first = tokens[options.open + 1];
    const lambda = tokens[options.index];

    const parameters = context.view_at(.parameters, tokens[options.open].offset) orelse
        context.view_at(.parameters, first.offset) orelse return false;

    const span = parameters.span();

    assert(span.offset <= first.offset);

    if (span.offset >= lambda.offset) return false;
    return span.contains(lambda.offset);
}

fn opens_an_argument(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    const tokens = context.tokens;
    const token = tokens[index];

    if (token.is_punctuation(.comma)) return true;
    if (token.is_punctuation(.paren_open)) return true;
    if (!token.is_punctuation(.assign)) return false;
    if (context.front.language != .python) return false;
    if (index < 2) return false;
    if (tokens[index - 1].kind != .identifier) return false;

    const before = tokens[index - 2];
    if (before.is_punctuation(.comma)) return true;
    return before.is_punctuation(.paren_open);
}

fn closes_an_argument(token: Token) bool {
    if (token.is_punctuation(.comma)) return true;
    return token.is_punctuation(.paren_close);
}

fn stops_an_argument(token: Token) bool {
    assert(token.length <= std.math.maxInt(u32) - token.offset);

    const stops = switch (token.kind) {
        .newline => true,
        .punctuation => |punctuation| punctuation == .semicolon,
        else => false,
    };

    if (stops) assert(token.kind != .identifier);
    if (stops) assert(!token.opens_a_group_or_block());

    return stops;
}

fn calls(token: Token) bool {
    assert(token.length <= std.math.maxInt(u32) - token.offset);

    const called = switch (token.kind) {
        .identifier => true,
        .keyword => |keyword| keyword == .assert,
        .punctuation => |punctuation| switch (punctuation) {
            .bang, .bracket_close, .greater, .paren_close => true,
            else => false,
        },
        else => false,
    };

    if (called) assert(token.kind != .newline);
    if (called) assert(!token.opens_a_group_or_block());

    return called;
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

fn source_drawn(gpa: std.mem.Allocator, random: std.Random, language: Language) ![]u8 {
    assert(language == .go or language == .rust);

    const go_pieces = [_][]const u8{
        "func() {}", "(func() {})", "f(",   ")",          "[]T{", "}",
        ", ",        "x",           "a = ", "b := ",      "\n",   "[",
        "]",         "go ",         "(",    "g(func() {",
    };

    const rust_pieces = [_][]const u8{
        "|x| x", "(|x| x)", "f(",   ")",        "T { ", "}",
        ", ",    "x",       "a = ", "let b = ", ";\n",  "[",
        "]",     "m! { ",   "(",    "g(|| {",
    };

    const pieces = if (language == .go) &go_pieces else &rust_pieces;
    var source: std.ArrayList(u8) = .empty;
    errdefer source.deinit(gpa);

    const head = if (language == .go) "package p\n\nfunc run() {\n" else "fn run() {\n";

    try source.appendSlice(gpa, head);

    for (0..piece_count) |_| {
        try source.appendSlice(gpa, pieces[random.uintLessThan(u32, pieces.len)]);
    }

    return source.toOwnedSlice(gpa);
}

test "TIGER-1896 a remembered group gives a lambda the answer of a new scan" {
    const gpa = std.testing.allocator;
    var random_source: std.Random.DefaultPrng = .init(1896);
    const random = random_source.random();
    var passed_count: u32 = 0;

    for (0..round_count) |round| {
        const language: Language = if (round % 2 == 0) .go else .rust;
        const source = try source_drawn(gpa, random, language);
        defer gpa.free(source);

        errdefer std.debug.print("{s}\n", .{source});

        var fixture: testing.Fixture = undefined;
        try fixture.init(language, source);
        defer fixture.deinit();

        const context = &fixture.context;
        const count: u32 = @intCast(context.tokens.len);
        var groups: Groups = @splat(null);

        for (0..count * 2) |round_step| {
            const step: u32 = @intCast(round_step);
            const position = if (step < count) step else random.uintLessThan(u32, count);
            if (!context.tokens[position].is_keyword(.lambda)) continue;

            var alone: Groups = @splat(null);
            const passed = passed_as_an_argument(context, &groups, position);

            try std.testing.expectEqual(passed_as_an_argument(context, &alone, position), passed);

            passed_count += @intFromBool(passed);
        }
    }

    try std.testing.expect(passed_count > round_count);
}

test "a closure after a brace argument is still an argument" {
    const source = "fn f() {\n" ++
        "let total = items.fold(Start { value: 0 }, |acc, item| acc + item);\n}\n";

    try testing.expect_quiet(@This(), .rust, source);
}

test "a closure after a turbofish call is still an argument" {
    const source = "fn f() {\n    round_trip::<A, B>(\n        \"NAME\",\n" ++
        "&[],\n        |value| A::from(value),\n    );\n}\n";

    try testing.expect_quiet(@This(), .rust, source);
}

test "a bar pair after an expression is an operator" {
    const source = "fn work(other: bool, bytes: &[u8]) -> bool {\n    let first = self || " ++
        "other;\n    let second = bytes.is_empty()? || other;\n    first && " ++
        "second\n}\n";

    try testing.expect_quiet(@This(), .rust, source);
}

test "a bar that separates alternatives opens no closure" {
    const quiet = [_][]const u8{
        "fn f(v: Option<u32>) -> u32 {\n    match v {\n        | Some(1)\n" ++
            "        | None => 1,\n        _ => 2,\n    }\n}\n",
        "fn f(v: Option<u32>) -> u32 {\n    if let | Some(1) | None = v { 1 } else { 2 }\n}\n",
        "fn f(s: S) {\n    s.extend(quote! {\n        #(#names)|* | #name => set(#name),\n" ++
            "    });\n}\n",
        "macro_rules! one {\n    ($($name:ident $(| $other:ident)*,)*) => { $($name)* };\n}\n",
    };

    for (quiet) |source| {
        try testing.expect_quiet(@This(), .rust, source);
    }

    const bound = "fn f() {\n    run(|held| match held {\n        | 1 | 2 => 3,\n" ++
        "        other => other,\n    });\n    let kept = move |held| held + 1;\n}\n";

    const quoted = "fn f() -> S {\n    quote! { let kept = |held: u32| held + 1; }\n}\n";

    try expect_count(.rust, bound, 1);
    try expect_count(.rust, quoted, 1);
}

test "a closure a macro takes between braces is an argument" {
    const field = "fn f() {\n    test! {\n        name: held,\n" ++
        "        error: |err| err.is_closed(),\n    }\n}\n";

    const stored = "fn f() -> Held {\n    Held {\n" ++
        "        error: |err| err.is_closed(),\n    }\n}\n";

    const bound = "thread_local! {\n    static HELD: Held = |err| err.is_closed();\n}\n";

    try testing.expect_quiet(@This(), .rust, field);
    try expect_count(.rust, stored, 1);
    try expect_count(.rust, bound, 1);
}

test "a bound closure is still reported" {
    try expect_count(.rust, "fn f() {\n    let double = |value: u32| value * 2;\n}\n", 1);
}

test "a go function type in a composite literal is not a lambda" {
    const source = "package main\n\nfunc f() {\n\ttodo := [3]func(){}\n\t_ = todo\n}\n";

    try testing.expect_quiet(@This(), .go, source);
}

test "a go immediately invoked literal is a call target" {
    const source = "package main\n\nvar bits = func() (out [4]byte) {\n\tout[0] = 1\n" ++
        "\treturn\n}()\n";

    try testing.expect_quiet(@This(), .go, source);
}

test "a lambda wrapped in parentheses and invoked in place is quiet" {
    const rust = "fn f() -> Option<u32> {\n    let a = (|| {\n        let b = g()?;\n" ++
        "        Some(b)\n    })();\n    let c = (move || 1)();\n" ++
        "    let d = (|x: u32| x + 1)(2);\n    a\n}\n";

    const javascript = "const a = (function () {\n    return 1;\n})();\n";

    try testing.expect_quiet(@This(), .rust, rust);
    try testing.expect_quiet(@This(), .javascript, javascript);
    try testing.expect_quiet(@This(), .python, "value = (lambda: 1)()\n");
}

test "a lambda wrapped in parentheses but not invoked is reported" {
    try expect_count(.rust, "fn f() {\n    let a = (|| 1);\n    let b = (move || 2);\n}\n", 2);
    try expect_count(.python, "value = (lambda: 1)\n", 1);
}

test "a lambda wrapped in parentheses and passed to a call is an argument" {
    const python = "def run(self, callee):\n    return self.apply(\n        callee,\n" ++
        "        (lambda args, sig: hook(args, sig)),\n    )\n";

    const rust = "fn f() {\n    run(1, (move |x: u32| x + 1));\n}\n";
    const chained = "fn f() {\n    run((|x: u32| x + 1).pipe(other));\n}\n";

    try testing.expect_quiet(@This(), .python, python);
    try testing.expect_quiet(@This(), .rust, rust);
    try expect_count(.python, "register((lambda: 1, 2))\n", 1);
    try expect_count(.rust, chained, 1);
    try expect_count(.javascript, "custom(fn ?? (() => true), params);\n", 1);
}

test "a stored arrow function is reported" {
    const source = "const step = (v) => v + 1;\nelement.onclick = () => {};\nconst table = { " ++
        "key: (v) => v };\nconst bare = v => v + 1;\nexport const handler = " ++
        "async (event) => event;\n";

    try expect_count(.javascript, source, 5);
}

test "an arrow passed straight to a call is quiet" {
    const source = "items.map((v) => v * 2);\n(() => {\n    run();\n})();\nsetTimeout(() => " ++
        "run(), 0);\npromise.then(v => v).catch((e) => e);\n";

    try testing.expect_quiet(@This(), .javascript, source);
}

test "an arrow inside a type is quiet" {
    const source = "type Step = (value: number) => number;\n\ninterface Runner {\n    run: " ++
        "(value: number) => void;\n}\n";

    try testing.expect_quiet(@This(), .typescript, source);
}

test "an odin procedure bound by a variable is reported" {
    const source = "package main\n\nrun :: proc() {\n    step := proc(v: int) -> int { return " ++
        "v + 1 }\n    other := proc(v: int) -> int {\n        return v + 2\n    " ++
        "}\n    call(proc(v: int) -> int { return v })\n}\n";

    try expect_count(.odin, source, 2);
}

test "a lambda is reported" {
    try expect_count(.python, "value = lambda x: x + 1\n", 1);
}

test "a lambda anchors past its move" {
    const source = "fn f() {\n    let worker = move || {\n        let _ = 1;\n    };\n" ++
        "let _ = worker;\n}\n";

    try testing.expect_anchors(@This(), .rust, source, &.{.{ 2, 18 }});
}

test "a lambda stored as a parameter default is reported" {
    const python = "def h(default=lambda: 1):\n    return default\n\n\n" ++
        "def k(key=(lambda x: x)):\n    return key\n\n\n" ++
        "def g(items, key=sorted(xs, key=lambda x: x)):\n    return items\n";

    const javascript = "function f(cb = () => 1) {\n    return cb;\n}\n";

    try testing.expect_anchors(@This(), .python, python, &.{ .{ 1, 15 }, .{ 5, 12 } });
    try expect_count(.javascript, javascript, 1);
}

test "a parenthesised lambda given as a keyword argument is an argument" {
    const source = "sorted(items, key=(lambda x: x))\nsorted(items, key=lambda x: x)\n" ++
        "iter((lambda: 1), None)\nrun(first, key=(lambda: 1), other=2)\n";

    try testing.expect_quiet(@This(), .python, source);
    try expect_count(.python, "value = key=(lambda: 1)\n", 1);
}

test "a lambda inside a format string field is reported" {
    const source = "value = f\"{(lambda: 1)}\"\nother = f\"{(lambda: 1)()} lambda: 1\"\n";

    try testing.expect_anchors(@This(), .python, source, &.{.{ 1, 13 }});
}

test "a lambda inside a template substitution is reported" {
    const source = "const shown = `${(value) => value}`;\n" ++
        "const called = `${((value) => value)(1)} (value) => value`;\n";

    try testing.expect_anchors(@This(), .javascript, source, &.{.{ 1, 18 }});
}

test "a python lambda stored or returned inside an argument is reported" {
    const conditional = "use(key=default if default else lambda row: row.pk)\n";
    const conditional_grouped = "use(key=default if default else (lambda row: row.pk))\n";
    const returned = "use(lambda a: lambda b: a + b)\n";
    const returned_grouped = "use(lambda a: (lambda b: a + b))\n";
    const walrus = "use(key := lambda row: row.pk)\n";
    const walrus_grouped = "use(key := (lambda row: row.pk))\n";
    const defaulted = "use(lambda row, key=lambda held: held.pk: key(row))\n";
    const defaulted_grouped = "use(lambda row, key=(lambda held: held.pk): key(row))\n";
    const operand = "use(default or lambda row: row.pk)\n";

    const direct = "use((lambda row: row.pk))\n" ++
        "use(((lambda row: row.pk)))\n" ++
        "use(key=((lambda row: row.pk)))\n";

    try testing.expect_anchors(@This(), .python, conditional, &.{.{ 1, 33 }});
    try testing.expect_anchors(@This(), .python, conditional_grouped, &.{.{ 1, 34 }});
    try testing.expect_anchors(@This(), .python, returned, &.{.{ 1, 15 }});
    try testing.expect_anchors(@This(), .python, returned_grouped, &.{.{ 1, 16 }});
    try testing.expect_anchors(@This(), .python, walrus, &.{.{ 1, 12 }});
    try testing.expect_anchors(@This(), .python, walrus_grouped, &.{.{ 1, 13 }});
    try testing.expect_anchors(@This(), .python, defaulted, &.{.{ 1, 21 }});
    try testing.expect_anchors(@This(), .python, defaulted_grouped, &.{.{ 1, 22 }});
    try testing.expect_anchors(@This(), .python, operand, &.{.{ 1, 16 }});
    try testing.expect_quiet(@This(), .python, direct);
}

test "a python lambda given to a class header or subscript is an argument" {
    const quiet = [_][]const u8{
        "class Order(Base, key=lambda row: row.pk):\n    pass\n",
        "class Order(Base, key=(lambda row: row.pk)):\n    pass\n",
        "selected = frame.loc[lambda row: row.ready]\n",
        "selected = frame.loc[(lambda row: row.ready)]\n",
        "selected = frame.loc[lambda row: row.ready, \"name\"]\n",
        "selected = frame.loc[(lambda row: row.ready), \"name\"]\n",
        "selected = frame.loc[:, lambda row: row.ready]\n",
    };

    const reported = [_][]const u8{
        "class Order(lambda row: row.pk):\n    pass\n",
        "class Order(Base, key=default or lambda row: row.pk):\n    pass\n",
        "value = (lambda row: row.ready)[0]\n",
        "selected = frame.loc[(lambda row: row.ready, \"name\")]\n",
        "selected = frame.loc[default or lambda row: row.ready]\n",
        "items = [lambda row: row.ready]\n",
    };

    for (quiet) |source| try testing.expect_quiet(@This(), .python, source);
    for (reported) |source| try expect_count(.python, source, 1);
}

test "a javascript member, enum, export alias, or commented declaration named function is quiet" {
    const member_and_alias = "class C { function() { return 1; } }\n" ++
        "enum E { function = 1 }\n" ++
        "export { g as function };\n" ++
        "declare function /* c */ h(a: number): void;\n";

    const commented_declaration = "function /* c */ k() {}\n";

    try testing.expect_quiet(@This(), .typescript, member_and_alias);
    try testing.expect_quiet(@This(), .javascript, commented_declaration);
}

test "a typescript arrow with return type, type parameters, or comment before arrow reports" {
    const source = "const a = (x): number => x;\n" ++
        "const b = <T,>(x: T) => x;\n" ++
        "const c = (x) /* c */ => x;\n" ++
        "const d = async (x): Promise<void> => {};\n" ++
        "const e = type => 1;\n" ++
        "const f = (): () => void => (): void => null;\n";

    const js_contextual = "const f = of => 1;\nconst g = async => 1;\n";

    try testing.expect_anchors(
        @This(),
        .typescript,
        source,
        &.{ .{ 1, 11 }, .{ 2, 11 }, .{ 3, 11 }, .{ 4, 11 }, .{ 5, 11 }, .{ 6, 11 }, .{ 6, 29 } },
    );
    try testing.expect_anchors(@This(), .javascript, js_contextual, &.{ .{ 1, 11 }, .{ 2, 11 } });
}

test "a javascript call through super, optional chain, template, import, or new this is quiet" {
    const js_quiet = "class B extends A {\n    constructor() {\n" ++
        "        super(() => 1);\n    }\n}\n" ++
        "run?.(() => 1);\n" ++
        "each`t`(\"n\", () => 1);\n" ++
        "!function (g, f) {}(this, function () {});\n" ++
        "async(() => 1);\n" ++
        "import(() => 1);\n" ++
        "(class {})(() => 1);\n";

    const js_reported = "!(() => 3);\n";
    const ts_quiet = "class C {\n    static make() {\n        return new this(() => 1);\n" ++
        "    }\n}\n";

    const ts_reported = "const done = <DoneFn>(() => resolve(null));\n";

    try testing.expect_quiet(@This(), .javascript, js_quiet);
    try expect_count(.javascript, js_reported, 1);
    try testing.expect_quiet(@This(), .typescript, ts_quiet);
    try expect_count(.typescript, ts_reported, 1);
}

test "a javascript function expression matches arrow behavior in parens and defaults" {
    const quiet = "run(x, (function () {}));\nrun(x, (() => 1));\n";
    const defaults = "function f(cb = function () {}) {}\nfunction g(cb = () => 1) {}\n";

    try testing.expect_quiet(@This(), .javascript, quiet);
    try testing.expect_anchors(@This(), .javascript, defaults, &.{ .{ 1, 17 }, .{ 2, 17 } });
}

test "a javascript lambda nested inside a call argument is reported" {
    const source = "run(() => () => 1);\n" ++
        "run(c ? () => 1 : () => 2);\n" ++
        "run(a && function () {});\n" ++
        "run(function () {}.bind(this));\n";

    try expect_count(.javascript, source, 5);
}

test "a javascript parenthesised lambda with comments inside parens stays exempt" {
    const source = "( /* c */ function () {})();\n" ++
        "run(/* c */ (() => 1));\n" ++
        "run(/** @type {Fn} */ (() => x));\n";

    try testing.expect_quiet(@This(), .javascript, source);
}

test "a javascript function expression anchors at its function keyword" {
    const source = "const a = async function () {};\n" ++
        "class A extends function () {} {}\n" ++
        "function* g() {\n    yield async function () {};\n}\n" ++
        "export default function () {}\n";

    try testing.expect_anchors(
        @This(),
        .javascript,
        source,
        &.{ .{ 1, 17 }, .{ 2, 17 }, .{ 4, 17 }, .{ 6, 16 } },
    );
}

test "a javascript tagged template, cast argument, and new function follow contract" {
    const js_quiet = "const s = css`color: ${(p) => p.color};`;\n" ++
        "new function () {};\n" ++
        "new (function () {});\n" ++
        "new function () {}();\n" ++
        "const v = new function () {}();\n";

    const js_reported = "const s = css`color: ${a || ((p) => p.color)};`;\n" ++
        "const u = `${(p) => p.color}`;\n";

    const ts_quiet = "run((() => 1) as any);\n" ++
        "run(<any>(() => 1));\n" ++
        "run((() => 1) as unknown as Fn);\n" ++
        "run((() => 1) satisfies Fn);\n";

    const ts_reported = "const f = (() => 1) as any;\nconst g = <any>(() => 1);\n";

    try testing.expect_quiet(@This(), .javascript, js_quiet);
    try expect_count(.javascript, js_reported, 2);
    try testing.expect_quiet(@This(), .typescript, ts_quiet);
    try expect_count(.typescript, ts_reported, 2);
}

test "an odin procedure behind a directive is reported and a constant procedure is not" {
    const source =
        \\package p
        \\
        \\import "core:fmt"
        \\
        \\first, second :: proc() {
        \\    fmt.println(1)
        \\}, proc() {
        \\    fmt.println(2)
        \\}
        \\
        \\typed : proc() : proc() {
        \\    fmt.println(3)
        \\}
        \\
        \\outer :: proc() {
        \\    inlined := #force_inline proc(v: int) -> int {
        \\        return v
        \\    }
        \\
        \\    kept := #force_no_inline proc(v: int) -> int {
        \\        return v
        \\    }
        \\
        \\    named :: #force_inline proc(v: int) -> int {
        \\        return v
        \\    }
        \\
        \\    run(#force_inline proc(v: int) -> int {return v})
        \\    fmt.println(inlined(1), kept(1), named(1))
        \\}
        \\
        \\run :: proc(f: proc(int) -> int) {}
        \\
    ;

    try testing.expect_anchors(@This(), .odin, source, &.{
        .{ 16, 30 },
        .{ 20, 30 },
    });
}
