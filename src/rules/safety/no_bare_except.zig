const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const languages = @import("../../linter.zig").languages;
const safety = @import("../safety.zig");
const testing = @import("../testing.zig");
const Context = @import("../context.zig");
const Language = scylla.Language;
const PythonSemantic = scylla.python.Semantic;
const PythonView = scylla.python.View;
const Rule = scylla.Rule;
const Sink = scylla.rule.Sink;
const Span = scylla.Span;
const Token = scylla.Token;

const BroadMatch = enum {
    aliased,
    direct,
    none,
};

const Clause = struct {
    end: u32,
    start: u32,
};

const EscapeFrame = struct {
    loop_depth: u32,
    try_depth: u32,
    view: PythonView,
};

pub const rule: Rule = .{
    .citations = &.{
        .{
            .standard = "TigerStyle",
            .text = "\"All errors must be handled. An analysis of production failures in " ++
                "distributed data-intensive systems found that the majority of catastrophic " ++
                "failures could have been prevented by simple testing of error handling code.\"",
        },
    },
    .code = "TS009",
    .default_on = true,
    .description = "An except clause names the errors it handles, so an unrelated failure is " ++
        "not swallowed with them.",
    .explanation = "",
    .fix_title = "",
    .fixable = .sometimes,
    .group = .stable,
    .name = "no-bare-except",
    .severity = .warning,
    .summary = "A handler must name the exceptions it catches",
    .url = "",
};

const base_exception_names = [_][]const u8{"BaseException"};
const binding_word = "as";
const paren_peel_max: u32 = 32;
const reraise_depth_max: u32 = 64;
const reraise_steps_max: u32 = 256;
const suppress_name = "suppress";

pub fn run(context: *const Context, sink: *Sink) void {
    const tokens = context.tokens;

    assert(tokens.len <= std.math.maxInt(u32));

    for (tokens, 0..) |token, position| {
        const index: u32 = @intCast(position);

        if (!token.is_keyword(.except)) continue;
        if (index + 1 >= tokens.len) continue;

        const next = tokens[index + 1];
        const clause = clause_of(context, index);
        const broad = broadens(context, clause);

        assert(next.offset >= token.end());

        if (broad == .none) {
            if (!bare(context, next)) continue;
        }

        if (!safety.follows_a_statement_break(context, index)) continue;

        if (context.front.language == .python) {
            if (broad != .none) {
                if (reraises_at(context, token.offset)) continue;
            }
        }

        switch (broad) {
            .aliased => {
                sink.report(token.span(), "the handler catches every error");

                continue;
            },
            .direct => {
                sink.fix_begin("Narrow `BaseException` to `Exception`", .unsafe, null);
                narrowed(context, sink, clause);
            },
            .none => {
                const after: Span = .{ .offset = token.end(), .length = 0 };

                sink.fix_begin("Add `Exception` to bare except", .unsafe, null);
                sink.fix_edit(after, " Exception");
            },
        }

        sink.report_fixed(token.span(), "the handler catches every error");
    }
}

fn bare(context: *const Context, next: Token) bool {
    assert(next.end() <= context.source.len);

    if (next.kind == .block_start) return true;
    if (!context.conventions.handlers_end_with_colon) return false;

    const colon = next.is_punctuation(.colon);

    if (colon) assert(next.kind == .punctuation);

    return colon;
}

fn broadens(context: *const Context, clause: Clause) BroadMatch {
    assert(clause.start <= clause.end);
    assert(clause.end <= context.tokens.len);

    var result: BroadMatch = .none;

    for (clause.start..clause.end) |position| {
        switch (names_base_exception(context, clause, @intCast(position))) {
            .alias => return .aliased,
            .direct => result = .direct,
            .none => {},
        }
    }

    return result;
}

