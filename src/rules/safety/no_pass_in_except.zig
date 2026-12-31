const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const directives = @import("../directives.zig");
const languages = @import("../../linter.zig").languages;
const python_suppress = @import("python_suppress.zig");
const safety = @import("../safety.zig");
const scan = scylla.scan;
const testing = @import("../testing.zig");
const Context = @import("../context.zig");
const Frame = @import("../frame.zig");
const JavascriptKind = scylla.javascript.Kind;
const JavascriptView = scylla.javascript.View;
const Language = scylla.Language;
const PythonAssign = scylla.python.Assign;
const PythonView = scylla.python.View;
const Rule = scylla.Rule;
const Semantic = scylla.python.Semantic;
const Sink = scylla.rule.Sink;
const Span = scylla.Span;
const Token = scylla.Token;
const View = scylla.View;

const Clause = struct {
    end: u32,
    start: u32,
};

const CommentStatus = enum {
    defer_handling,
    ignored,
    reason,
};

const FinallyFrame = struct {
    loop_depth: u32,
    view: PythonView,
};

const ScriptFinallyFrame = struct {
    catch_depth: u32,
    loop_depth: u32,
    switch_depth: u32,
    view: JavascriptView,
};

pub const rule: Rule = .{
    .citations = &.{
        .{
            .standard = "TigerStyle",
            .text = "\"All errors must be handled. [...] Specifically, we found that almost all " ++
                "(92%) of the catastrophic system failures are the result of incorrect handling " ++
                "of non-fatal errors explicitly signaled in software.\"",
        },
    },
    .code = "TS010",
    .default_on = true,
    .description = "A handler that does nothing hides the failure it caught.",
    .explanation = "",
    .fix_title = "",
    .fixable = .never,
    .group = .stable,
    .name = "no-pass-in-except",
    .severity = .@"error",
    .summary = "A handler must not silently swallow the error",
    .url = "",
};

const binding_word = "as";
const broad_names = [_][]const u8{ "BaseException", "Exception" };
const deferral_markers = [_][]const u8{ "FIXME", "TODO", "XXX" };
const deferral_prefixes = [_][]const u8{ "fixme", "todo", "xxx" };
const discard_name = "_";
const finally_depth_max: u32 = 128;
const finally_message = "the finally block discards any active exception";
const swallow_depth_max: u32 = 64;
const swallow_steps_max: u32 = 256;

pub fn run(context: *const Context, sink: *Sink) void {
    assert(context.tokens.len <= std.math.maxInt(u32));
    assert(context.source.len <= std.math.maxInt(u32));

    switch (context.front.language) {
        .python => {},
        .javascript, .typescript => {
            report_script_finally_exits(context, sink);

            return;
        },
        else => return,
    }

    var handlers = context.views(.except);

    for (0..handlers.remaining) |_| {
        const handler = handlers.next() orelse break;

        assert(handler.category() == .except);

        const frame = Frame.of(context, handler) orelse continue;

        assert(frame.header < frame.start);

        if (!catches_broadly(context, frame)) continue;
        if (explained(context, frame)) continue;

        const body = handler.python.child_first_of(.block) orelse continue;
        if (!block_swallows(context, body)) continue;

        sink.report(
            context.tokens[frame.header].span(),
            "the handler does nothing with the error",
        );
    }

    report_suppressions(context, sink);
    report_finally_exits(context, sink);
}

fn catches_broadly(context: *const Context, frame: Frame) bool {
    assert(frame.header < frame.start);
    assert(frame.start < context.tokens.len);

    const clause = clause_of(context, frame.header);

    if (clause.start == clause.end) {
        if (frame.header + 1 >= context.tokens.len) return false;
        return is_header_colon(context.tokens[frame.header + 1]);
    }

    return names_broadly(context, clause);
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
        if (is_header_colon(token)) return .{ .end = offset, .start = start };
        if (binds_a_name(context, token)) return .{ .end = offset, .start = start };
        if (ends_a_header(context, token)) return empty;
    }

    return empty;
}