fn clause_of(context: *const Context, keyword: u32) Clause {
    assert(keyword < context.tokens.len);
    assert(context.tokens[keyword].is_keyword(.except));

    const tokens = context.tokens;
    const starred = keyword + 1 < tokens.len and tokens[keyword + 1].is_punctuation(.star);
    const start = if (starred) keyword + 2 else keyword + 1;
    const empty: Clause = .{ .end = start, .start = start };

    if (start >= tokens.len) return empty;

    var depth: u32 = 0;

    for (tokens[start..], start..) |token, position| {
        const offset: u32 = @intCast(position);

        if (token.opens_a_group()) depth += 1;
        if (token.closes_a_group()) depth -|= 1;
        if (depth > 0) continue;
        if (token.is_punctuation(.colon)) return .{ .end = offset, .start = start };
        if (binds_a_name(context, token)) return .{ .end = offset, .start = start };
        if (ends_a_header(context, token)) return empty;
    }

    return empty;
}

fn binds_a_name(context: *const Context, token: Token) bool {
    assert(token.end() <= context.source.len);

    if (!token.is_keyword(.other)) return false;

    const word = context.text(token);

    assert(word.len > 0);

    return std.mem.eql(u8, word, binding_word);
}

fn ends_a_header(context: *const Context, token: Token) bool {
    assert(token.end() <= context.source.len);

    const ends = switch (token.kind) {
        .block_end, .block_start, .newline => true,
        .punctuation => |punctuation| punctuation == .semicolon,
        .comment, .identifier, .keyword, .number, .string => false,
    };

    if (ends) assert(token.kind != .identifier);
    if (ends) assert(token.kind != .keyword);

    return ends;
}

fn names_base_exception(
    context: *const Context,
    clause: Clause,
    offset: u32,
) safety.PythonExceptionMatch {
    assert(clause.start <= offset);
    assert(offset < clause.end);

    return safety.python_clause_token_matches(
        context,
        .{ .end = clause.end, .start = clause.start },
        offset,
        &base_exception_names,
    );
}

fn narrowed(context: *const Context, sink: *Sink, clause: Clause) void {
    assert(clause.start < clause.end);
    assert(clause.end <= context.tokens.len);

    for (clause.start..clause.end) |position| {
        const offset: u32 = @intCast(position);

        if (names_base_exception(context, clause, offset) != .direct) continue;

        sink.fix_edit(context.tokens[offset].span(), "Exception");
    }
}

fn reraises_at(context: *const Context, offset: u32) bool {
    assert(context.front.language == .python);
    assert(offset < context.source.len);

    const handler = context.view_at(.except, offset) orelse return false;
    const body = handler.python.child_first_of(.block) orelse return false;
    const bound = handler_bound_name(context, &.{ .body = body, .handler = handler.python });

    return block_always_reraises(context, body, bound);
}

fn handler_bound_name(
    context: *const Context,
    options: *const struct { body: PythonView, handler: PythonView },
) ?[]const u8 {
    assert(context.front.language == .python);
    assert(options.handler.kind() == .except_handler);
    assert(options.body.kind() == .block);

    const semantic = switch (context.front.bindings()) {
        .python => |held| held,
        else => return null,
    };

    const target = find_handler_binding(semantic, options.handler.index()) orelse return null;
    const binding = semantic.at(target);
    const name = binding.name.text(context.source);
    const body_span = options.body.span();
    var scoped = semantic.bindings_of(binding.scope);

    for (0..semantic.count() + 1) |_| {
        const index = scoped.next() orelse break;
        if (index == target) continue;

        const other = semantic.at(index);
        if (!other.kind.answers()) continue;
        if (!body_span.contains(other.name.offset)) continue;
        if (other.kind == .import_star) return null;
        if (std.mem.eql(u8, other.name.text(context.source), name)) return null;
    }

    if (handler_body_mutates_binding(context, semantic, &.{
        .body = body_span,
        .name = name,
        .scope = binding.scope,
    })) {
        return null;
    }

    return name;
}

fn handler_body_mutates_binding(
    context: *const Context,
    semantic: *const PythonSemantic,
    options: *const struct { body: Span, name: []const u8, scope: u32 },
) bool {
    assert(context.front.language == .python);
    assert(options.name.len > 0);
    assert(options.scope < semantic.scope_count());

    for (semantic.reference_slice()) |reference| {
        if (!options.body.contains(reference.name.offset)) continue;
        if (reference.context == .load) continue;
        if (!std.mem.eql(u8, reference.name.text(context.source), options.name)) continue;

        if (reference.scope == options.scope) return true;

        switch (reference.resolution) {
            .bound => |bound| if (semantic.at(bound).scope == options.scope) return true,
            else => {},
        }
    }

    return false;
}

fn find_handler_binding(semantic: *const PythonSemantic, handler_node: u32) ?u32 {
    assert(semantic.count() == semantic.binding_slice().len);
    assert(handler_node < std.math.maxInt(u32));

    for (semantic.binding_slice(), 0..) |binding, position| {
        if (binding.kind != .except_variable) continue;

        if (binding.node == handler_node) {
            const found: u32 = @intCast(position);

            assert(found < semantic.count());

            return found;
        }
    }

    return null;
}

fn raise_reraises(context: *const Context, statement: PythonView, bound: ?[]const u8) bool {
    assert(context.front.language == .python);
    assert(statement.kind() == .raise);
    assert(bound == null or bound.?.len > 0);

    const first = statement.child_first() orelse return true;
    const name = bound orelse return false;
    if (statement.token_first(.from_keyword) != null) return false;
    if (first.sibling_next() != null) return false;

    var inner = first;

    for (0..paren_peel_max) |_| {
        if (inner.kind() != .parenthesized) break;

        inner = inner.child_first() orelse return false;
    }

    if (inner.kind() != .name_node) return false;
    return std.mem.eql(u8, inner.text(context.source), name);
}

fn block_always_reraises(context: *const Context, root: PythonView, bound: ?[]const u8) bool {
    assert(context.front.language == .python);
    assert(root.kind() == .block);
    assert(bound == null or bound.?.len > 0);

    var pending: [reraise_depth_max]PythonView = undefined;
    var count: u32 = 1;

    pending[0] = root;

    for (0..reraise_steps_max) |_| {
        if (count == 0) return true;

        count -= 1;

        const current = pending[count];

        switch (current.kind()) {
            .block => {
                if (!block_step(context, current, bound, &pending, &count)) return false;
            },
            .@"if" => {
                if (!if_step(current, &pending, &count)) return false;
            },
            .match => {
                if (!match_step(current, &pending, &count)) return false;
            },
            .async_with, .with => {
                if (with_suppresses(context, current)) return false;

                const body = current.child_first_of(.block) orelse return false;
                if (!push_pending(&pending, &count, body)) return false;
            },
            .@"try", .try_star => {
                if (!try_step(context, current, bound, &pending, &count)) return false;
            },
            else => return false,
        }
    }

    return false;
}

fn block_step(
    context: *const Context,
    block: PythonView,
    bound: ?[]const u8,
    pending: *[reraise_depth_max]PythonView,
    count: *u32,
) bool {
    assert(block.kind() == .block);
    assert(count.* <= reraise_depth_max);
    assert(bound == null or bound.?.len > 0);

    var statements = block.children();

    for (0..block.node_count()) |_| {
        const statement = statements.next() orelse return false;

        switch (statement.kind()) {
            .raise => return raise_reraises(context, statement, bound),
            .@"break", .@"continue", .@"return" => return false,
            else => {
                if (statements.current == null) return push_pending(pending, count, statement);
                if (escapes_without_reraise(context, statement, bound)) return false;
            },
        }
    }

    return false;
}

fn if_step(
    branch: PythonView,
    pending: *[reraise_depth_max]PythonView,
    count: *u32,
) bool {
    assert(branch.kind() == .@"if");
    assert(count.* <= reraise_depth_max);

    const body = branch.child_first_of(.block) orelse return false;
    const alternate = branch.child_first_of(.else_clause) orelse return false;
    const else_body = alternate.child_first() orelse return false;

    if (!push_pending(pending, count, body)) return false;
    return push_pending(pending, count, else_body);
}