fn is_header_colon(token: Token) bool {
    assert(token.length <= std.math.maxInt(u32) - token.offset);

    if (!token.is_punctuation(.colon)) return false;

    assert(token.kind == .punctuation);

    return token.length == 1;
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

fn names_broadly(context: *const Context, clause: Clause) bool {
    assert(clause.start <= clause.end);
    assert(clause.end <= context.tokens.len);

    for (clause.start..clause.end) |position| {
        if (names_broad_exception(context, clause, @intCast(position))) return true;
    }

    return false;
}

fn names_broad_exception(context: *const Context, clause: Clause, offset: u32) bool {
    assert(clause.start <= offset);
    assert(offset < clause.end);

    const matched = safety.python_clause_token_matches(
        context,
        .{ .end = clause.end, .start = clause.start },
        offset,
        &broad_names,
    );

    return matched != .none;
}

fn explained(context: *const Context, frame: Frame) bool {
    assert(frame.header < frame.start);
    assert(frame.start < context.tokens.len);

    const length: u32 = @intCast(context.tokens.len);
    const stop = if (frame.end) |last| @min(last + 2, length) else length;
    const header = context.tokens[frame.header];
    const header_line = scan.line_start_of(context.source, header.offset);
    const margin = scan.indent_width(context.source[header_line..]);
    var has_reason = false;

    assert(stop <= length);

    if (stop <= frame.header) return false;

    for (context.tokens[frame.header..stop]) |token| {
        if (token.kind != .comment) continue;

        const line = scan.line_start_of(context.source, token.offset);
        const inside = line == header_line or scan.indent_width(context.source[line..]) > margin;
        if (!inside) continue;

        switch (comment_status(context, token)) {
            .defer_handling => return false,
            .ignored => {},
            .reason => has_reason = true,
        }
    }

    return has_reason;
}

fn comment_status(context: *const Context, comment: Token) CommentStatus {
    assert(comment.kind == .comment);
    assert(comment.end() <= context.source.len);

    const stripped = std.mem.trimStart(u8, context.text(comment), "#");
    const text = scan.trim_ascii(stripped);

    if (text.len == 0) return .ignored;
    if (defers_the_handling(text)) return .defer_handling;
    if (is_tool_directive(context, text)) return .ignored;

    return .reason;
}

fn defers_the_handling(text: []const u8) bool {
    assert(text.len > 0);
    assert(text.len <= std.math.maxInt(u32));

    for (deferral_markers) |marker| {
        if (scan.find_word(&.{ .haystack = text, .name = marker })) return true;
    }

    for (deferral_prefixes) |prefix| {
        if (starts_with_word_folded(&.{ .prefix = prefix, .text = text })) return true;
    }

    return false;
}

fn starts_with_word_folded(options: *const struct { prefix: []const u8, text: []const u8 }) bool {
    assert(options.text.len > 0);
    assert(options.prefix.len > 0);

    if (options.text.len < options.prefix.len) return false;

    for (options.text[0..options.prefix.len], options.prefix) |byte, expected| {
        if (std.ascii.toLower(byte) != expected) return false;
    }

    if (options.text.len == options.prefix.len) return true;
    return !scan.is_identifier_part(options.text[options.prefix.len]);
}

fn is_tool_directive(context: *const Context, text: []const u8) bool {
    assert(text.len > 0);
    assert(text.len <= std.math.maxInt(u32));

    for (directives.words) |word| {
        if (scan.find(&.{ .haystack = text, .needle = word }) != null) return true;
    }

    for (context.conventions.comment_directives) |prefix| {
        if (starts_with_directive(&.{ .prefix = prefix, .text = text })) return true;
    }

    return false;
}

fn starts_with_directive(options: *const struct { prefix: []const u8, text: []const u8 }) bool {
    assert(options.text.len > 0);
    assert(options.prefix.len > 0);

    if (options.text.len < options.prefix.len) return false;

    for (options.text[0..options.prefix.len], options.prefix) |byte, expected| {
        if (std.ascii.toLower(byte) != std.ascii.toLower(expected)) return false;
    }

    if (options.text.len == options.prefix.len) return true;
    if (!scan.is_identifier_part(options.prefix[options.prefix.len - 1])) return true;
    return !scan.is_identifier_part(options.text[options.prefix.len]);
}

fn block_swallows(context: *const Context, root: PythonView) bool {
    assert(context.front.language == .python);
    assert(root.kind() == .block);

    if (root.child_first() == null) return false;

    var pending: [swallow_depth_max]PythonView = undefined;
    var count: u32 = 1;

    pending[0] = root;

    for (0..swallow_steps_max) |_| {
        if (count == 0) return true;

        count -= 1;

        const current = pending[count];

        switch (current.kind()) {
            .block => {
                if (!block_statements_swallow(context, current, &pending, &count)) return false;
            },
            .@"if" => {
                if (!if_swallows(current, &pending, &count)) return false;
            },
            else => return false,
        }
    }

    return false;
}

fn block_statements_swallow(
    context: *const Context,
    block: PythonView,
    pending: *[swallow_depth_max]PythonView,
    count: *u32,
) bool {
    assert(block.kind() == .block);
    assert(count.* <= swallow_depth_max);

    if (block.child_first() == null) return false;

    var statements = block.children();

    for (0..block.node_count()) |_| {
        const statement = statements.next() orelse return true;
        if (!statement_swallows(context, statement, pending, count)) return false;
    }

    return false;
}

fn if_swallows(
    branch: PythonView,
    pending: *[swallow_depth_max]PythonView,
    count: *u32,
) bool {
    assert(branch.kind() == .@"if");
    assert(count.* <= swallow_depth_max);

    const condition = branch.child_first() orelse return false;
    if (!expression_is_inert(condition)) return false;

    const body = branch.child_first_of(.block) orelse return false;
    if (!push_view(pending, count, body)) return false;

    if (branch.child_first_of(.else_clause)) |alternate| {
        const else_body = alternate.child_first() orelse return false;
        return push_view(pending, count, else_body);
    }

    return true;
}

fn statement_swallows(
    context: *const Context,
    statement: PythonView,
    pending: *[swallow_depth_max]PythonView,
    count: *u32,
) bool {
    assert(statement.node < statement.node_count());
    assert(count.* <= swallow_depth_max);

    return switch (statement.kind()) {
        .pass, .@"break", .@"continue" => true,
        .@"if" => if_swallows(statement, pending, count),
        .expr => {
            const inner = statement.child_first() orelse return false;
            return expression_is_inert(inner);
        },
        .delete => delete_swallows(statement),
        .@"return" => {
            const value = statement.child_first() orelse return true;
            return expression_is_constant(value);
        },
        .assign => assign_swallows(context, statement),
        .ann_assign => ann_assign_swallows(context, statement),
        else => false,
    };
}

fn assign_swallows(context: *const Context, statement: PythonView) bool {
    assert(context.front.language == .python);
    assert(statement.kind() == .assign);

    const assign = statement.as_assign() orelse return false;
    const value = assign.value() orelse return false;

    if (targets_all_discard(context, assign)) return expression_is_inert(value);
    if (targets_all_bare_names(assign)) {
        if (!expression_is_constant(value)) return false;
        return !targets_reach_outside(context, assign);
    }

    return false;
}

fn targets_reach_outside(context: *const Context, assign: PythonAssign) bool {
    assert(context.front.language == .python);
    assert(assign.view.kind() == .assign);

    const semantic = switch (context.front.bindings()) {
        .python => |held| held,
        else => return false,
    };

    const scope = scope_enclosing(semantic, assign.view) orelse return false;
    var pending: [swallow_depth_max]PythonView = undefined;
    var count: u32 = 0;
    var targets = assign.targets();

    for (0..assign.view.node_count()) |_| {
        const target = targets.next() orelse break;
        if (!push_view(&pending, &count, target)) return false;
    }

    for (0..swallow_steps_max) |_| {
        if (count == 0) return false;

        count -= 1;

        const current = pending[count];

        if (current.kind() != .name_node) {
            if (!push_all_children(&pending, &count, current)) return false;

            continue;
        }

        const newest = semantic.binding_newest(scope, &.{
            .name = context.mangled_text(current.span()),
            .source = context.source,
        }) orelse continue;

        if (is_declared_outside(semantic, .{ .binding = newest, .scope = scope })) return true;
    }

    return false;
}

fn scope_enclosing(semantic: *const Semantic, statement: PythonView) ?u32 {
    assert(statement.node < statement.node_count());
    assert(semantic.scope_count() > 0);

    var current = statement;

    for (0..statement.node_count()) |_| {
        current = current.parent() orelse return null;

        switch (current.kind()) {
            .async_function_def, .class_def, .function_def => break,
            else => {},
        }
    } else return null;

    for (semantic.scope_slice(), 0..) |scope, index| {
        if (scope.node == current.node) return @intCast(index);
    }

    return null;
}

fn is_declared_outside(
    semantic: *const Semantic,
    options: struct { binding: u32, scope: u32 },
) bool {
    assert(options.scope < semantic.scope_count());
    assert(options.binding < semantic.count());

    var current = options.binding;

    for (0..semantic.count()) |_| {
        const binding = semantic.at(current);
        if (binding.scope != options.scope) return false;

        switch (binding.kind) {
            .global, .nonlocal => return true,
            else => {},
        }

        if (binding.name_previous >= current) return false;

        current = binding.name_previous;
    }

    return false;
}

fn ann_assign_swallows(context: *const Context, statement: PythonView) bool {
    assert(context.front.language == .python);
    assert(statement.kind() == .ann_assign);

    const assign = statement.as_assign() orelse return false;
    const target = statement.child_first() orelse return false;
    const value = assign.value() orelse return true;

    if (target_is_discard(context, target)) return expression_is_inert(value);
    if (target_is_bare_names(target)) return expression_is_constant(value);

    return false;
}

fn delete_swallows(statement: PythonView) bool {
    assert(statement.kind() == .delete);
    assert(statement.node < statement.node_count());

    if (statement.child_first() == null) return false;

    var targets = statement.children();

    for (0..statement.node_count()) |_| {
        const target = targets.next() orelse return true;
        if (!target_is_bare_names(target)) return false;
    }

    return false;
}

fn targets_all_discard(context: *const Context, assign: PythonAssign) bool {
    assert(context.front.language == .python);
    assert(assign.view.kind() == .assign);

    var targets = assign.targets();
    var seen = false;

    for (0..assign.view.node_count()) |_| {
        const target = targets.next() orelse return seen;
        if (!target_is_discard(context, target)) return false;

        seen = true;
    }

    return false;
}

fn targets_all_bare_names(assign: PythonAssign) bool {
    assert(assign.view.kind() == .assign);
    assert(assign.view.node < assign.view.node_count());

    var targets = assign.targets();
    var seen = false;

    for (0..assign.view.node_count()) |_| {
        const target = targets.next() orelse return seen;
        if (!target_is_bare_names(target)) return false;

        seen = true;
    }

    return false;
}

fn target_is_discard(context: *const Context, root: PythonView) bool {
    assert(context.front.language == .python);
    assert(root.node < root.node_count());

    var pending: [swallow_depth_max]PythonView = undefined;
    var count: u32 = 1;
    var leaves: u32 = 0;

    pending[0] = root;

    for (0..swallow_steps_max) |_| {
        if (count == 0) return leaves > 0;

        count -= 1;

        const current = pending[count];

        switch (current.kind()) {
            .name_node => {
                if (!std.mem.eql(u8, current.text(context.source), discard_name)) return false;

                leaves += 1;
            },
            .list, .parenthesized, .starred, .tuple => {
                if (!push_all_children(&pending, &count, current)) return false;
            },
            else => return false,
        }
    }

    return false;
}

fn target_is_bare_names(root: PythonView) bool {
    assert(root.node < root.node_count());
    assert(root.kind().is_node());

    var pending: [swallow_depth_max]PythonView = undefined;
    var count: u32 = 1;
    var leaves: u32 = 0;

    pending[0] = root;

    for (0..swallow_steps_max) |_| {
        if (count == 0) return leaves > 0;

        count -= 1;

        const current = pending[count];

        switch (current.kind()) {
            .name_node => leaves += 1,
            .list, .parenthesized, .starred, .tuple => {
                if (!push_all_children(&pending, &count, current)) return false;
            },
            else => return false,
        }
    }

    return false;
}

fn expression_is_constant(root: PythonView) bool {
    assert(root.node < root.node_count());
    assert(root.kind().is_node());

    var pending: [swallow_depth_max]PythonView = undefined;
    var count: u32 = 1;

    pending[0] = root;

    for (0..swallow_steps_max) |_| {
        if (count == 0) return true;

        count -= 1;

        const current = pending[count];

        switch (current.kind()) {
            .constant => {},
            .parenthesized, .unary_op => {
                const inner = current.child_first() orelse return false;
                if (!push_view(&pending, &count, inner)) return false;
            },
            .dict, .list, .set, .tuple => {
                if (!push_all_children(&pending, &count, current)) return false;
            },
            else => return false,
        }
    }

    return false;
}

fn expression_is_inert(root: PythonView) bool {
    assert(root.node < root.node_count());
    assert(root.kind().is_node());

    var pending: [swallow_depth_max]PythonView = undefined;
    var count: u32 = 1;

    pending[0] = root;

    for (0..swallow_steps_max) |_| {
        if (count == 0) return true;

        count -= 1;

        const current = pending[count];

        switch (current.kind()) {
            .constant, .name_node => {},
            .parenthesized, .unary_op => {
                const inner = current.child_first() orelse return false;
                if (!push_view(&pending, &count, inner)) return false;
            },
            .dict, .list, .set, .tuple => {
                if (!push_all_children(&pending, &count, current)) return false;
            },
            else => return false,
        }
    }

    return false;
}

fn push_view(pending: *[swallow_depth_max]PythonView, count: *u32, view: PythonView) bool {
    assert(count.* <= swallow_depth_max);
    assert(view.node < view.node_count());

    if (count.* == swallow_depth_max) return false;

    pending[count.*] = view;
    count.* += 1;

    return true;
}

fn push_all_children(
    pending: *[swallow_depth_max]PythonView,
    count: *u32,
    view: PythonView,
) bool {
    assert(count.* <= swallow_depth_max);
    assert(view.node < view.node_count());

    var children = view.children();

    for (0..view.node_count()) |_| {
        const child = children.next() orelse return true;
        if (!push_view(pending, count, child)) return false;
    }

    return false;
}

fn report_suppressions(context: *const Context, sink: *Sink) void {
    assert(context.front.language == .python);
    assert(context.tokens.len <= std.math.maxInt(u32));

    var blocks = context.views(.block);

    for (0..blocks.remaining) |_| {
        const view = blocks.next() orelse break;
        const statement = view.python;

        switch (statement.kind()) {
            .async_with, .with => {},
            else => continue,
        }

        const with_position = statement.token_first(.with_keyword) orelse continue;
        const with_token = statement.token_at(with_position);
        var items = statement.children_of(.with_item);

        for (0..items.remaining) |_| {
            const item = items.next() orelse break;
            const call = python_suppress.suppress_call_of(context, item) orelse continue;

            if (!call_suppresses_broadly(context, call)) continue;
            if (suppression_explained(context, view, item, with_token)) continue;

            sink.report(with_token.span(), "the context manager does nothing with the error");

            break;
        }
    }
}

fn call_suppresses_broadly(context: *const Context, call: PythonView) bool {
    assert(context.front.language == .python);
    assert(call.kind() == .call);

    const open_position = call.token_first(.paren_open) orelse return false;
    const open_offset = call.token_at(open_position).offset;
    const open = context.lexer_index_at(open_offset) orelse return false;
    const close = context.pairs.partner_of(open) orelse return false;

    if (close <= open + 1) return false;

    return names_broadly(context, .{ .end = close, .start = open + 1 });
}

fn suppression_explained(
    context: *const Context,
    with_view: View,
    item: PythonView,
    with_token: Token,
) bool {
    assert(context.front.language == .python);
    assert(with_view.python.node < with_view.python.node_count());
    assert(item.kind() == .with_item);
    assert(with_token.end() <= context.source.len);

    const frame = Frame.of(context, with_view) orelse return false;
    const length: u32 = @intCast(context.tokens.len);
    const stop = if (frame.end) |last| @min(last + 2, length) else length;
    const with_line = scan.line_start_of(context.source, with_token.offset);
    const margin = scan.indent_width(context.source[with_line..]);
    const item_span = item_code_span(item);
    const item_first = scan.line_start_of(context.source, item_span.offset);
    const item_tail = if (item_span.length > 0) item_span.end() - 1 else item_span.offset;
    const item_last = scan.line_start_of(context.source, item_tail);
    const colon = colon_token_of(with_view.python);
    const colon_line = colon_line_of(context, colon);
    var has_reason = false;

    if (stop <= frame.header) return false;

    for (context.tokens[frame.header..stop]) |token| {
        if (token.kind != .comment) continue;

        const line = scan.line_start_of(context.source, token.offset);
        const in_item = line >= item_first and line <= item_last;
        const in_colon = if (colon_line) |held| line == held else false;
        const after_colon = if (colon) |held| token.offset > held.offset else false;
        const in_body = after_colon and scan.indent_width(context.source[line..]) > margin;

        const relevant = relevant: {
            if (line == with_line) break :relevant true;
            if (in_item) break :relevant true;
            if (in_colon) break :relevant true;

            break :relevant in_body;
        };

        if (!relevant) continue;

        switch (comment_status(context, token)) {
            .defer_handling => return false,
            .ignored => {},
            .reason => has_reason = true,
        }
    }

    return has_reason;
}

fn item_code_span(item: PythonView) Span {
    assert(item.kind() == .with_item);
    assert(item.node < item.node_count());

    const start = item.token_start();
    const end = item.token_end();
    var first: ?Token = null;
    var last: ?Token = null;

    for (start..end) |position| {
        const token = item.token_at(@intCast(position));
        if (token.kind == .comment) continue;

        if (first == null) first = token;

        last = token;
    }

    const head = first orelse return item.span();
    const tail = last orelse return item.span();

    assert(head.offset <= tail.end());

    return Span.between(.{ .start = head.offset, .stop = tail.end() });
}

fn colon_token_of(statement: PythonView) ?Token {
    assert(statement.kind() == .with or statement.kind() == .async_with);
    assert(statement.node < statement.node_count());

    const position = statement.token_first(.colon) orelse return null;
    return statement.token_at(position);
}

fn colon_line_of(context: *const Context, colon: ?Token) ?u32 {
    assert(context.source.len <= std.math.maxInt(u32));
    assert(context.front.language == .python);
    if (colon) |held| assert(held.offset <= context.source.len);

    const held = colon orelse return null;
    return scan.line_start_of(context.source, held.offset);
}

fn report_finally_exits(context: *const Context, sink: *Sink) void {
    assert(context.front.language == .python);
    assert(context.tokens.len <= std.math.maxInt(u32));

    var statements = context.views(.@"try");

    for (0..statements.remaining) |_| {
        const view = statements.next() orelse break;
        const clause = view.python.child_first_of(.finally_clause) orelse continue;
        const body = clause.child_first_of(.block) orelse continue;

        finally_block_report(sink, body);
    }
}

fn finally_block_report(sink: *Sink, root: PythonView) void {
    assert(root.kind() == .block);
    assert(root.node < root.node_count());

    var stack: [finally_depth_max]FinallyFrame = undefined;
    var count: u32 = 1;

    stack[0] = .{ .loop_depth = 0, .view = root };

    for (0..root.node_count() + 1) |_| {
        if (count == 0) return;

        count -= 1;

        const entry = stack[count];

        switch (entry.view.kind()) {
            .async_function_def, .class_def, .finally_clause, .function_def, .lambda => continue,
            .@"return" => {
                const keyword = entry.view.token_at(entry.view.token_start());

                sink.report(keyword.span(), finally_message);
            },
            .@"break", .@"continue" => {
                if (entry.loop_depth == 0) {
                    const keyword = entry.view.token_at(entry.view.token_start());

                    sink.report(keyword.span(), finally_message);
                }
            },
            .async_for, .@"for", .@"while" => {
                push_loop_children(&stack, &count, entry);
            },
            .async_with,
            .block,
            .else_clause,
            .except_handler,
            .@"if",
            .match,
            .match_case,
            .@"try",
            .try_star,
            .with,
            => {
                push_finally_children(&stack, &count, entry);
            },
            else => {},
        }
    }
}

fn push_loop_children(
    stack: *[finally_depth_max]FinallyFrame,
    count: *u32,
    entry: FinallyFrame,
) void {
    assert(count.* <= finally_depth_max);
    assert(entry.view.node < entry.view.node_count());

    if (entry.view.child_first_of(.else_clause)) |alternate| {
        if (count.* < finally_depth_max) {
            stack[count.*] = .{ .loop_depth = entry.loop_depth, .view = alternate };
            count.* += 1;
        }
    }

    if (entry.view.child_first_of(.block)) |body| {
        if (count.* < finally_depth_max) {
            stack[count.*] = .{ .loop_depth = entry.loop_depth + 1, .view = body };
            count.* += 1;
        }
    }
}

fn push_finally_children(
    stack: *[finally_depth_max]FinallyFrame,
    count: *u32,
    entry: FinallyFrame,
) void {
    assert(count.* <= finally_depth_max);
    assert(entry.view.node < entry.view.node_count());

    const start = count.*;
    var children = entry.view.children();

    for (0..entry.view.node_count()) |_| {
        const child = children.next() orelse break;

        if (child.kind() == .finally_clause) continue;
        if (count.* == finally_depth_max) break;

        stack[count.*] = .{ .loop_depth = entry.loop_depth, .view = child };
        count.* += 1;
    }

    std.mem.reverse(FinallyFrame, stack[start..count.*]);
}

fn report_script_finally_exits(context: *const Context, sink: *Sink) void {
    assert(context.front.language == .javascript or context.front.language == .typescript);
    assert(context.tokens.len <= std.math.maxInt(u32));

    var statements = context.views(.@"try");

    for (0..statements.remaining) |_| {
        const view = statements.next() orelse break;
        const clause = view.javascript.child_first_of(.finally_clause) orelse continue;
        const body = clause.child_first_of(.statement_block) orelse continue;

        script_finally_block_report(context, sink, body);
    }
}

fn script_finally_block_report(context: *const Context, sink: *Sink, root: JavascriptView) void {
    assert(root.kind() == .statement_block);
    assert(root.node < root.node_count());

    var stack: [finally_depth_max]ScriptFinallyFrame = undefined;
    var count: u32 = 1;

    stack[0] = .{ .catch_depth = 0, .loop_depth = 0, .switch_depth = 0, .view = root };

    for (0..root.node_count() + 1) |_| {
        if (count == 0) return;

        count -= 1;

        const entry = stack[count];
        const kind = entry.view.kind();

        if (is_script_finally_boundary(kind)) continue;

        switch (kind) {
            .return_statement => {
                const keyword = entry.view.token_at(entry.view.token_start());

                sink.report(keyword.span(), finally_message);
            },
            .throw_statement => {
                if (entry.catch_depth == 0) {
                    const keyword = entry.view.token_at(entry.view.token_start());

                    sink.report(keyword.span(), finally_message);
                }
            },
            .break_statement, .continue_statement => {
                if (script_jump_leaves_finally(context, entry, root)) {
                    const keyword = entry.view.token_at(entry.view.token_start());

                    sink.report(keyword.span(), finally_message);
                }
            },
            .do_statement, .for_in_statement, .for_statement, .while_statement => {
                push_script_finally_children(&stack, &count, .{
                    .catch_depth = entry.catch_depth,
                    .loop_depth = entry.loop_depth + 1,
                    .switch_depth = entry.switch_depth,
                    .view = entry.view,
                });
            },
            .switch_statement => {
                push_script_finally_children(&stack, &count, .{
                    .catch_depth = entry.catch_depth,
                    .loop_depth = entry.loop_depth,
                    .switch_depth = entry.switch_depth + 1,
                    .view = entry.view,
                });
            },
            .try_statement => {
                push_script_try_children(&stack, &count, entry);
            },
            else => {
                if (is_script_finally_container(kind)) {
                    push_script_finally_children(&stack, &count, entry);
                }
            },
        }
    }
}

fn is_script_finally_boundary(kind: JavascriptKind) bool {
    assert(kind.is_node());

    const result = switch (kind) {
        .abstract_class_declaration,
        .arrow_function,
        .class,
        .class_declaration,
        .class_static_block,
        .finally_clause,
        .function_declaration,
        .function_expression,
        .generator_function,
        .generator_function_declaration,
        .method_definition,
        => true,
        else => false,
    };

    if (result) assert(kind != .statement_block);

    return result;
}

fn is_script_finally_container(kind: JavascriptKind) bool {
    assert(kind.is_node());

    const result = switch (kind) {
        .catch_clause,
        .else_clause,
        .if_statement,
        .labeled_statement,
        .statement_block,
        .switch_body,
        .switch_case,
        .switch_default,
        .with_statement,
        => true,
        else => false,
    };

    if (result) assert(kind != .return_statement);

    return result;
}

fn script_jump_leaves_finally(
    context: *const Context,
    entry: ScriptFinallyFrame,
    root: JavascriptView,
) bool {
    assert(entry.view.node < entry.view.node_count());
    assert(root.kind() == .statement_block);

    if (entry.view.child_first_of(.statement_identifier)) |label| {
        return !script_label_in_finally(
            context,
            &.{ .jump = entry.view, .root = root },
            label.text(context.source),
        );
    }

    if (entry.view.kind() == .break_statement) {
        return entry.loop_depth == 0 and entry.switch_depth == 0;
    }

    return entry.loop_depth == 0;
}

fn script_label_in_finally(
    context: *const Context,
    options: *const struct { jump: JavascriptView, root: JavascriptView },
    target: []const u8,
) bool {
    assert(options.jump.node >= options.root.node);
    assert(target.len > 0);

    var current = options.jump.parent();

    for (0..finally_depth_max) |_| {
        const held = current orelse return false;
        if (held.node <= options.root.node) return false;

        if (held.kind() == .labeled_statement) {
            if (held.child_first_of(.statement_identifier)) |label| {
                if (std.mem.eql(u8, label.text(context.source), target)) return true;
            }
        }

        current = held.parent();
    }

    return false;
}

fn push_script_try_children(
    stack: *[finally_depth_max]ScriptFinallyFrame,
    count: *u32,
    entry: ScriptFinallyFrame,
) void {
    assert(count.* <= finally_depth_max);
    assert(entry.view.kind() == .try_statement);

    const has_catch = entry.view.child_first_of(.catch_clause) != null;
    const start = count.*;
    var children = entry.view.children();

    for (0..entry.view.node_count()) |_| {
        const child = children.next() orelse break;

        if (child.kind() == .finally_clause) continue;
        if (count.* == finally_depth_max) break;

        const catches = has_catch and child.kind() == .statement_block;
        const catch_depth = if (catches)
            entry.catch_depth + 1
        else
            entry.catch_depth;

        stack[count.*] = .{
            .catch_depth = catch_depth,
            .loop_depth = entry.loop_depth,
            .switch_depth = entry.switch_depth,
            .view = child,
        };

        count.* += 1;
    }

    std.mem.reverse(ScriptFinallyFrame, stack[start..count.*]);
}

fn push_script_finally_children(
    stack: *[finally_depth_max]ScriptFinallyFrame,
    count: *u32,
    entry: ScriptFinallyFrame,
) void {
    assert(count.* <= finally_depth_max);
    assert(entry.view.node < entry.view.node_count());

    const start = count.*;
    var children = entry.view.children();

    for (0..entry.view.node_count()) |_| {
        const child = children.next() orelse break;

        if (child.kind() == .finally_clause) continue;
        if (count.* == finally_depth_max) break;

        stack[count.*] = .{
            .catch_depth = entry.catch_depth,
            .loop_depth = entry.loop_depth,
            .switch_depth = entry.switch_depth,
            .view = child,
        };

        count.* += 1;
    }

    std.mem.reverse(ScriptFinallyFrame, stack[start..count.*]);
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

test "a pass handler trailed by a comment is explained" {
    const source = "def f():\n    try:\n        g()\n    except Exception:\n" ++
        "        pass  # ignore\n";

    try testing.expect_quiet(@This(), .python, source);
}

test "a silent handler is reported" {
    const source = "def f():\n    try:\n        work()\n    except Exception:\n        pass\n";

    try expect_count(.python, source, 1);
}

test "a handler that names the failure it expects is quiet" {
    const source = "try:\n    import readline\nexcept ImportError:\n    pass\nelse:\n    " ++
        "readline.set_completer(complete)\n\ntry:\n    rows.sort(key=sorts.index(sort))\n" ++
        "except ValueError:\n    pass\n\ndef test_range(client):\n    try:\n        " ++
        "client.create_accounts(accounts)\n    except tb.IntegerOverflowError:\n        pass\n";

    try testing.expect_quiet(@This(), .python, source);
}

test "a tuple of named failures or a named skip is quiet" {
    const source = "def load(loaders):\n    for loader in loaders:\n        try:\n            " ++
        "return loader.load()\n        except TemplateNotFound:\n            continue\n\n" ++
        "    try:\n        import netrc\n    except (ImportError, AttributeError):\n        " ++
        "pass\n\n    try:\n        run()\n    except* KeyError:\n        return None\n";

    try testing.expect_quiet(@This(), .python, source);
}

test "a bare or broad handler that passes is still reported" {
    const source = "try:\n    work()\nexcept:\n    pass\n\ntry:\n    work()\nexcept " ++
        "BaseException:\n    pass\n\ntry:\n    work()\nexcept (ImportError, " ++
        "builtins.Exception):\n    pass\n";

    try expect_count(.python, source, 3);
}

test "a handler on one line is read like an indented one" {
    const source = "try:\n    work()\nexcept Exception: pass\n\ntry:\n    work()\n" ++
        "except KeyError: pass\n";

    try expect_count(.python, source, 1);
}

test "a handler on one line trailed by a comment is explained" {
    const source = "try:\n    work()\nexcept Exception: pass  # ignore\nnext_thing()\n";

    try testing.expect_quiet(@This(), .python, source);
}

test "a comment below the handler at its own margin explains nothing" {
    const source = "def f():\n    try:\n        work()\n    except Exception:\n        pass\n" ++
        "    # the next step\n    next_thing()\n";

    try expect_count(.python, source, 1);
}

test "a handler bound by as or naming a tuple is still silent" {
    const source = "try:\n    work()\nexcept Exception as error:\n    pass\n\ntry:\n    " ++
        "work()\nexcept (ValueError, Exception):\n    pass\n";

    try expect_count(.python, source, 2);
}

test "an ellipsis a continue and a return none swallow" {
    const source = "def f():\n    for item in items:\n        try:\n            work()\n        " ++
        "except Exception:\n            ...\n\n        try:\n            " ++
        "work()\n        except Exception:\n            continue\n\n    " ++
        "try:\n        work()\n    except Exception:\n        return None\n";

    try expect_count(.python, source, 3);
}

test "a handler that returns a computed value or raises is quiet" {
    const source = "def f(default_value):\n    try:\n        work()\n    except Exception:\n" ++
        "        return fallback()\n\n    try:\n        work()\n    except Exception:\n" ++
        "        return default_value\n\n    try:\n        work()\n    except Exception:\n" ++
        "        log.warning(\"failed\")\n        return False\n\n    try:\n        work()\n" ++
        "    except Exception:\n        raise\n";

    try testing.expect_quiet(@This(), .python, source);
}

test "a suppress context manager that names a broad failure is reported" {
    const source = "import contextlib\n\nwith contextlib.suppress(Exception):\n    " ++
        "work()\n\nwith suppress(KeyError, BaseException):\n    work()\n";

    try expect_count(.python, source, 2);
}

test "a suppress context manager that names the failure it expects is quiet" {
    const source = "import contextlib\n\nwith contextlib.suppress(ValueError):\n    " ++
        "work()\n\nwith suppress(KeyError):\n    work()\n";

    try testing.expect_quiet(@This(), .python, source);
}

test "a suppress item of a parenthesized or continued with statement is reported" {
    const source = "import contextlib\n\n\ndef run(path):\n    with (\n" ++
        "        open(path) as handle,  # the input\n        contextlib.suppress(Exception),\n" ++
        "    ):\n        handle.read()\n    handle.close()\n    # a note\n" ++
        "    with open(path) as handle, \\\n            contextlib.suppress(Exception):\n" ++
        "        handle.read()\n";

    try testing.expect_anchors(@This(), .python, source, &.{ .{ 5, 5 }, .{ 12, 5 } });
}

test "a parenthesized suppress that names the failure it expects or a bare call is quiet" {
    const source = "import contextlib\n\n\ndef run(path):\n    with (\n" ++
        "        open(path) as handle,\n        contextlib.suppress(KeyError),\n    ):\n" ++
        "        handle.read()\n    with lock:\n        suppress(Exception)\n";

    try testing.expect_quiet(@This(), .python, source);
}

test "a do-nothing body ending in a semicolon or wrapped in parentheses swallows" {
    const source = "try:\n    work()\nexcept Exception: pass;\n\ndef f():\n    for x in xs:\n" ++
        "        try:\n            work()\n        except Exception:\n            continue;\n" ++
        "        try:\n            work()\n        except Exception:\n            (...)\n" ++
        "    try:\n        work()\n    except Exception:\n        return (None)\n" ++
        "    try:\n        work()\n    except Exception:\n        return ((None));\n";

    try expect_count(.python, source, 5);
}

test "a handler that returns or assigns a constant literal swallows" {
    const source = "def f():\n    try:\n        work()\n    except Exception:\n" ++
        "        return False\n    try:\n        work()\n    except Exception:\n" ++
        "        return 0\n    try:\n        work()\n    except Exception:\n" ++
        "        return []\n    try:\n        work()\n    except Exception:\n" ++
        "        return \"\"\n    try:\n        work()\n    except Exception:\n" ++
        "        return ()\n    try:\n        work()\n    except Exception:\n" ++
        "        return (None,)\n    try:\n        work()\n    except Exception:\n" ++
        "        value = 0\n";

    try expect_count(.python, source, 7);
}

test "a handler that mutates state or assigns a computed value is quiet" {
    const source = "class S:\n    def f(self, results, default_value):\n        try:\n" ++
        "            work()\n        except Exception:\n            self.ok = False\n" ++
        "        try:\n            work()\n        except Exception:\n" ++
        "            results[0] = None\n        try:\n            work()\n" ++
        "        except Exception:\n            value = default_value\n" ++
        "        try:\n            work()\n        except Exception as error:\n" ++
        "            _ = logger.error(error)\n";

    try testing.expect_quiet(@This(), .python, source);
}

test "a do-nothing body with discard delete break string or inert branch swallows" {
    const source = "def f(items):\n    for item in items:\n        try:\n            work()\n" ++
        "        except Exception as error:\n            _ = error\n        try:\n" ++
        "            work()\n        except Exception as error:\n            del error\n" ++
        "        try:\n            work()\n        except Exception:\n            pass\n" ++
        "            pass\n        try:\n            work()\n        except Exception:\n" ++
        "            \"ignored\"\n        try:\n            work()\n        except Exception:\n" ++
        "            if True:\n                pass\n        try:\n            work()\n" ++
        "        except Exception:\n            break\n";

    try expect_count(.python, source, 6);
}

test "a handler with a side effect inside del or an if branch is quiet" {
    const source = "def f(cache, flag):\n    try:\n        work()\n    except Exception:\n" ++
        "        del cache[0]\n    try:\n        work()\n    except Exception:\n" ++
        "        if flag:\n            pass\n        else:\n            report()\n    try:\n" ++
        "        work()\n    except Exception:\n        if should_retry():\n            pass\n";

    try testing.expect_quiet(@This(), .python, source);
}

test "a tool directive or to-do comment does not explain a silent handler" {
    const source = "def f():\n    try:\n        work()\n    except Exception:  # noqa: BLE001\n" ++
        "        pass\n    try:\n        work()\n    except Exception:  # type: ignore\n" ++
        "        pass\n    try:\n        work()\n    except Exception:  # pragma: no cover\n" ++
        "        pass\n    try:\n        work()\n    except Exception:\n" ++
        "        # TODO: handle the failure.\n        pass\n    try:\n        work()\n" ++
        "    except Exception:\n        #\n        pass\n    try:\n        work()\n" ++
        "    except Exception:  # intentional\n        # FIXME: narrow later\n        pass\n";

    try expect_count(.python, source, 6);
}

test "a directive beside a real reason explains the handler" {
    const source = "def f():\n    try:\n        work()\n    except Exception:  # noqa: BLE001\n" ++
        "        # The probe is optional when todo items are absent.\n        pass\n";

    try testing.expect_quiet(@This(), .python, source);
}

test "a suppress context manager with a reason on the statement or inside it is quiet" {
    const source = "import contextlib\n\n" ++
        "with contextlib.suppress(Exception):  # optional probe\n" ++
        "    work()\n\nwith suppress(Exception):\n    # optional cleanup\n    work()\n\n" ++
        "with (\n    open(path) as handle,\n    contextlib.suppress(Exception),  # optional\n" ++
        "):\n    handle.read()\n";

    try testing.expect_quiet(@This(), .python, source);
}

test "a suppress context manager with only a directive or to-do comment is reported" {
    const source = "import contextlib\n\nwith contextlib.suppress(Exception):  # noqa: BLE001\n" ++
        "    work()\n\nwith suppress(Exception):\n    # TODO: narrow to KeyError\n    work()\n";

    try expect_count(.python, source, 2);
}

test "a module qualified or call argument Exception is not the builtin class" {
    const source = "import contextlib\n\ntry:\n    work()\nexcept payments.Exception:\n" ++
        "    pass\n\ntry:\n    work()\nexcept errors_of(Exception):\n    pass\n\ntry:\n" ++
        "    work()\nexcept GROUPS[Exception]:\n    pass\n\ntry:\n    work()\n" ++
        "except ValueError as Exception:\n    pass\n\n" ++
        "with contextlib.suppress(errors_of(Exception)):\n    work()\n\n" ++
        "with suppress(payments.Exception):\n    work()\n";

    try testing.expect_quiet(@This(), .python, source);
}

test "a return break or continue in a finally block is reported" {
    const source = "def f(items):\n    for item in items:\n        try:\n" ++
        "            order.save(item)\n        finally:\n            return True\n" ++
        "        try:\n            order.save(item)\n        finally:\n" ++
        "            break\n        try:\n            order.save(item)\n" ++
        "        finally:\n            continue\n        try:\n" ++
        "            order.save(item)\n        finally:\n            for other in items:\n" ++
        "                pass\n            else:\n                break\n";

    try testing.expect_anchors(@This(), .python, source, &.{
        .{ 6, 13 },
        .{ 10, 13 },
        .{ 14, 13 },
        .{ 21, 17 },
    });
}

test "a finally block that cleans up or exits only a nested scope is quiet" {
    const source = "def f(items):\n    try:\n        order.save()\n    finally:\n" ++
        "        cleanup()\n        def helper():\n            return True\n" ++
        "        for item in items:\n            if item == 0:\n                break\n" ++
        "            continue\n";

    try testing.expect_quiet(@This(), .python, source);
}

test "a suppress call resolves through its import alias and ignores unrelated bindings" {
    const reported = "from contextlib import suppress as quiet\nimport contextlib as cl\n\n\n" ++
        "def run():\n    with quiet(Exception):\n        work()\n" ++
        "    with cl.suppress(BaseException):\n        work()\n";

    const quiet = "from mylib import suppress\nimport mylib as contextlib\n\n\n" ++
        "def run():\n    with suppress(Exception):\n        work()\n" ++
        "    with contextlib.suppress(Exception):\n        work()\n\n\n" ++
        "def local():\n    def suppress(exc):\n        return exc\n\n" ++
        "    with suppress(Exception):\n        work()\n";

    try expect_count(.python, reported, 2);
    try testing.expect_quiet(@This(), .python, quiet);
}

test "a suppress call resolves through a walrus binding and ignores unrelated ones" {
    const reported = "import contextlib\nfrom contextlib import suppress\n\n\n" ++
        "def run():\n    if (s := contextlib.suppress):\n        pass\n" ++
        "    with s(Exception):\n        work()\n" ++
        "    _ = [q := contextlib.suppress for _ in range(1)]\n" ++
        "    with q(Exception):\n        work()\n" ++
        "    if (c := contextlib):\n        pass\n" ++
        "    with c.suppress(Exception):\n        work()\n" ++
        "    if (r := suppress):\n        pass\n" ++
        "    with r(BaseException):\n        work()\n" ++
        "    with (inline := contextlib.suppress)(Exception):\n        work()\n" ++
        "    with (wrapped := contextlib.suppress(Exception)):\n        work()\n";

    const quiet = "import mylib\n\n\ndef run():\n" ++
        "    if (s := mylib.suppress):\n        pass\n" ++
        "    with s(Exception):\n        work()\n" ++
        "    with (inline := mylib.suppress)(Exception):\n        work()\n";

    try expect_count(.python, reported, 6);
    try testing.expect_quiet(@This(), .python, quiet);
}

test "a javascript or typescript return break or continue leaving finally is reported" {
    const source = "function f(items) {\n    outer: for (const item of items) {\n" ++
        "        try {\n            work(item);\n        } finally {\n" ++
        "            return true;\n        }\n        try {\n            work(item);\n" ++
        "        } finally {\n            break;\n        }\n        try {\n" ++
        "            work(item);\n        } finally {\n            continue;\n        }\n" ++
        "        try {\n            work(item);\n        } finally {\n" ++
        "            for (const other of items) {\n                break outer;\n" ++
        "            }\n        }\n        try {\n            work(item);\n        } finally {\n" ++
        "            switch (item) {\n                case 1:\n                    continue;\n" ++
        "            }\n        }\n    }\n}\n";

    try testing.expect_anchors(@This(), .javascript, source, &.{
        .{ 6, 13 },
        .{ 11, 13 },
        .{ 16, 13 },
        .{ 22, 17 },
        .{ 30, 21 },
    });

    const typed = "function f(items: number[]): boolean {\n    for (const item of items) {\n" ++
        "        try {\n            work(item);\n        } finally {\n" ++
        "            return true;\n        }\n    }\n    return false;\n}\n";

    try testing.expect_anchors(@This(), .typescript, typed, &.{.{ 6, 13 }});
}

test "a javascript or typescript catch or nested exit inside finally is quiet" {
    const source = "function f(items) {\n    try {\n        work();\n    } catch {\n    }\n" ++
        "    try {\n        work();\n    } catch (error) {\n        return null;\n    }\n" ++
        "    try {\n        work();\n    } finally {\n        cleanup();\n" ++
        "        const helper = () => {\n            return 1;\n        };\n" ++
        "        function inner() {\n            return 2;\n        }\n" ++
        "        for (const item of items) {\n            if (item === 0) {\n" ++
        "                break;\n            }\n            continue;\n        }\n" ++
        "        switch (items.length) {\n            case 0:\n                break;\n" ++
        "        }\n        local: {\n            break local;\n        }\n" ++
        "        void helper;\n        void inner;\n    }\n}\n";

    try testing.expect_quiet(@This(), .javascript, source);
    try testing.expect_quiet(@This(), .typescript, source);
}

test "a javascript or typescript throw leaving finally is reported" {
    const source_javascript = "function f(flag) {\n    try {\n        g();\n    } finally {\n" ++
        "        throw new Error(\"cleanup failed\");\n    }\n    try {\n        g();\n" ++
        "    } finally {\n        try {\n            throw new Error(\"uncaught\");\n" ++
        "        } finally {\n            cleanup();\n        }\n    }\n    try {\n" ++
        "        g();\n    } finally {\n        try {\n" ++
        "            throw new Error(\"caught\");\n" ++
        "        } catch (err) {\n            throw err;\n        }\n    }\n    try {\n" ++
        "        g();\n    } finally {\n        if (flag) {\n            throw new Error();\n" ++
        "        }\n    }\n}\n";

    try testing.expect_anchors(@This(), .javascript, source_javascript, &.{
        .{ 5, 9 },
        .{ 11, 13 },
        .{ 22, 13 },
        .{ 29, 13 },
    });

    const source_typescript = "function f(): void {\n    try {\n        g();\n    } finally {\n" ++
        "        throw new Error(\"cleanup failed\");\n    }\n}\n";

    try testing.expect_anchors(@This(), .typescript, source_typescript, &.{.{ 5, 9 }});
}

test "a javascript throw caught inside finally or inside a nested scope is quiet" {
    const source_javascript = "function f() {\n    try {\n        g();\n    } finally {\n" ++
        "        try {\n            throw new Error(\"caught\");\n        } catch (x) {\n" ++
        "            log(x);\n        }\n        try {\n            try {\n" ++
        "                throw new Error(\"outer caught\");\n            } finally {\n" ++
        "                cleanup();\n            }\n        } catch (x) {\n" ++
        "            log(x);\n        }\n        const fn1 = () => {\n" ++
        "            throw new Error(\"nested\");\n        };\n        function fn2() {\n" ++
        "            throw new Error(\"nested\");\n        }\n        class Box {\n" ++
        "            run() {\n                throw new Error(\"nested\");\n            }\n" ++
        "        }\n        void fn1;\n        void fn2;\n        void Box;\n    }\n}\n";

    const python = "def f():\n    try:\n        g()\n    finally:\n" ++
        "        raise RuntimeError(\"cleanup failed\")\n";

    try testing.expect_quiet(@This(), .javascript, source_javascript);
    try testing.expect_quiet(@This(), .typescript, source_javascript);
    try testing.expect_quiet(@This(), .python, python);
}

test "a python handler or suppress naming a broad exception bound to a name is reported" {
    const reported = "from contextlib import suppress\n\nWide = Exception\n" ++
        "Broad = BaseException\nPair = (ValueError, Exception)\n\n" ++
        "try:\n    work()\nexcept Wide:\n    pass\n\n" ++
        "try:\n    work()\nexcept Broad:\n    pass\n\n" ++
        "try:\n    work()\nexcept Pair:\n    pass\n\n" ++
        "try:\n    work()\nexcept (KeyError, Wide):\n    pass\n\n" ++
        "with suppress(Wide):\n    work()\n\n" ++
        "def outer():\n    LocalWide = Exception\n\n    def inner():\n        try:\n" ++
        "            work()\n        except LocalWide:\n            pass\n";

    const quiet = "Narrow = ValueError\nRebound = Exception\nRebound = ValueError\n\n" ++
        "try:\n    work()\nexcept Narrow:\n    pass\n\n" ++
        "try:\n    work()\nexcept Rebound:\n    pass\n";

    try expect_count(.python, reported, 6);
    try testing.expect_quiet(@This(), .python, quiet);
}

test "TIGER-417 a constant kept in a global or nonlocal name records the failure" {
    const quiet = [_][]const u8{
        "failed = False\n" ++
            "def f():\n" ++
            "    global failed\n" ++
            "    try:\n" ++
            "        work()\n" ++
            "    except Exception:\n" ++
            "        failed = True\n",
        "def f():\n" ++
            "    failed = False\n" ++
            "    def g():\n" ++
            "        nonlocal failed\n" ++
            "        try:\n" ++
            "            work()\n" ++
            "        except Exception:\n" ++
            "            failed = True\n" ++
            "    g()\n" ++
            "    return failed\n",
        "failed = reason = None\n" ++
            "def f():\n" ++
            "    global failed, reason\n" ++
            "    try:\n" ++
            "        work()\n" ++
            "    except Exception:\n" ++
            "        failed, reason = True, \"work\"\n",
        "failed = False\n" ++
            "def f(ready):\n" ++
            "    if ready:\n" ++
            "        global failed\n" ++
            "    try:\n" ++
            "        work()\n" ++
            "    except Exception:\n" ++
            "        value = failed = True\n",
    };

    const loud = [_][]const u8{
        "failed = False\n" ++
            "def f():\n" ++
            "    try:\n" ++
            "        work()\n" ++
            "    except Exception:\n" ++
            "        failed = True\n",
        "failed = False\n" ++
            "def f():\n" ++
            "    global failed\n" ++
            "    def g():\n" ++
            "        try:\n" ++
            "            work()\n" ++
            "        except Exception:\n" ++
            "            failed = True\n" ++
            "    g()\n",
        "failed = False\n" ++
            "def f():\n" ++
            "    global failed\n" ++
            "    try:\n" ++
            "        work()\n" ++
            "    except Exception:\n" ++
            "        value = True\n",
        "failed = False\n" ++
            "def f():\n" ++
            "    global failed\n" ++
            "    try:\n" ++
            "        work()\n" ++
            "    except Exception:\n" ++
            "        return False\n",
    };

    for (quiet) |source| try testing.expect_quiet(@This(), .python, source);

    for (loud) |source| {
        errdefer std.debug.print("{s}\n", .{source});

        var findings = try testing.analyze(@This(), .python, source);
        defer findings.deinit();

        try std.testing.expectEqual(1, findings.count());
    }
}

test "TIGER-741 a suppress import with a fallback still reports" {
    const loud = [_][]const u8{
        "try:\n" ++
            "    from contextlib import suppress\n" ++
            "except ImportError:\n" ++
            "    from contextlib2 import suppress\n" ++
            "def run():\n" ++
            "    with suppress(Exception):\n" ++
            "        work()\n",
        "try:\n" ++
            "    from contextlib import suppress\n" ++
            "except ImportError:\n" ++
            "    suppress = None\n" ++
            "def run():\n" ++
            "    with suppress(Exception):\n" ++
            "        work()\n",
        "import sys\n" ++
            "if sys.version_info >= (3, 4):\n" ++
            "    from contextlib import suppress as quiet\n" ++
            "else:\n" ++
            "    from contextlib2 import suppress as quiet\n" ++
            "with quiet(Exception):\n" ++
            "    work()\n",
        "try:\n" ++
            "    import contextlib\n" ++
            "except ImportError:\n" ++
            "    import contextlib2 as contextlib\n" ++
            "hush = contextlib.suppress\n" ++
            "with hush(Exception):\n" ++
            "    work()\n",
    };

    const quiet = [_][]const u8{
        "from contextlib import suppress\n" ++
            "from mylib import suppress\n" ++
            "with suppress(Exception):\n" ++
            "    work()\n",
        "try:\n" ++
            "    from contextlib2 import suppress\n" ++
            "except ImportError:\n" ++
            "    from mylib import suppress\n" ++
            "with suppress(Exception):\n" ++
            "    work()\n",
        "from .contextlib import suppress\n" ++
            "with suppress(Exception):\n" ++
            "    work()\n",
    };

    for (quiet) |source| try testing.expect_quiet(@This(), .python, source);

    for (loud) |source| {
        errdefer std.debug.print("{s}\n", .{source});

        var findings = try testing.analyze(@This(), .python, source);
        defer findings.deinit();

        try std.testing.expectEqual(1, findings.count());
    }
}

test "TIGER-1904 a private python name of an outer scope records the failure" {
    const recorded =
        \\class A:
        \\    def run(self, items):
        \\        global __cache
        \\        try:
        \\            items()
        \\        except Exception:
        \\            __cache = None
        \\
        \\    def walk(self, items):
        \\        __failed = False
        \\
        \\        def visit():
        \\            nonlocal __failed
        \\            try:
        \\                items()
        \\            except Exception:
        \\                __failed = True
        \\
        \\        visit()
        \\        return __failed
        \\
    ;

    const local =
        \\class A:
        \\    def run(self, items):
        \\        try:
        \\            items()
        \\        except Exception:
        \\            __cache = None
        \\
    ;

    try testing.expect_mangled_alike(@This(), recorded, 0);
    try testing.expect_mangled_alike(@This(), local, 1);
}