fn match_step(
    statement: PythonView,
    pending: *[reraise_depth_max]PythonView,
    count: *u32,
) bool {
    assert(statement.kind() == .match);
    assert(count.* <= reraise_depth_max);

    var cases = statement.children_of(.match_case);
    var exhaustive = false;

    for (0..cases.remaining) |_| {
        const arm = cases.next() orelse break;
        const body = arm.child_first_of(.block) orelse return false;
        if (!push_pending(pending, count, body)) return false;

        if (match_case_irrefutable(arm)) {
            exhaustive = true;

            break;
        }
    }

    return exhaustive;
}

fn match_case_irrefutable(arm: PythonView) bool {
    assert(arm.kind() == .match_case);
    assert(arm.node < arm.node_count());

    if (arm.token_first(.if_keyword) != null) return false;

    const pattern = arm.child_first() orelse return false;
    if (pattern.kind() == .block) return false;

    return pattern_irrefutable(pattern);
}

fn pattern_irrefutable(root: PythonView) bool {
    assert(root.node < root.node_count());
    assert(root.kind().is_node());

    var stack: [reraise_depth_max]PythonView = undefined;
    var count: u32 = 1;

    stack[0] = root;

    for (0..reraise_steps_max) |_| {
        if (count == 0) return false;

        count -= 1;

        const current = stack[count];

        switch (current.kind()) {
            .match_as => {
                const subpattern = current.child_first() orelse return true;
                if (!push_pending(&stack, &count, subpattern)) return false;
            },
            .match_or => {
                var alternatives = current.children();

                for (0..current.node_count()) |_| {
                    const alternative = alternatives.next() orelse break;
                    if (!push_pending(&stack, &count, alternative)) return false;
                }
            },
            else => {},
        }
    }

    return false;
}

fn try_step(
    context: *const Context,
    statement: PythonView,
    bound: ?[]const u8,
    pending: *[reraise_depth_max]PythonView,
    count: *u32,
) bool {
    assert(statement.kind() == .@"try" or statement.kind() == .try_star);
    assert(count.* <= reraise_depth_max);
    assert(bound == null or bound.?.len > 0);

    if (statement.child_first_of(.finally_clause)) |clause| {
        const finally_block = clause.child_first_of(.block) orelse return false;
        if (block_directly_reraises(context, finally_block, bound)) return true;
        if (escapes_without_reraise(context, finally_block, bound)) return false;
    }

    const body = statement.child_first_of(.block) orelse return false;

    if (statement.child_first_of(.else_clause)) |alternate| {
        if (escapes_without_reraise(context, body, bound)) return false;

        const else_block = alternate.child_first_of(.block) orelse return false;
        if (!push_pending(pending, count, else_block)) return false;
    } else {
        if (!push_pending(pending, count, body)) return false;
    }

    var handlers = statement.children_of(.except_handler);

    for (0..handlers.remaining) |_| {
        const handler = handlers.next() orelse break;
        const handler_block = handler.child_first_of(.block) orelse return false;
        if (!push_pending(pending, count, handler_block)) return false;
    }

    return true;
}

fn block_directly_reraises(
    context: *const Context,
    block: PythonView,
    bound: ?[]const u8,
) bool {
    assert(block.kind() == .block);
    assert(block.node < block.node_count());
    assert(bound == null or bound.?.len > 0);

    var statements = block.children();

    for (0..block.node_count()) |_| {
        const statement = statements.next() orelse return false;

        switch (statement.kind()) {
            .raise => return raise_reraises(context, statement, bound),
            .@"break", .@"continue", .@"return" => return false,
            else => if (escapes_without_reraise(context, statement, bound)) return false,
        }
    }

    return false;
}

fn push_pending(
    pending: *[reraise_depth_max]PythonView,
    count: *u32,
    view: PythonView,
) bool {
    assert(count.* <= reraise_depth_max);
    assert(view.node < view.node_count());

    if (count.* == reraise_depth_max) return false;

    pending[count.*] = view;
    count.* += 1;

    return true;
}

fn with_suppresses(context: *const Context, statement: PythonView) bool {
    assert(statement.kind() == .with or statement.kind() == .async_with);
    assert(context.front.language == .python);

    var items = statement.children_of(.with_item);

    for (0..items.remaining) |_| {
        const item = items.next() orelse break;

        for (context.tokens_in(item.span())) |token| {
            if (token.kind != .identifier) continue;
            if (std.mem.eql(u8, context.text(token), suppress_name)) return true;
        }
    }

    return false;
}

fn escapes_without_reraise(
    context: *const Context,
    root: PythonView,
    bound: ?[]const u8,
) bool {
    assert(root.node < root.node_count());
    assert(root.kind().is_node());
    assert(bound == null or bound.?.len > 0);

    var stack: [reraise_depth_max]EscapeFrame = undefined;
    var count: u32 = 1;

    stack[0] = .{ .loop_depth = 0, .try_depth = 0, .view = root };

    for (0..reraise_steps_max) |_| {
        if (count == 0) return false;

        count -= 1;

        const entry = stack[count];

        switch (entry.view.kind()) {
            .async_function_def, .class_def, .function_def, .lambda => continue,
            .@"return" => return true,
            .@"break", .@"continue" => if (entry.loop_depth == 0) return true,
            .raise => {
                if (entry.try_depth != 0) continue;
                if (!raise_reraises(context, entry.view, bound)) return true;
            },
            .async_for, .@"for", .@"while" => {
                if (!push_loop_children(&stack, &count, entry)) return true;
            },
            .@"try", .try_star => {
                if (!push_try_children(&stack, &count, entry)) return true;
            },
            .async_with,
            .block,
            .else_clause,
            .except_handler,
            .finally_clause,
            .@"if",
            .match,
            .match_case,
            .with,
            => {
                if (!push_plain_children(&stack, &count, entry)) return true;
            },
            else => {},
        }
    }

    return true;
}

fn push_loop_children(
    stack: *[reraise_depth_max]EscapeFrame,
    count: *u32,
    entry: EscapeFrame,
) bool {
    assert(count.* <= reraise_depth_max);
    assert(entry.view.node < entry.view.node_count());

    if (entry.view.child_first_of(.block)) |body| {
        if (count.* == reraise_depth_max) return false;

        stack[count.*] = .{
            .loop_depth = entry.loop_depth + 1,
            .try_depth = entry.try_depth,
            .view = body,
        };

        count.* += 1;
    }

    if (entry.view.child_first_of(.else_clause)) |alternate| {
        if (count.* == reraise_depth_max) return false;

        stack[count.*] = .{
            .loop_depth = entry.loop_depth,
            .try_depth = entry.try_depth,
            .view = alternate,
        };

        count.* += 1;
    }

    return true;
}

fn push_try_children(
    stack: *[reraise_depth_max]EscapeFrame,
    count: *u32,
    entry: EscapeFrame,
) bool {
    assert(count.* <= reraise_depth_max);
    assert(entry.view.node < entry.view.node_count());

    const catches = entry.view.child_first_of(.except_handler) != null;
    var children = entry.view.children();

    for (0..entry.view.node_count()) |_| {
        const child = children.next() orelse break;

        const depth = depth: {
            if (!catches) break :depth entry.try_depth;
            if (child.kind() != .block) break :depth entry.try_depth;

            break :depth entry.try_depth + 1;
        };

        if (count.* == reraise_depth_max) return false;

        stack[count.*] = .{ .loop_depth = entry.loop_depth, .try_depth = depth, .view = child };
        count.* += 1;
    }

    return true;
}

fn push_plain_children(
    stack: *[reraise_depth_max]EscapeFrame,
    count: *u32,
    entry: EscapeFrame,
) bool {
    assert(count.* <= reraise_depth_max);
    assert(entry.view.node < entry.view.node_count());

    var children = entry.view.children();

    for (0..entry.view.node_count()) |_| {
        const child = children.next() orelse break;

        switch (child.kind()) {
            .async_for,
            .async_with,
            .block,
            .@"break",
            .@"continue",
            .else_clause,
            .except_handler,
            .finally_clause,
            .@"for",
            .@"if",
            .match,
            .match_case,
            .raise,
            .@"return",
            .@"try",
            .try_star,
            .@"while",
            .with,
            => {
                if (count.* == reraise_depth_max) return false;

                stack[count.*] = .{
                    .loop_depth = entry.loop_depth,
                    .try_depth = entry.try_depth,
                    .view = child,
                };

                count.* += 1;
            },
            else => {},
        }
    }

    return true;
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

test "a bare except is reported" {
    try expect_count(.python, "def f():\n    try:\n        work()\n    except:\n        pass\n", 1);
}

test "a named except is quiet" {
    const source = "def f():\n    try:\n        work()\n    except ValueError:\n        raise\n";

    try testing.expect_quiet(@This(), .python, source);
}

test "a catch property key is not a handler" {
    try testing.expect_quiet(@This(), .javascript, "const handlers = {\n    catch: recover,\n};\n");
}

test "a catch property key behind a brace is not a handler" {
    const source = "const handlers = {\n    catch: recover,\n    then: run,\n};\n";

    try testing.expect_quiet(@This(), .typescript, source);
}

test "a javascript handler without a binding is still reported" {
    const source = "function run() {\n    try {\n        work();\n    } catch {\n        " ++
        "recover();\n    }\n}\n";

    try expect_count(.javascript, source, 1);
}

test "a python bare handler is still reported" {
    const source = "def load(path):\n    try:\n        return open(path)\n    " ++
        "except:\n        return None\n";

    try expect_count(.python, source, 1);
}

test "a base exception handler is reported" {
    try expect_count(.python, "try:\n    work()\nexcept BaseException:\n    recover()\n", 1);
}

test "a bare except gains an exception type" {
    try testing.expect_fixed(
        @This(),
        .python,
        &.{
            .expected = "try:\n    work()\nexcept Exception:\n    pass\n",
            .source = "try:\n    work()\nexcept:\n    pass\n",
        },
        .unsafe,
    );
}

test "a base exception handler narrows to exception" {
    try testing.expect_fixed(
        @This(),
        .python,
        &.{
            .expected = "try:\n    work()\nexcept Exception:\n    recover()\n",
            .source = "try:\n    work()\nexcept BaseException:\n    recover()\n",
        },
        .unsafe,
    );
}

test "a base exception in a tuple, a path, or an exception group is reported" {
    const source = "try:\n    work()\nexcept (BaseException, ValueError):\n    recover()\n\n" ++
        "try:\n    work()\nexcept (BaseException):\n    recover()\n\ntry:\n    work()\n" ++
        "except builtins.BaseException:\n    recover()\n\ntry:\n    work()\n" ++
        "except* BaseException:\n    recover()\n\ntry:\n    work()\n" ++
        "except BaseException, ValueError:\n    recover()\n";

    try expect_count(.python, source, 5);
}

test "a base exception passed to a call, indexed, or from another module is quiet" {
    const source = "try:\n    work()\nexcept errors_of(BaseException):\n    recover()\n" ++
        "except errors[BaseException]:\n    recover()\nexcept module.BaseException:\n" ++
        "    recover()\nexcept ValueError as BaseException:\n    recover()\n";

    try testing.expect_quiet(@This(), .python, source);
}

test "each base exception a handler names narrows to exception" {
    try testing.expect_fixed(
        @This(),
        .python,
        &.{
            .expected = "try:\n    work()\n" ++
                "except* (Exception, builtins.Exception) as error:\n    recover()\n",
            .source = "try:\n    work()\n" ++
                "except* (BaseException, builtins.BaseException) as error:\n    recover()\n",
        },
        .unsafe,
    );
}

test "a BaseException cleanup handler that ends in a bare raise on every path is quiet" {
    const source = "def save(database, flag):\n    try:\n        database.commit()\n" ++
        "    except BaseException:\n        database.rollback()\n        raise\n\n" ++
        "    try:\n        database.commit()\n    except BaseException:\n" ++
        "        if flag:\n            database.rollback()\n            raise\n        else:\n" ++
        "            database.close()\n            raise\n";

    try testing.expect_quiet(@This(), .python, source);
}

test "a bare except ending in raise is still reported" {
    const source = "def save(database):\n    try:\n        database.commit()\n" ++
        "    except:\n        database.rollback()\n        raise\n\n" ++
        "    try:\n        database.commit()\n    except:\n        raise\n";

    try expect_count(.python, source, 2);
}

test "a handler that can leave without a bare raise is reported" {
    const source = "def save(database, flag):\n    try:\n        database.commit()\n" ++
        "    except BaseException:\n        if flag:\n            return None\n        raise\n\n" ++
        "    try:\n        database.commit()\n    except BaseException:\n        if flag:\n" ++
        "            raise\n\n    try:\n        database.commit()\n    except BaseException:\n" ++
        "        database.rollback()\n        raise RuntimeError(\"failed\")\n";

    try expect_count(.python, source, 3);
}

test "a cleanup handler that raises its bound exception without rebinding is quiet" {
    const source = "def fetch(response, flag):\n    try:\n        return response.read()\n" ++
        "    except BaseException as exc:\n        response.close()\n        raise exc\n\n" ++
        "    try:\n        return response.read()\n    except BaseException as exc:\n" ++
        "        if flag:\n            raise exc\n        response.close()\n" ++
        "        raise (exc)\n\n    try:\n        return response.read()\n" ++
        "    except BaseException as exc:\n        def helper():\n            exc = 1\n" ++
        "            return exc\n        helper()\n        raise exc\n";

    try testing.expect_quiet(@This(), .python, source);
}

test "a cleanup handler that rebinds, deletes, or chains its exception is reported" {
    const source = "def fetch(response, other, items, ctx):\n    try:\n        response.read()\n" ++
        "    except BaseException as exc:\n        exc = ValueError(\"bad\")\n" ++
        "        raise exc\n\n    try:\n        response.read()\n" ++
        "    except BaseException as exc:\n        raise other\n\n    try:\n" ++
        "        response.read()\n    except BaseException as exc:\n" ++
        "        raise exc from None\n\n    try:\n        response.read()\n" ++
        "    except BaseException as exc:\n        del exc\n        raise exc\n\n" ++
        "    try:\n        response.read()\n    except BaseException as exc:\n" ++
        "        for exc in items:\n            pass\n        raise exc\n\n    try:\n" ++
        "        response.read()\n    except BaseException as exc:\n" ++
        "        with ctx as exc:\n            pass\n        raise exc\n\n    try:\n" ++
        "        response.read()\n    except BaseException as exc:\n" ++
        "        import os as exc\n        raise exc\n\n    try:\n        response.read()\n" ++
        "    except BaseException as exc:\n        def exc():\n            pass\n" ++
        "        raise exc\n\n    try:\n        response.read()\n" ++
        "    except BaseException as exc:\n        class exc:\n            pass\n" ++
        "        raise exc\n\n    try:\n        response.read()\n" ++
        "    except BaseException as exc:\n        if (exc := ValueError()):\n" ++
        "            pass\n        raise exc\n\n    try:\n        response.read()\n" ++
        "    except BaseException as exc:\n        try:\n            response.close()\n" ++
        "        except OSError as exc:\n            raise exc\n        raise exc\n\n" ++
        "    try:\n        response.read()\n    except BaseException as exc:\n" ++
        "        exc += 1\n        raise exc\n";

    try expect_count(.python, source, 12);
}

test "a handler whose exhaustive match reraises in every case is quiet" {
    const source = "def handle(x):\n    try:\n        work()\n    except BaseException:\n" ++
        "        match x:\n            case 1:\n                raise\n" ++
        "            case _:\n                raise\n\n    try:\n        work()\n" ++
        "    except BaseException as error:\n        match x:\n            case 1:\n" ++
        "                raise error\n            case other:\n                raise error\n\n" ++
        "    try:\n        work()\n    except BaseException:\n        match x:\n" ++
        "            case (_):\n                raise\n";

    try testing.expect_quiet(@This(), .python, source);
}

test "a handler whose match can fall through or skips a reraise is reported" {
    const source = "def handle(x, flag):\n    try:\n        work()\n    except BaseException:\n" ++
        "        match x:\n            case 1:\n                raise\n\n    try:\n" ++
        "        work()\n    except BaseException:\n        match x:\n            case 1:\n" ++
        "                raise\n            case _ if flag:\n                raise\n\n" ++
        "    try:\n        work()\n    except BaseException:\n        match x:\n" ++
        "            case 1:\n                pass\n            case _:\n" ++
        "                raise\n\n    try:\n        work()\n" ++
        "    except BaseException as error:\n        match x:\n            case error:\n" ++
        "                raise error\n";

    try expect_count(.python, source, 4);
}

test "a handler naming a BaseException bound once to a name or tuple is reported" {
    const reported = "import builtins as b\nfrom builtins import BaseException as Imported\n\n" ++
        "Broad = BaseException\nPair = (ValueError, BaseException)\n" ++
        "Chained = Broad\nQualified = b.BaseException\nGood, Bad = ValueError, BaseException\n\n" ++
        "try:\n    work()\nexcept Broad:\n    recover()\n\n" ++
        "try:\n    work()\nexcept Pair:\n    recover()\n\n" ++
        "try:\n    work()\nexcept (ValueError, Broad):\n    recover()\n\n" ++
        "try:\n    work()\nexcept Chained:\n    recover()\n\n" ++
        "try:\n    work()\nexcept Imported:\n    recover()\n\n" ++
        "try:\n    work()\nexcept Qualified:\n    recover()\n\n" ++
        "try:\n    work()\nexcept Bad:\n    recover()\n\n" ++
        "def outer():\n    LocalBroad = BaseException\n\n    def inner():\n        try:\n" ++
        "            work()\n        except LocalBroad:\n            recover()\n";

    try expect_count(.python, reported, 8);

    const alias_source = "Broad = BaseException\ntry:\n    work()\nexcept Broad:\n    recover()\n";

    try testing.expect_fixed(
        @This(),
        .python,
        &.{ .expected = alias_source, .source = alias_source },
        .unsafe,
    );
}

test "a reassigned, non-base, reraising, or unrelated exception binding is quiet" {
    const source = "Wide = Exception\nNarrow = ValueError\n" ++
        "Good, Bad = ValueError, BaseException\n" ++
        "Rebound = BaseException\nRebound = ValueError\n" ++
        "Mutated = BaseException\n\n\ndef mutate():\n    global Mutated\n" ++
        "    Mutated = ValueError\n\n\ndef run():\n    try:\n        work()\n    except Wide:\n" ++
        "        recover()\n    try:\n        work()\n    except Narrow:\n        recover()\n" ++
        "    try:\n        work()\n    except Good:\n        recover()\n    try:\n" ++
        "        work()\n    except Rebound:\n        recover()\n    try:\n        work()\n" ++
        "    except Mutated:\n        recover()\n    try:\n        work()\n" ++
        "    except Bad as exc:\n        cleanup()\n        raise exc\n    try:\n" ++
        "        work()\n    except errors_of(Bad):\n        recover()\n    try:\n" ++
        "        work()\n    except module.Bad:\n        recover()\n";

    try testing.expect_quiet(@This(), .python, source);
}
