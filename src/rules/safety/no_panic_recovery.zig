const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const python_suppress = @import("python_suppress.zig");
const safety = @import("../safety.zig");
const scan = scylla.scan;
const testing = @import("../testing.zig");
const Context = @import("../context.zig");
const Fact = scylla.Front.Fact;
const JsView = scylla.javascript.View;
const PythonView = scylla.python.View;
const Rule = scylla.Rule;
const Sink = scylla.rule.Sink;
const Span = scylla.Span;
const TestScope = @import("../test_scope.zig");
const Token = scylla.Token;

const Clause = struct {
    end: u32,
    start: u32,
};

const EmitterKind = enum {
    domain,
    process,
};

const EscapeFrame = struct {
    loop_depth: u32,
    try_depth: u32,
    view: PythonView,
};

const JsBindingInit = struct {
    property: ?[]const u8,
    value: JsView,
};

const MemberAccess = struct {
    name: []const u8,
    object: JsView,
    span: Span,
};

pub const rule: Rule = .{
    .citations = &.{
        .{
            .standard = "TigerStyle",
            .text = "\"Assertions detect programmer errors. Unlike operating errors, which are " ++
                "expected and which must be handled, assertion failures are unexpected. The " ++
                "only correct way to handle corrupt code is to crash.\"",
        },
        .{
            .standard = "NASA",
            .text = "NASA P10 Rule 1: \"Restrict all code to very simple control flow " ++
                "constructs\" and \"do not use goto statements, setjmp or longjmp constructs, " ++
                "and direct or indirect recursion.\"",
        },
    },
    .code = "TS052",
    .default_on = true,
    .description = "A crash stays a crash, because a recovered panic runs on from state the " ++
        "program has already proven wrong.",
    .explanation = "",
    .fix_title = "",
    .fixable = .never,
    .group = .stable,
    .name = "no-panic-recovery",
    .severity = .@"error",
    .summary = "A panic must not be recovered from; corrupt state has to crash",
    .url = "",
};

const alias_depth_max: u32 = 8;

const assertion_message = "the handler catches an assertion failure; a failed assertion has to " ++
    "crash";

const binding_word = "as";
const broad_except_names = [_][]const u8{ "BaseException", "Exception" };
const capture_callback_name = "setUncaughtExceptionCaptureCallback";
const catch_unwind_name = "catch_unwind";
const domain_create_names = [_][]const u8{ "create", "createDomain" };
const domain_event_name = "error";
const domain_module_names = [_][]const u8{ "domain", "node:domain" };
const event_name_bytes_max: u32 = 128;
const global_event_listener_name = "addEventListener";
const global_event_names = [_][]const u8{ "error", "unhandledrejection" };
const global_host_names = [_][]const u8{ "globalThis", "self", "window" };
const global_process_hosts = [_][]const u8{ "global", "globalThis" };
const global_property_names = [_][]const u8{ "onerror", "onunhandledrejection" };
const js_default_member = "default";
const js_require_name = "require";
const js_string_stack_max: u32 = 32;
const js_string_steps_max: u32 = 64;
const listener_chain_max: u32 = 16;

const listener_names = [_][]const u8{
    "addListener",
    "on",
    "once",
    "prependListener",
    "prependOnceListener",
};

const paren_peel_max: u32 = 32;

const process_chain_names = [_][]const u8{
    "addListener",
    "off",
    "on",
    "once",
    "prependListener",
    "prependOnceListener",
    "removeAllListeners",
    "removeListener",
    "setMaxListeners",
};

const process_event_names = [_][]const u8{ "uncaughtException", "unhandledRejection" };
const process_host_name = "process";
const process_module_names = [_][]const u8{ "node:process", "process" };
const recovery_message = "the handler intercepts an uncaught error; corrupt state has to crash";
const pattern_depth_max: u32 = 16;
const reraise_depth_max: u32 = 64;
const reraise_steps_max: u32 = 256;
const try_walk_steps_max: u32 = 512;
const turbofish_tokens_max: u32 = 64;

pub fn run(context: *const Context, sink: *Sink) void {
    assert(context.tokens.len <= std.math.maxInt(u32));
    assert(context.source.len <= std.math.maxInt(u32));

    calls_report(context, sink);
    handlers_report(context, sink);
    listeners_report(context, sink);
    suppressions_report(context, sink);
}

fn calls_report(context: *const Context, sink: *Sink) void {
    const names = context.conventions.recovery_call_names;
    if (names.len == 0) return;

    assert(names.len > 0);

    switch (context.front.language) {
        .go => go_calls_report(context, sink, names),
        .rust => rust_calls_report(context, sink),
        else => {},
    }
}

fn go_calls_report(context: *const Context, sink: *Sink, names: []const []const u8) void {
    assert(context.front.language == .go);
    assert(names.len > 0);

    for (context.tokens, 0..) |token, position| {
        const index: u32 = @intCast(position);

        if (token.kind != .identifier) continue;
        if (!scan.word_listed(names, context.text(token))) continue;

        const next = context.significant_after(index) orelse continue;
        if (!context.tokens[next].is_punctuation(.paren_open)) continue;
        if (go_recover_owned(context, index)) continue;
        if (go_in_interface_type(context, token.offset)) continue;
        if (TestScope.holds(context, token.offset)) continue;

        sink.report(token.span(), "the panic is recovered from; corrupt state has to crash");
    }
}

fn go_recover_owned(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);
    assert(context.front.language == .go);

    const previous = context.significant_before(index) orelse return false;
    const before = context.tokens[previous];

    if (before.is_punctuation(.dot)) return true;
    if (before.is_keyword(.function)) return true;
    if (!before.is_punctuation(.paren_close)) return false;

    const open = context.pairs.partner_of(previous) orelse return false;
    const before_open = context.significant_before(open) orelse return false;
    return context.tokens[before_open].is_keyword(.function);
}

fn go_in_interface_type(context: *const Context, offset: u32) bool {
    assert(context.front.language == .go);
    assert(offset <= context.source.len);

    for (0..context.front.node_count()) |position| {
        const view = context.view(@intCast(position)).go;
        if (view.kind() != .interface_type) continue;
        if (view.span().contains(offset)) return true;
    }

    return false;
}

fn rust_calls_report(context: *const Context, sink: *Sink) void {
    assert(context.front.language == .rust);
    assert(context.tokens.len <= std.math.maxInt(u32));

    const declares_method = rust_file_declares_catch_unwind_method(context);

    for (context.tokens, 0..) |token, position| {
        const index: u32 = @intCast(position);

        if (token.kind != .identifier) continue;
        if (!rust_is_call_site(context, index)) continue;

        const previous = context.significant_before(index);

        if (previous) |held| {
            if (context.tokens[held].is_keyword(.function)) continue;
        }

        const is_method = if (previous) |held|
            context.tokens[held].is_punctuation(.dot)
        else
            false;

        if (is_method) {
            if (declares_method) continue;
            if (!std.mem.eql(u8, context.text(token), catch_unwind_name)) continue;
        } else {
            const direct = std.mem.eql(u8, context.text(token), catch_unwind_name);

            if (!direct) {
                if (!rust_is_catch_unwind_use_alias(context, token)) continue;
            }
        }

        if (TestScope.holds(context, token.offset)) continue;

        sink.report(token.span(), "the panic is recovered from; corrupt state has to crash");
    }
}

fn rust_file_declares_catch_unwind_method(context: *const Context) bool {
    assert(context.front.language == .rust);
    assert(context.front.node_count() <= std.math.maxInt(u32));

    var functions = context.views(.function);

    for (0..functions.remaining) |_| {
        const view = functions.next() orelse break;
        const kind = view.rust.kind();

        if (kind != .impl_item_fn) {
            if (kind != .trait_item_fn) continue;
        }

        const function = view.rust.as_function() orelse continue;
        const name_token = function.name_token() orelse continue;
        if (std.mem.eql(u8, context.front_text(name_token), catch_unwind_name)) return true;
    }

    return false;
}

fn rust_is_call_site(context: *const Context, index: u32) bool {
    assert(context.front.language == .rust);
    assert(index < context.tokens.len);

    const next = context.significant_after(index) orelse return false;
    const tokens = context.tokens;

    if (tokens[next].is_punctuation(.paren_open)) return true;
    if (!context.is_path_separator(tokens[next])) return false;

    const open = context.significant_after(next) orelse return false;
    if (!std.mem.eql(u8, context.text(tokens[open]), "<")) return false;

    var depth: u32 = 1;
    var cursor = open;

    for (0..turbofish_tokens_max) |_| {
        cursor = context.significant_after(cursor) orelse return false;

        const text = context.text(tokens[cursor]);

        if (std.mem.eql(u8, text, "<")) {
            depth += 1;
        } else if (std.mem.eql(u8, text, ">")) {
            depth -= 1;
        } else if (std.mem.eql(u8, text, ">>")) {
            depth -|= 2;
        } else {}

        if (depth == 0) {
            const after = context.significant_after(cursor) orelse return false;
            return tokens[after].is_punctuation(.paren_open);
        }
    }

    return false;
}

fn rust_is_catch_unwind_use_alias(context: *const Context, token: Token) bool {
    assert(context.front.language == .rust);
    assert(token.end() <= context.source.len);

    const bindings = context.front.bindings();
    const reference = bindings.reference_bound_named(token.span()) orelse return false;
    const bound = bindings.reference_at(reference).resolution.bound;
    var facts = context.facts_of(bound);

    for (0..context.front.facts().len) |_| {
        const fact = facts.next() orelse return false;

        if (fact.kind != .import_named) {
            if (fact.kind != .reexport) continue;
        }

        const remote = fact.remote_span() orelse continue;
        if (std.mem.eql(u8, context.span_text(remote), catch_unwind_name)) return true;
    }

    return false;
}

fn handlers_report(context: *const Context, sink: *Sink) void {
    const names = context.conventions.recovery_except_names;
    if (names.len == 0) return;

    assert(names.len > 0);
    assert(context.front.language == .python);

    var tries = context.views(.@"try");

    for (0..tries.remaining) |_| {
        const statement = tries.next() orelse break;

        try_handlers_report(context, sink, statement.python);
    }
}

fn try_handlers_report(context: *const Context, sink: *Sink, statement: PythonView) void {
    assert(statement.kind() == .@"try" or statement.kind() == .try_star);
    assert(context.conventions.recovery_except_names.len > 0);

    const body = statement.child_first_of(.block);
    const has_assert = if (body) |block| try_block_has_assert(context, block) else false;
    var handlers = statement.children_of(.except_handler);
    var intercepted = false;

    for (0..handlers.remaining) |_| {
        const handler = handlers.next() orelse break;
        const keyword = context.lexer_index_at(handler.span().offset) orelse continue;
        if (!context.tokens[keyword].is_keyword(.except)) continue;

        const clause = clause_of(context, keyword);
        const handler_body = handler.child_first_of(.block);
        const reraises = if (handler_body) |held| block_always_reraises(context, held) else false;

        if (matching_exception_first(
            context,
            clause,
            context.conventions.recovery_except_names,
        )) |offset| {
            intercepted = true;

            if (!reraises) {
                const held = context.tokens[offset];

                if (!TestScope.holds(context, held.offset)) {
                    sink.report(held.span(), assertion_message);
                }
            }

            continue;
        }

        const anchor = broad_anchor_of(context, keyword, clause) orelse continue;
        const already_intercepted = intercepted;
        intercepted = true;

        if (already_intercepted) continue;
        if (!has_assert) continue;
        if (reraises) continue;
        if (TestScope.holds(context, anchor.offset)) continue;

        sink.report(anchor, assertion_message);
    }
}

fn try_block_has_assert(context: *const Context, root: PythonView) bool {
    assert(root.kind() == .block);
    assert(context.front.language == .python);

    var stack: [reraise_depth_max]PythonView = undefined;
    var count: u32 = 1;

    stack[0] = root;

    for (0..try_walk_steps_max) |_| {
        if (count == 0) return false;

        count -= 1;

        const current = stack[count];

        switch (current.kind()) {
            .assert => return true,
            .async_function_def, .class_def, .function_def, .lambda => continue,
            .@"try", .try_star => {
                if (!push_nested_try(context, &stack, &count, current)) return false;
            },
            .async_with, .with => {
                if (with_swallows_assertions(context, current)) continue;
                if (!push_assert_children(&stack, &count, current)) return false;
            },
            .async_for,
            .block,
            .else_clause,
            .except_handler,
            .finally_clause,
            .@"for",
            .@"if",
            .match,
            .match_case,
            .@"while",
            => {
                if (!push_assert_children(&stack, &count, current)) return false;
            },
            else => {},
        }
    }

    return false;
}

fn push_nested_try(
    context: *const Context,
    stack: *[reraise_depth_max]PythonView,
    count: *u32,
    statement: PythonView,
) bool {
    assert(count.* <= reraise_depth_max);
    assert(statement.kind() == .@"try" or statement.kind() == .try_star);

    const swallowed = try_swallows_assertions(context, statement);
    var children = statement.children();

    for (0..statement.node_count()) |_| {
        const child = children.next() orelse break;

        if (swallowed) {
            if (child.kind() == .block) continue;
        }

        if (count.* == reraise_depth_max) return false;

        stack[count.*] = child;
        count.* += 1;
    }

    return true;
}

fn push_assert_children(
    stack: *[reraise_depth_max]PythonView,
    count: *u32,
    view: PythonView,
) bool {
    assert(count.* <= reraise_depth_max);
    assert(view.node < view.node_count());

    var children = view.children();

    for (0..view.node_count()) |_| {
        const child = children.next() orelse break;

        switch (child.kind()) {
            .assert,
            .async_for,
            .async_with,
            .block,
            .else_clause,
            .except_handler,
            .finally_clause,
            .@"for",
            .@"if",
            .match,
            .match_case,
            .@"try",
            .try_star,
            .@"while",
            .with,
            => {
                if (count.* == reraise_depth_max) return false;

                stack[count.*] = child;
                count.* += 1;
            },
            else => {},
        }
    }

    return true;
}

fn try_swallows_assertions(context: *const Context, statement: PythonView) bool {
    assert(statement.kind() == .@"try" or statement.kind() == .try_star);
    assert(context.conventions.recovery_except_names.len > 0);

    var handlers = statement.children_of(.except_handler);

    for (0..handlers.remaining) |_| {
        const handler = handlers.next() orelse break;
        const keyword = context.lexer_index_at(handler.span().offset) orelse continue;
        if (!context.tokens[keyword].is_keyword(.except)) continue;

        const clause = clause_of(context, keyword);
        const catches_explicit = matching_exception_first(
            context,
            clause,
            context.conventions.recovery_except_names,
        ) != null;

        if (!catches_explicit) {
            if (broad_anchor_of(context, keyword, clause) == null) continue;
        }

        const body = handler.child_first_of(.block) orelse return true;
        return !block_always_reraises(context, body);
    }

    return false;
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

fn broad_anchor_of(context: *const Context, keyword: u32, clause: Clause) ?Span {
    assert(keyword < context.tokens.len);
    assert(clause.start <= clause.end);

    if (clause.start == clause.end) {
        if (keyword + 1 < context.tokens.len) {
            if (context.tokens[keyword + 1].is_punctuation(.colon)) {
                return context.tokens[keyword].span();
            }
        }

        return null;
    }

    const offset = matching_exception_first(context, clause, &broad_except_names) orelse {
        return null;
    };

    return context.tokens[offset].span();
}

fn matching_exception_first(
    context: *const Context,
    clause: Clause,
    names: []const []const u8,
) ?u32 {
    assert(clause.start <= clause.end);
    assert(clause.end <= context.tokens.len);
    assert(names.len > 0);

    for (clause.start..clause.end) |position| {
        const offset: u32 = @intCast(position);

        if (names_exception(context, clause, offset, names)) {
            assert(offset >= clause.start);
            assert(offset < clause.end);

            return offset;
        }
    }

    return null;
}

fn with_swallows_assertions(context: *const Context, statement: PythonView) bool {
    assert(statement.kind() == .with or statement.kind() == .async_with);
    assert(context.conventions.recovery_except_names.len > 0);

    var items = statement.children_of(.with_item);

    for (0..items.remaining) |_| {
        const item = items.next() orelse break;
        const call = python_suppress.suppress_call_of(context, item) orelse continue;
        const open_position = call.token_first(.paren_open) orelse continue;
        const open = context.lexer_index_at(call.token_at(open_position).offset) orelse continue;
        const close = context.pairs.partner_of(open) orelse continue;
        if (close <= open + 1) continue;

        const clause: Clause = .{ .end = close, .start = open + 1 };

        if (matching_exception_first(
            context,
            clause,
            context.conventions.recovery_except_names,
        ) != null) {
            return true;
        }

        if (matching_exception_first(context, clause, &broad_except_names) != null) return true;
    }

    return false;
}

fn names_exception(
    context: *const Context,
    clause: Clause,
    offset: u32,
    names: []const []const u8,
) bool {
    assert(clause.start <= offset);
    assert(offset < clause.end);
    assert(names.len > 0);

    const matched = safety.python_clause_token_matches(
        context,
        .{ .end = clause.end, .start = clause.start },
        offset,
        names,
    );

    return matched != .none;
}

fn block_always_reraises(context: *const Context, root: PythonView) bool {
    assert(context.front.language == .python);
    assert(root.kind() == .block);

    var pending: [reraise_depth_max]PythonView = undefined;
    var count: u32 = 1;

    pending[0] = root;

    for (0..reraise_steps_max) |_| {
        if (count == 0) return true;

        count -= 1;

        const current = pending[count];

        switch (current.kind()) {
            .block => {
                if (!block_step(current, &pending, &count)) return false;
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
                if (!try_step(current, &pending, &count)) return false;
            },
            else => return false,
        }
    }

    return false;
}

fn block_step(
    block: PythonView,
    pending: *[reraise_depth_max]PythonView,
    count: *u32,
) bool {
    assert(block.kind() == .block);
    assert(count.* <= reraise_depth_max);

    var statements = block.children();

    for (0..block.node_count()) |_| {
        const statement = statements.next() orelse return false;

        switch (statement.kind()) {
            .raise => return statement.child_first() == null,
            .@"break", .@"continue", .@"return" => return false,
            else => {
                if (statements.current == null) return push_pending(pending, count, statement);
                if (escapes_without_reraise(statement)) return false;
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
    var is_exhaustive = false;

    for (0..statement.node_count()) |_| {
        const case = cases.next() orelse return is_exhaustive;
        const body = case.child_first_of(.block) orelse return false;
        if (!push_pending(pending, count, body)) return false;

        is_exhaustive = matches_everything(case);
    }

    return false;
}

fn matches_everything(case: PythonView) bool {
    assert(case.kind() == .match_case);
    assert(case.node < case.node_count());

    if (case.children().count() > 2) return false;

    var pattern = case.child_first() orelse return false;

    for (0..pattern_depth_max) |_| {
        switch (pattern.kind()) {
            .match_as => pattern = pattern.child_first() orelse return true,
            .match_or => pattern = pattern.children().last() orelse return false,
            .parenthesized => pattern = pattern.child_first() orelse return false,
            else => return false,
        }
    }

    return false;
}

fn try_step(
    statement: PythonView,
    pending: *[reraise_depth_max]PythonView,
    count: *u32,
) bool {
    assert(statement.kind() == .@"try" or statement.kind() == .try_star);
    assert(count.* <= reraise_depth_max);

    if (statement.child_first_of(.finally_clause)) |clause| {
        const finally_block = clause.child_first_of(.block) orelse return false;
        if (block_directly_reraises(finally_block)) return true;
        if (escapes_without_reraise(finally_block)) return false;
    }

    const body = statement.child_first_of(.block) orelse return false;

    if (statement.child_first_of(.else_clause)) |alternate| {
        if (escapes_without_reraise(body)) return false;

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

fn block_directly_reraises(block: PythonView) bool {
    assert(block.kind() == .block);
    assert(block.node < block.node_count());

    var statements = block.children();

    for (0..block.node_count()) |_| {
        const statement = statements.next() orelse return false;

        switch (statement.kind()) {
            .raise => return statement.child_first() == null,
            .@"break", .@"continue", .@"return" => return false,
            else => if (escapes_without_reraise(statement)) return false,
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
        if (python_suppress.suppress_call_of(context, item) != null) return true;
    }

    return false;
}

fn escapes_without_reraise(root: PythonView) bool {
    assert(root.node < root.node_count());
    assert(root.kind().is_node());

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
                if (entry.view.child_first() != null) return true;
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

fn listeners_report(context: *const Context, sink: *Sink) void {
    const names = context.conventions.recovery_event_names;
    if (names.len == 0) return;

    assert(names.len > 0);
    assert(context.front.language == .javascript or context.front.language == .typescript);

    for (0..context.front.node_count()) |position| {
        const view = context.view(@intCast(position)).javascript;

        switch (view.kind()) {
            .call_expression => javascript_call_report(context, sink, view),
            .assignment_expression, .augmented_assignment_expression => {
                javascript_assignment_report(context, sink, view);
            },
            else => {},
        }
    }
}

fn javascript_call_report(context: *const Context, sink: *Sink, call_node: JsView) void {
    assert(call_node.kind() == .call_expression);
    assert(call_node.index() < call_node.node_count());

    if (js_is_inner_process_chain(context, call_node)) return;

    const call = call_node.as_call() orelse return;
    const callee = js_unwrap_expression(call.callee() orelse return);

    if (callee.kind() == .identifier_node) {
        javascript_bare_listener_report(context, sink, call, callee);

        return;
    }

    var member_buffer: [event_name_bytes_max]u8 = undefined;
    const access = js_member_access(context, callee, &member_buffer) orelse return;

    if (js_is_process_receiver(context, access.object)) {
        javascript_emitter_chain_report(context, sink, call_node, .process);

        return;
    }

    if (js_is_domain_receiver(context, access.object)) {
        javascript_emitter_chain_report(context, sink, call_node, .domain);

        return;
    }

    if (!js_is_global_host(context, access.object)) return;
    if (!std.mem.eql(u8, access.name, global_event_listener_name)) return;

    var arguments = call.arguments();
    const first = js_unwrap_expression(arguments.next() orelse return);
    var event_buffer: [event_name_bytes_max]u8 = undefined;
    const event = js_resolve_static_string(context, first, &event_buffer) orelse return;
    if (!scan.word_in(&global_event_names, event)) return;
    if (TestScope.holds(context, first.span().offset)) return;

    sink.report(first.span(), recovery_message);
}

fn javascript_bare_listener_report(
    context: *const Context,
    sink: *Sink,
    call: scylla.javascript.Call,
    callee: JsView,
) void {
    assert(callee.kind() == .identifier_node);
    assert(callee.span().end() <= context.source.len);

    if (!std.mem.eql(u8, callee.text(context.source), global_event_listener_name)) return;
    if (js_bound_of_ident(context, callee) != null) return;

    var arguments = call.arguments();
    const first = js_unwrap_expression(arguments.next() orelse return);
    var event_buffer: [event_name_bytes_max]u8 = undefined;
    const event = js_resolve_static_string(context, first, &event_buffer) orelse return;
    if (!scan.word_in(&global_event_names, event)) return;
    if (TestScope.holds(context, first.span().offset)) return;

    sink.report(first.span(), recovery_message);
}

fn javascript_emitter_chain_report(
    context: *const Context,
    sink: *Sink,
    outer: JsView,
    kind: EmitterKind,
) void {
    assert(outer.kind() == .call_expression);
    assert(outer.index() < outer.node_count());

    var chain: [listener_chain_max]JsView = undefined;
    var count: u32 = 0;
    var current = outer;

    for (0..listener_chain_max) |_| {
        if (current.kind() != .call_expression) break;

        const call = current.as_call() orelse break;
        const callee = js_unwrap_expression(call.callee() orelse break);
        var member_buffer: [event_name_bytes_max]u8 = undefined;
        const access = js_member_access(context, callee, &member_buffer) orelse break;

        chain[count] = current;
        count += 1;

        const next = js_unwrap_expression(access.object);
        if (next.kind() != .call_expression) break;

        if (kind == .process) {
            if (js_call_is_require_module(context, next, &process_module_names)) break;
        }

        if (kind == .domain) {
            if (js_call_is_domain_create(context, next)) break;
        }

        current = next;
    }

    for (0..count) |step| {
        const entry = chain[count - 1 - step];

        switch (kind) {
            .process => javascript_process_call_report(context, sink, entry),
            .domain => javascript_domain_call_report(context, sink, entry),
        }
    }
}

fn javascript_process_call_report(context: *const Context, sink: *Sink, call_node: JsView) void {
    assert(call_node.kind() == .call_expression);
    assert(call_node.index() < call_node.node_count());

    const call = call_node.as_call() orelse return;
    const callee = js_unwrap_expression(call.callee() orelse return);
    var member_buffer: [event_name_bytes_max]u8 = undefined;
    const access = js_member_access(context, callee, &member_buffer) orelse return;
    var arguments = call.arguments();
    const first = js_unwrap_expression(arguments.next() orelse return);

    if (scan.word_in(&listener_names, access.name)) {
        var event_buffer: [event_name_bytes_max]u8 = undefined;
        const event = js_resolve_static_string(context, first, &event_buffer) orelse return;
        if (!scan.word_in(&process_event_names, event)) return;
        if (TestScope.holds(context, first.span().offset)) return;

        sink.report(first.span(), recovery_message);

        return;
    }

    if (!std.mem.eql(u8, access.name, capture_callback_name)) return;
    if (first.kind() == .null) return;
    if (first.kind() == .undefined) return;
    if (TestScope.holds(context, access.span.offset)) return;

    sink.report(access.span, recovery_message);
}

fn javascript_domain_call_report(context: *const Context, sink: *Sink, call_node: JsView) void {
    assert(call_node.kind() == .call_expression);
    assert(call_node.index() < call_node.node_count());

    const call = call_node.as_call() orelse return;
    const callee = js_unwrap_expression(call.callee() orelse return);
    var member_buffer: [event_name_bytes_max]u8 = undefined;
    const access = js_member_access(context, callee, &member_buffer) orelse return;
    if (!scan.word_in(&listener_names, access.name)) return;

    var arguments = call.arguments();
    const first = js_unwrap_expression(arguments.next() orelse return);
    var event_buffer: [event_name_bytes_max]u8 = undefined;
    const event = js_resolve_static_string(context, first, &event_buffer) orelse return;
    if (!std.mem.eql(u8, event, domain_event_name)) return;
    if (TestScope.holds(context, first.span().offset)) return;

    sink.report(first.span(), recovery_message);
}

fn js_is_inner_process_chain(context: *const Context, call_node: JsView) bool {
    assert(call_node.kind() == .call_expression);
    assert(call_node.index() < call_node.node_count());

    var current = call_node;

    for (0..paren_peel_max) |_| {
        const parent = current.parent() orelse return false;

        switch (parent.kind()) {
            .as_expression,
            .instantiation_expression,
            .non_null_expression,
            .parenthesized_expression,
            .satisfies_expression,
            .type_assertion,
            => current = parent,
            .member_expression, .subscript_expression => {
                const member = parent.as_member() orelse return false;
                const object = member.object() orelse return false;
                if (object.index() != current.index()) return false;

                const enclosing = parent.parent() orelse return false;
                if (enclosing.kind() != .call_expression) return false;

                const enclosing_call = enclosing.as_call() orelse return false;
                const callee = js_unwrap_expression(enclosing_call.callee() orelse return false);
                if (callee.index() != parent.index()) return false;

                var member_buffer: [event_name_bytes_max]u8 = undefined;
                const access = js_member_access(context, callee, &member_buffer) orelse
                    return false;
                if (std.mem.eql(u8, access.name, capture_callback_name)) return true;
                return scan.word_in(&process_chain_names, access.name);
            },
            else => return false,
        }
    }

    return false;
}

fn javascript_assignment_report(context: *const Context, sink: *Sink, node: JsView) void {
    assert(node.span().end() <= context.source.len);

    const kind = node.kind();

    assert(kind == .assignment_expression or kind == .augmented_assignment_expression);

    if (kind == .augmented_assignment_expression) {
        if (!js_is_logical_assignment(node)) return;
    }

    const lhs = js_unwrap_expression(node.child_first() orelse return);

    if (lhs.kind() == .identifier_node) {
        if (!scan.word_in(&global_property_names, lhs.text(context.source))) return;
        if (js_bound_of_ident(context, lhs) != null) return;
        if (TestScope.holds(context, lhs.span().offset)) return;

        sink.report(lhs.span(), recovery_message);

        return;
    }

    var member_buffer: [event_name_bytes_max]u8 = undefined;
    const access = js_member_access(context, lhs, &member_buffer) orelse return;
    if (!js_is_global_host(context, access.object)) return;
    if (!scan.word_in(&global_property_names, access.name)) return;
    if (TestScope.holds(context, access.span.offset)) return;

    sink.report(access.span, recovery_message);
}

fn js_is_logical_assignment(node: JsView) bool {
    assert(node.kind() == .augmented_assignment_expression);
    assert(node.index() < node.node_count());

    var positions = node.positions();

    for (0..node.token_end() - node.token_start() + 1) |_| {
        const position = positions.next() orelse return false;

        switch (node.token_kind(position)) {
            .ampersand_ampersand_equal, .bar_bar_equal, .question_question_equal => return true,
            else => {},
        }
    }

    return false;
}

fn js_unwrap_expression(root: JsView) JsView {
    assert(root.index() < root.node_count());

    var current = root;

    for (0..paren_peel_max) |_| {
        switch (current.kind()) {
            .as_expression,
            .instantiation_expression,
            .non_null_expression,
            .parenthesized_expression,
            .satisfies_expression,
            => current = current.child_first() orelse break,
            .type_assertion => {
                var children = current.children();
                _ = children.next() orelse break;
                current = children.next() orelse break;
            },
            else => break,
        }
    }

    assert(current.index() >= root.index());

    return current;
}

fn js_member_access(
    context: *const Context,
    node: JsView,
    buffer: *[event_name_bytes_max]u8,
) ?MemberAccess {
    assert(node.index() < node.node_count());
    assert(context.source.len <= std.math.maxInt(u32));

    const member = node.as_member() orelse return null;
    const object = member.object() orelse return null;
    const property = member.property() orelse return null;

    if (node.kind() == .member_expression) {
        switch (property.kind()) {
            .identifier_node, .property_identifier => return .{
                .name = property.text(context.source),
                .object = object,
                .span = property.span(),
            },
            else => return null,
        }
    }

    const key = js_unwrap_expression(property);
    const name = js_resolve_static_string(context, key, buffer) orelse return null;

    return .{
        .name = name,
        .object = object,
        .span = key.span(),
    };
}

fn js_static_string_text(context: *const Context, node: JsView) ?[]const u8 {
    assert(node.index() < node.node_count());
    assert(node.span().end() <= context.source.len);

    return switch (node.kind()) {
        .string_node => safety.unquoted(node.text(context.source)),
        .template_string => if (node.child_first_of(.template_substitution) == null)
            safety.unquoted(node.text(context.source))
        else
            null,
        else => null,
    };
}

fn js_resolve_static_string(
    context: *const Context,
    root: JsView,
    buffer: *[event_name_bytes_max]u8,
) ?[]const u8 {
    assert(root.index() < root.node_count());
    assert(context.source.len <= std.math.maxInt(u32));

    var stack: [js_string_stack_max]JsView = undefined;
    var count: u32 = 1;
    var length: u32 = 0;
    var aliases: u32 = 0;

    stack[0] = root;

    for (0..js_string_steps_max) |_| {
        if (count == 0) return buffer[0..length];

        count -= 1;

        const node = js_unwrap_expression(stack[count]);

        if (js_static_string_text(context, node)) |piece| {
            if (piece.len > buffer.len - length) return null;

            @memcpy(buffer[length..][0..piece.len], piece);
            length += @intCast(piece.len);

            continue;
        }

        if (node.kind() == .binary_expression) {
            if (node.holds(.plus)) {
                const left = node.child_at(0) orelse return null;
                const right = node.child_at(1) orelse return null;
                if (count + 2 > js_string_stack_max) return null;

                stack[count] = right;
                stack[count + 1] = left;
                count += 2;

                continue;
            }
        }

        if (node.kind() != .identifier_node) return null;
        if (aliases >= alias_depth_max) return null;

        aliases += 1;

        const bound = js_bound_of_ident(context, node) orelse return null;
        const init = js_binding_initializer(context, bound, true) orelse return null;
        if (init.property != null) return null;
        if (count == js_string_stack_max) return null;

        stack[count] = init.value;
        count += 1;
    }

    return null;
}

fn js_is_global_host(context: *const Context, expression: JsView) bool {
    assert(expression.index() < expression.node_count());
    assert(context.source.len <= std.math.maxInt(u32));

    const unwrapped = js_unwrap_expression(expression);
    if (unwrapped.kind() != .identifier_node) return false;
    return scan.word_in(&global_host_names, unwrapped.text(context.source));
}

fn js_is_process_receiver(context: *const Context, root: JsView) bool {
    assert(root.index() < root.node_count());
    assert(context.source.len <= std.math.maxInt(u32));

    var current = root;

    for (0..listener_chain_max) |_| {
        current = js_unwrap_expression(current);

        if (current.kind() == .identifier_node) return js_ident_is_process(context, current);
        if (js_expression_is_global_process(context, current)) return true;
        if (current.kind() != .call_expression) return false;
        if (js_call_is_require_module(context, current, &process_module_names)) return true;

        const call = current.as_call() orelse return false;
        const callee = js_unwrap_expression(call.callee() orelse return false);
        var member_buffer: [event_name_bytes_max]u8 = undefined;
        const access = js_member_access(context, callee, &member_buffer) orelse return false;
        if (!scan.word_in(&process_chain_names, access.name)) return false;

        current = access.object;
    }

    return false;
}

fn js_ident_is_process(context: *const Context, ident: JsView) bool {
    assert(ident.kind() == .identifier_node);
    assert(ident.span().end() <= context.source.len);

    const bound = js_bound_of_ident(context, ident) orelse {
        return std.mem.eql(u8, ident.text(context.source), process_host_name);
    };

    return js_binding_is_process(context, bound);
}

fn js_binding_is_process(context: *const Context, start_bound: u32) bool {
    assert(context.front.language == .javascript or context.front.language == .typescript);
    assert(start_bound < context.front.bindings().count());

    var current = start_bound;

    for (0..alias_depth_max) |_| {
        if (js_import_fact_for_binding(context, current)) |fact| {
            if (!scan.word_in(&process_module_names, context.span_text(fact.specifier))) {
                return false;
            }

            return js_fact_is_the_module(context, &fact);
        }

        const init = js_binding_initializer(context, current, true) orelse return false;
        const rhs = js_unwrap_expression(init.value);

        if (init.property) |property| {
            if (std.mem.eql(u8, property, process_host_name)) {
                return js_is_unbound_process_host(context, rhs);
            }

            return false;
        }

        if (js_expression_is_global_process(context, rhs)) return true;
        if (rhs.kind() == .call_expression) {
            return js_call_is_require_module(context, rhs, &process_module_names);
        }

        if (rhs.kind() != .identifier_node) return false;

        const next = js_bound_of_ident(context, rhs) orelse {
            return std.mem.eql(u8, rhs.text(context.source), process_host_name);
        };

        if (next == current) return false;

        current = next;
    }

    return false;
}

fn js_expression_is_global_process(context: *const Context, expression: JsView) bool {
    assert(expression.index() < expression.node_count());
    assert(context.source.len <= std.math.maxInt(u32));

    var member_buffer: [event_name_bytes_max]u8 = undefined;
    const access = js_member_access(context, expression, &member_buffer) orelse return false;
    if (!std.mem.eql(u8, access.name, process_host_name)) return false;
    return js_is_unbound_process_host(context, js_unwrap_expression(access.object));
}

fn js_is_unbound_process_host(context: *const Context, node: JsView) bool {
    assert(node.index() < node.node_count());
    assert(context.source.len <= std.math.maxInt(u32));

    if (node.kind() != .identifier_node) return false;
    if (js_bound_of_ident(context, node) != null) return false;
    return scan.word_in(&global_process_hosts, node.text(context.source));
}

fn js_is_domain_receiver(context: *const Context, root: JsView) bool {
    assert(root.index() < root.node_count());
    assert(context.source.len <= std.math.maxInt(u32));

    var current = root;

    for (0..listener_chain_max) |_| {
        current = js_unwrap_expression(current);

        if (current.kind() == .identifier_node) {
            const bound = js_bound_of_ident(context, current) orelse return false;
            if (js_binding_reassigned(context, bound)) return false;

            const init = js_binding_initializer(context, bound, false) orelse return false;
            if (init.property != null) return false;

            current = init.value;

            continue;
        }

        if (current.kind() != .call_expression) return false;
        if (js_call_is_domain_create(context, current)) return true;

        const call = current.as_call() orelse return false;
        const callee = js_unwrap_expression(call.callee() orelse return false);
        var member_buffer: [event_name_bytes_max]u8 = undefined;
        const access = js_member_access(context, callee, &member_buffer) orelse return false;
        if (!scan.word_in(&process_chain_names, access.name)) return false;

        current = access.object;
    }

    return false;
}

fn js_call_is_domain_create(context: *const Context, call_node: JsView) bool {
    assert(call_node.kind() == .call_expression);
    assert(call_node.index() < call_node.node_count());

    const call = call_node.as_call() orelse return false;
    const callee = js_unwrap_expression(call.callee() orelse return false);

    if (callee.kind() == .identifier_node) {
        const bound = js_bound_of_ident(context, callee) orelse return false;
        return js_binding_is_domain_factory(context, bound);
    }

    var member_buffer: [event_name_bytes_max]u8 = undefined;
    const access = js_member_access(context, callee, &member_buffer) orelse return false;
    if (!scan.word_in(&domain_create_names, access.name)) return false;
    return js_expression_is_domain_module(context, access.object);
}

fn js_binding_is_domain_factory(context: *const Context, start_bound: u32) bool {
    assert(context.front.language == .javascript or context.front.language == .typescript);
    assert(start_bound < context.front.bindings().count());

    var current = start_bound;

    for (0..alias_depth_max) |_| {
        if (js_import_fact_for_binding(context, current)) |fact| {
            if (!scan.word_in(&domain_module_names, context.span_text(fact.specifier))) {
                return false;
            }

            if (fact.kind != .import_named) return false;

            const remote = fact.remote_span() orelse return false;
            return scan.word_in(&domain_create_names, safety.unquoted(context.span_text(remote)));
        }

        if (js_binding_reassigned(context, current)) return false;

        const init = js_binding_initializer(context, current, false) orelse return false;
        const rhs = js_unwrap_expression(init.value);

        if (init.property) |property| {
            if (!scan.word_in(&domain_create_names, property)) return false;
            return js_expression_is_domain_module(context, rhs);
        }

        var member_buffer: [event_name_bytes_max]u8 = undefined;

        if (js_member_access(context, rhs, &member_buffer)) |access| {
            if (!scan.word_in(&domain_create_names, access.name)) return false;
            return js_expression_is_domain_module(context, access.object);
        }

        if (rhs.kind() != .identifier_node) return false;

        const next = js_bound_of_ident(context, rhs) orelse return false;
        if (next == current) return false;

        current = next;
    }

    return false;
}

fn js_expression_is_domain_module(context: *const Context, root: JsView) bool {
    assert(root.index() < root.node_count());
    assert(context.source.len <= std.math.maxInt(u32));

    var current = root;

    for (0..alias_depth_max) |_| {
        current = js_unwrap_expression(current);

        if (current.kind() == .call_expression) {
            return js_call_is_require_module(context, current, &domain_module_names);
        }

        if (current.kind() != .identifier_node) return false;

        const bound = js_bound_of_ident(context, current) orelse return false;

        if (js_import_fact_for_binding(context, bound)) |fact| {
            if (!scan.word_in(&domain_module_names, context.span_text(fact.specifier))) {
                return false;
            }

            return js_fact_is_the_module(context, &fact);
        }

        if (js_binding_reassigned(context, bound)) return false;

        const init = js_binding_initializer(context, bound, false) orelse return false;

        if (init.property) |property| {
            if (!std.mem.eql(u8, property, js_default_member)) return false;
        }

        current = init.value;
    }

    return false;
}

fn js_call_is_require_module(
    context: *const Context,
    call_node: JsView,
    modules: []const []const u8,
) bool {
    assert(call_node.kind() == .call_expression);
    assert(modules.len > 0);

    const call = call_node.as_call() orelse return false;
    const callee = js_unwrap_expression(call.callee() orelse return false);
    if (callee.kind() != .identifier_node) return false;
    if (!std.mem.eql(u8, callee.text(context.source), js_require_name)) return false;
    if (js_bound_of_ident(context, callee) != null) return false;

    var arguments = call.arguments();
    const first = js_unwrap_expression(arguments.next() orelse return false);
    if (arguments.next() != null) return false;

    const specifier = js_static_string_text(context, first) orelse return false;
    return scan.word_listed(modules, specifier);
}

fn js_bound_of_ident(context: *const Context, ident: JsView) ?u32 {
    assert(ident.kind() == .identifier_node);
    assert(ident.span().end() <= context.source.len);

    const bindings = context.front.bindings();
    const reference = bindings.reference_bound_named(ident.span()) orelse return null;

    return bindings.reference_at(reference).resolution.bound;
}

fn js_import_fact_for_binding(context: *const Context, bound: u32) ?Fact {
    assert(context.front.language == .javascript or context.front.language == .typescript);
    assert(bound < context.front.bindings().count());

    var facts = context.facts_of(bound);
    const fact = facts.next() orelse return null;

    return fact.*;
}

fn js_fact_is_the_module(context: *const Context, fact: *const Fact) bool {
    assert(context.front.language == .javascript or context.front.language == .typescript);
    assert(fact.specifier.end() <= context.source.len);

    if (fact.kind == .import_default) return true;
    if (fact.kind == .import_namespace) return true;
    if (fact.kind != .import_named) return false;

    const remote = fact.remote_span() orelse return false;
    return std.mem.eql(u8, safety.unquoted(context.span_text(remote)), js_default_member);
}

fn js_binding_reassigned(context: *const Context, bound: u32) bool {
    const bindings = context.front.bindings();

    assert(bound < bindings.count());
    assert(context.front.node_count() <= std.math.maxInt(u32));

    if (bindings.at(bound).class == .constant) return false;
    return context.writes().of(bound).len > 0;
}

fn js_binding_initializer(
    context: *const Context,
    bound: u32,
    require_const: bool,
) ?JsBindingInit {
    const bindings = context.front.bindings();

    assert(bound < bindings.count());
    assert(context.front.node_count() <= std.math.maxInt(u32));

    const binding = bindings.at(bound);

    if (require_const) {
        if (binding.class != .constant) return null;
    }

    if (binding.node >= context.front.node_count()) return null;

    const node = context.view(binding.node).javascript;
    const parent = node.parent() orelse return null;

    if (parent.kind() == .variable_declarator) {
        const declarator = parent.as_declarator() orelse return null;
        const target = declarator.target() orelse return null;
        if (target.index() != node.index()) return null;

        const value = declarator.value() orelse return null;
        return .{ .property = null, .value = value };
    }

    return js_destructured_binding_init(context, node);
}

fn js_destructured_binding_init(context: *const Context, node: JsView) ?JsBindingInit {
    assert(node.index() < node.node_count());
    assert(context.source.len <= std.math.maxInt(u32));

    var current = node;
    var property: ?[]const u8 = null;

    if (current.kind() == .shorthand_property_identifier_pattern) {
        property = current.text(context.source);

        if (current.parent()) |parent| {
            if (parent.kind() == .object_assignment_pattern) current = parent;
        }
    } else if (current.kind() == .identifier_node) {
        if (current.parent()) |parent| {
            if (parent.kind() == .assignment_pattern) current = parent;
        }

        const pair = current.parent() orelse return null;
        if (pair.kind() != .pair_pattern) return null;

        const key = pair.child_first() orelse return null;

        property = switch (key.kind()) {
            .identifier_node, .property_identifier => key.text(context.source),
            .string_node, .template_string => js_static_string_text(context, key),
            else => null,
        } orelse return null;

        current = pair;
    } else {
        return null;
    }

    const pattern = current.parent() orelse return null;
    if (pattern.kind() != .object_pattern) return null;

    const declarator_node = pattern.parent() orelse return null;
    if (declarator_node.kind() != .variable_declarator) return null;

    const declarator = declarator_node.as_declarator() orelse return null;
    const value = declarator.value() orelse return null;

    return .{ .property = property, .value = value };
}

fn suppressions_report(context: *const Context, sink: *Sink) void {
    const names = context.conventions.recovery_except_names;
    if (names.len == 0) return;

    assert(names.len > 0);
    assert(context.front.language == .python);

    var blocks = context.views(.block);

    for (0..blocks.remaining) |_| {
        const view = blocks.next() orelse break;
        const statement = view.python;

        switch (statement.kind()) {
            .async_with, .with => {},
            else => continue,
        }

        const body = statement.child_first_of(.block);
        const has_assert = if (body) |block| try_block_has_assert(context, block) else false;
        var items = statement.children_of(.with_item);

        for (0..items.remaining) |_| {
            const item = items.next() orelse break;
            const call = python_suppress.suppress_call_of(context, item) orelse continue;

            suppress_call_report(context, sink, call, &.{
                .has_assert = has_assert,
                .names = names,
            });
        }
    }
}

fn suppress_call_report(
    context: *const Context,
    sink: *Sink,
    call: PythonView,
    options: *const struct { has_assert: bool, names: []const []const u8 },
) void {
    assert(context.front.language == .python);
    assert(call.kind() == .call);
    assert(options.names.len > 0);

    const open_position = call.token_first(.paren_open) orelse return;
    const open = context.lexer_index_at(call.token_at(open_position).offset) orelse return;
    const close = context.pairs.partner_of(open) orelse return;
    if (close <= open + 1) return;

    const clause: Clause = .{ .end = close, .start = open + 1 };
    var reported_explicit = false;

    for (open + 1..close) |position| {
        const offset: u32 = @intCast(position);
        if (!names_exception(context, clause, offset, options.names)) continue;

        reported_explicit = true;

        const held = context.tokens[offset];
        if (TestScope.holds(context, held.offset)) continue;

        sink.report(
            held.span(),
            "the context manager suppresses an assertion failure; a failed assertion has " ++
                "to crash",
        );
    }

    if (reported_explicit) return;
    if (!options.has_assert) return;

    const broad_offset = matching_exception_first(context, clause, &broad_except_names) orelse {
        return;
    };

    const held = context.tokens[broad_offset];
    if (TestScope.holds(context, held.offset)) return;

    sink.report(
        held.span(),
        "the context manager suppresses an assertion failure; a failed assertion has to crash",
    );
}

test "a suppress below a comment line still recovers the failed assertion" {
    const source = "import contextlib\n\n\ndef run(work):\n    work()\n    # a note\n" ++
        "    with contextlib.suppress(AssertionError):\n        work()\n";

    try testing.expect_anchors(@This(), .python, source, &.{.{ 7, 30 }});
}

test "a suppress context manager that names AssertionError recovers the failed assertion" {
    const source = "import contextlib\nfrom contextlib import suppress\n\n\ndef run(work):\n" ++
        "    with contextlib.suppress(AssertionError):\n        work()\n" ++
        "    with suppress(KeyError, AssertionError):\n        work()\n" ++
        "    with suppress(KeyError):\n        work()\n";

    try testing.expect_anchors(@This(), .python, source, &.{ .{ 6, 30 }, .{ 8, 29 } });
}

test "a suppress context manager inside a parenthesized with recovers the failed assertion" {
    const source = "import contextlib\n\n\ndef run(path):\n    with (\n" ++
        "        open(path) as handle,\n        contextlib.suppress(AssertionError),\n" ++
        "    ):\n        handle.read()\n";

    try testing.expect_anchors(@This(), .python, source, &.{.{ 7, 29 }});
}

test "a recovery inside a test checks the failure it expects" {
    const source = "import unittest\nfrom contextlib import suppress\n\n\n" ++
        "class FiresTests(unittest.TestCase):\n    def test_fires(self):\n" ++
        "        with suppress(AssertionError):\n            self.check()\n" ++
        "        try:\n            self.check()\n        except AssertionError:\n" ++
        "            pass\n";

    try testing.expect_quiet(@This(), .python, source);
}

test "an AssertionError handler that raises again is quiet" {
    const source = "def process(order):\n    try:\n        assert order.count > 0\n" ++
        "        work(order)\n    except AssertionError:\n        raise\n" ++
        "    except Exception as error:\n        print(error)\n\n\ndef cleanup():\n    try:\n" ++
        "        work()\n    except AssertionError:\n        rollback()\n        raise\n";

    try testing.expect_quiet(@This(), .python, source);
}

test "TIGER-424 a match statement that reraises in every case crashes" {
    const head = "def run(order, value):\n    try:\n        work(order)\n" ++
        "    except AssertionError:\n        match value:\n" ++
        "            case 1:\n                log(1)\n                raise\n";

    const captured = head ++ "            case other:\n                raise\n";
    const either = head ++ "            case (2 | _):\n                raise\n";
    const guarded = head ++ "            case _ if value:\n                raise\n";
    const wildcard = head ++ "            case _:\n                raise\n";

    try testing.expect_quiet(@This(), .python, captured);
    try testing.expect_quiet(@This(), .python, either);
    try testing.expect_quiet(@This(), .python, wildcard);
    try testing.expect_anchors(@This(), .python, guarded, &.{.{ 4, 12 }});
    try testing.expect_anchors(@This(), .python, head, &.{.{ 4, 12 }});

    const named = head ++ "            case int() as other:\n                raise\n";

    try testing.expect_anchors(@This(), .python, named, &.{.{ 4, 12 }});

    const returned = head ++ "            case _:\n                return\n";

    try testing.expect_anchors(@This(), .python, returned, &.{.{ 4, 12 }});
}

test "an AssertionError handler that can leave without a bare raise is reported" {
    const source = "def process(order, flag):\n    try:\n        work(order)\n" ++
        "    except AssertionError:\n        if flag:\n            raise\n\n    try:\n" ++
        "        work(order)\n    except AssertionError:\n        raise ValueError(\"bad\")\n";

    try testing.expect_anchors(@This(), .python, source, &.{ .{ 4, 12 }, .{ 10, 12 } });
}

test "a broad handler around an assert without a reraising AssertionError clause is reported" {
    const source = "def process(order):\n    try:\n        assert order.count > 0\n" ++
        "        work(order)\n    except Exception as error:\n        log.error(error)\n\n" ++
        "    try:\n        assert order.count > 0\n    except:\n        log.error(\"failed\")\n";

    try testing.expect_anchors(@This(), .python, source, &.{ .{ 5, 12 }, .{ 10, 5 } });
}

test "a broad handler without an assert or that reraises is quiet" {
    const source = "def process(order):\n    try:\n        work(order)\n" ++
        "    except Exception as error:\n        log.error(error)\n\n    try:\n" ++
        "        assert order.count > 0\n    except Exception:\n        rollback()\n" ++
        "        raise\n\n    try:\n        assert order.count > 0\n    except ValueError:\n" ++
        "        log.error(\"bad\")\n";

    try testing.expect_quiet(@This(), .python, source);
}

test "a suppress call resolves through its import alias and ignores unrelated bindings" {
    const reported = "from contextlib import suppress as quiet\nimport contextlib as cl\n\n\n" ++
        "def run(work):\n    with quiet(AssertionError):\n        work()\n" ++
        "    with cl.suppress(AssertionError):\n        work()\n";

    const quiet = "from mylib import suppress\nimport mylib as contextlib\n\n\n" ++
        "def run(work):\n    with suppress(AssertionError):\n        work()\n" ++
        "    with contextlib.suppress(AssertionError):\n        work()\n\n\n" ++
        "def local(work):\n    def suppress(exc):\n        return exc\n\n" ++
        "    with suppress(AssertionError):\n        work()\n";

    try testing.expect_anchors(@This(), .python, reported, &.{ .{ 6, 16 }, .{ 8, 22 } });
    try testing.expect_quiet(@This(), .python, quiet);
}

test "a suppress call resolves through a walrus binding and ignores unrelated ones" {
    const reported = "import contextlib\nfrom contextlib import suppress\n\n\n" ++
        "def run(work):\n    if (s := contextlib.suppress):\n        pass\n" ++
        "    with s(AssertionError):\n        work()\n" ++
        "    _ = [q := contextlib.suppress for _ in range(1)]\n" ++
        "    with q(AssertionError):\n        work()\n" ++
        "    if (c := contextlib):\n        pass\n" ++
        "    with c.suppress(AssertionError):\n        work()\n" ++
        "    if (r := suppress):\n        pass\n" ++
        "    with r(AssertionError):\n        work()\n" ++
        "    with (inline := contextlib.suppress)(AssertionError):\n        work()\n" ++
        "    with (wrapped := contextlib.suppress(AssertionError)):\n        work()\n";

    const quiet = "import mylib\n\n\ndef run(work):\n" ++
        "    if (s := mylib.suppress):\n        pass\n" ++
        "    with s(AssertionError):\n        work()\n" ++
        "    with (inline := mylib.suppress)(AssertionError):\n        work()\n";

    try testing.expect_anchors(@This(), .python, reported, &.{
        .{ 8, 12 },
        .{ 11, 12 },
        .{ 15, 21 },
        .{ 19, 12 },
        .{ 21, 42 },
        .{ 23, 42 },
    });
    try testing.expect_quiet(@This(), .python, quiet);
}

test "javascript process listeners and global error handlers do not cross forms" {
    const crossed =
        \\process.onerror = handle;
        \\window.on('uncaughtException', handle);
        \\process.on('onerror', handle);
        \\process.uncaughtException = handle;
        \\dom.window.onerror = handle;
        \\dom.process.on('uncaughtException', handle);
        \\
    ;

    try testing.expect_quiet(@This(), .javascript, crossed);
}

test "javascript uncaught error registrations across spellings, casts and chains report" {
    const source_javascript =
        \\process.on(`uncaughtException`, handle);
        \\process.on(/* reason */ 'uncaughtException', handle);
        \\window.onerror ||= handle;
        \\window['onerror'] = handle;
        \\process.on('uncaughtException', a).on('unhandledRejection', b);
        \\self[`onerror`] ??= handle;
        \\
    ;

    const source_typescript =
        \\(process as NodeJS.Process).on('uncaughtException', handle);
        \\(<any>window).onerror = handle;
        \\process!.once('unhandledRejection', handle);
        \\
    ;

    try testing.expect_anchors(@This(), .javascript, source_javascript, &.{
        .{ 1, 12 },
        .{ 2, 25 },
        .{ 3, 8 },
        .{ 4, 8 },
        .{ 5, 12 },
        .{ 5, 39 },
        .{ 6, 6 },
    });
    try testing.expect_anchors(@This(), .typescript, source_typescript, &.{
        .{ 1, 32 },
        .{ 2, 15 },
        .{ 3, 15 },
    });
}

test "javascript capture callback, onunhandledrejection and addEventListener hooks report" {
    const reported =
        \\process.setUncaughtExceptionCaptureCallback(handle);
        \\window.onunhandledrejection = handle;
        \\globalThis.addEventListener('error', handle);
        \\self.addEventListener('unhandledrejection', handle);
        \\window.addEventListener(`error`, handle);
        \\
    ;

    const quiet =
        \\process.setUncaughtExceptionCaptureCallback(null);
        \\process.setUncaughtExceptionCaptureCallback(undefined);
        \\window.addEventListener('click', handle);
        \\dom.window.addEventListener('error', handle);
        \\process.addEventListener('error', handle);
        \\window.addEventListener(`${kind}`, handle);
        \\
    ;

    try testing.expect_anchors(@This(), .javascript, reported, &.{
        .{ 1, 9 },
        .{ 2, 8 },
        .{ 3, 29 },
        .{ 4, 23 },
        .{ 5, 25 },
    });
    try testing.expect_quiet(@This(), .javascript, quiet);
}

test "go method and interface declarations named recover stay quiet while calls report" {
    const quiet =
        \\package p
        \\
        \\type T struct{}
        \\type R interface {
        \\    recover()
        \\}
        \\
        \\func (T) recover() {}
        \\func (t *T) recover() {}
        \\func recover() {}
        \\func use(t T) {
        \\    t.recover()
        \\}
        \\
    ;

    const reported =
        \\package p
        \\
        \\func run() {
        \\    defer func() {
        \\        _ = recover()
        \\    }()
        \\}
        \\
    ;

    try testing.expect_quiet(@This(), .go, quiet);
    try testing.expect_anchors(@This(), .go, reported, &.{.{ 5, 13 }});
}

test "rust catch_unwind method calls and use aliases report unless method is declared" {
    const reported =
        \\use futures_lite::FutureExt;
        \\use std::panic::catch_unwind as cu;
        \\
        \\async fn run(fut: impl std::future::Future<Output = ()>) {
        \\    let _ = AssertUnwindSafe(fut).catch_unwind().await;
        \\    let _ = cu(|| work());
        \\    let _ = std::panic::catch_unwind::<_, ()>(|| work());
        \\}
        \\
    ;

    const declared_method =
        \\struct Boxed;
        \\
        \\impl Boxed {
        \\    fn catch_unwind(&self) {}
        \\}
        \\
        \\fn run(b: Boxed) {
        \\    b.catch_unwind();
        \\}
        \\
    ;

    const shadowed_alias =
        \\use std::panic::catch_unwind as cu;
        \\
        \\fn run() {
        \\    let cu = || 1;
        \\    let _ = cu();
        \\}
        \\
    ;

    try testing.expect_anchors(@This(), .rust, reported, &.{
        .{ 5, 35 },
        .{ 6, 13 },
        .{ 7, 25 },
    });
    try testing.expect_quiet(@This(), .rust, declared_method);
    try testing.expect_quiet(@This(), .rust, shadowed_alias);
}

test "python broad suppress around assert and aliased exception handlers report" {
    const reported_suppressions =
        \\from contextlib import suppress
        \\
        \\Check = AssertionError
        \\Wide = Exception
        \\
        \\def run(x):
        \\    with suppress(Exception):
        \\        assert x > 0
        \\    with suppress(BaseException):
        \\        assert x > 0
        \\    with suppress((ValueError, Exception)):
        \\        assert x > 0
        \\    with suppress(Wide):
        \\        assert x > 0
        \\    with suppress(Check):
        \\        work()
        \\
    ;

    const reported_handlers =
        \\Check = AssertionError
        \\Wide = Exception
        \\Pair = (ValueError, AssertionError)
        \\
        \\def run(x):
        \\    try:
        \\        assert x > 0
        \\    except Check:
        \\        log("bad")
        \\    try:
        \\        assert x > 0
        \\    except Wide:
        \\        log("bad")
        \\    try:
        \\        work()
        \\    except Pair:
        \\        log("bad")
        \\
    ;

    const quiet =
        \\import unittest
        \\from contextlib import suppress
        \\
        \\Wide = Exception
        \\Rebound = AssertionError
        \\Rebound = ValueError
        \\
        \\def run(x):
        \\    with suppress(Exception):
        \\        work()
        \\    with suppress(ValueError):
        \\        assert x > 0
        \\    with suppress(Exception):
        \\        def inner():
        \\            assert x > 0
        \\    try:
        \\        assert x > 0
        \\    except Rebound:
        \\        log("bad")
        \\
        \\class CheckTests(unittest.TestCase):
        \\    def test_check(self, x):
        \\        with suppress(Exception):
        \\            assert x > 0
        \\
    ;

    try testing.expect_anchors(@This(), .python, reported_suppressions, &.{
        .{ 7, 19 },
        .{ 9, 19 },
        .{ 11, 32 },
        .{ 13, 19 },
        .{ 15, 19 },
    });
    try testing.expect_anchors(@This(), .python, reported_handlers, &.{
        .{ 8, 12 },
        .{ 12, 12 },
        .{ 16, 12 },
    });
    try testing.expect_quiet(@This(), .python, quiet);
}

test "javascript unqualified global error listeners and assignments report when unbound" {
    const reported =
        \\addEventListener("error", handle);
        \\addEventListener("unhandledrejection", handle);
        \\onerror = handle;
        \\onunhandledrejection = handle;
        \\onerror ||= handle;
        \\
    ;

    const quiet =
        \\function scoped(addEventListener, onerror) {
        \\    let onunhandledrejection = null;
        \\    addEventListener("error", handle);
        \\    onerror = handle;
        \\    onunhandledrejection = handle;
        \\}
        \\addEventListener("click", handle);
        \\
    ;

    try testing.expect_anchors(@This(), .javascript, reported, &.{
        .{ 1, 18 },
        .{ 2, 18 },
        .{ 3, 1 },
        .{ 4, 1 },
        .{ 5, 1 },
    });
    try testing.expect_anchors(@This(), .typescript, reported, &.{
        .{ 1, 18 },
        .{ 2, 18 },
        .{ 3, 1 },
        .{ 4, 1 },
        .{ 5, 1 },
    });
    try testing.expect_quiet(@This(), .javascript, quiet);
    try testing.expect_quiet(@This(), .typescript, quiet);
}

test "javascript process alias, import, require, and const or concatenated event names report" {
    const reported =
        \\import proc from "node:process";
        \\const p = process;
        \\const event = "uncaughtException";
        \\const globalEvent = "error";
        \\p.on("uncaughtException", handler);
        \\proc.on("uncaughtException", handler);
        \\require("process").on("uncaughtException", handler);
        \\require("node:process").once("unhandledRejection", handler);
        \\p.setUncaughtExceptionCaptureCallback(handler);
        \\process.on(event, handler);
        \\process.on("uncaught" + "Exception", handler);
        \\window.addEventListener(globalEvent, handler);
        \\addEventListener("unhandled" + "rejection", handler);
        \\
    ;

    const quiet =
        \\import other from "other-process";
        \\let event = "uncaughtException";
        \\event = "exit";
        \\let p = process;
        \\p = other;
        \\other.on("uncaughtException", handler);
        \\require("other").on("uncaughtException", handler);
        \\process.on(event, handler);
        \\p.on("uncaughtException", handler);
        \\
    ;

    try testing.expect_anchors(@This(), .javascript, reported, &.{
        .{ 5, 6 },
        .{ 6, 9 },
        .{ 7, 23 },
        .{ 8, 30 },
        .{ 9, 3 },
        .{ 10, 12 },
        .{ 11, 12 },
        .{ 12, 25 },
        .{ 13, 18 },
    });
    try testing.expect_quiet(@This(), .javascript, quiet);
}

test "TIGER-1553 a default import written as a specifier is the module" {
    const reported =
        \\import { default as proc } from "node:process";
        \\import { "default" as quoted } from "process";
        \\import { default as dm } from "node:domain";
        \\proc.on("uncaughtException", handler);
        \\quoted.once("uncaughtException", handler);
        \\const d = dm.create();
        \\d.on("error", handler);
        \\
    ;

    const quiet =
        \\import { env as proc } from "node:process";
        \\import { default as other } from "other";
        \\import { active as dm } from "node:domain";
        \\proc.on("uncaughtException", handler);
        \\other.on("uncaughtException", handler);
        \\const d = dm.create();
        \\d.on("error", handler);
        \\
    ;

    inline for (.{ .javascript, .typescript }) |language| {
        try testing.expect_anchors(@This(), language, reported, &.{
            .{ 4, 9 },
            .{ 5, 13 },
            .{ 7, 6 },
        });

        try testing.expect_quiet(@This(), language, quiet);
    }
}

test "javascript node domain error listeners report while non-domain emitters stay quiet" {
    const reported =
        \\import domain from "node:domain";
        \\import { createDomain as makeDomain } from "domain";
        \\const dom = require("domain");
        \\const d = domain.create();
        \\d.on("error", handler);
        \\d.once("error", handler);
        \\d.addListener("error", handler);
        \\d.prependListener("error", handler);
        \\const d2 = makeDomain();
        \\d2.on("error", handler);
        \\const d3 = dom.create();
        \\d3.on("dispose", cleanup).on("error", handler);
        \\require("node:domain").create().on("error", handler);
        \\
    ;

    const quiet =
        \\import domain from "node:domain";
        \\import other from "other-domain";
        \\const d = domain.create();
        \\d.on("dispose", handler);
        \\const o = other.create();
        \\o.on("error", handler);
        \\const emitter = new EventEmitter();
        \\emitter.on("error", handler);
        \\
    ;

    try testing.expect_anchors(@This(), .javascript, reported, &.{
        .{ 5, 6 },
        .{ 6, 8 },
        .{ 7, 15 },
        .{ 8, 19 },
        .{ 10, 7 },
        .{ 12, 30 },
        .{ 13, 36 },
    });
    try testing.expect_anchors(@This(), .typescript, reported, &.{
        .{ 5, 6 },
        .{ 6, 8 },
        .{ 7, 15 },
        .{ 8, 19 },
        .{ 10, 7 },
        .{ 12, 30 },
        .{ 13, 36 },
    });
    try testing.expect_quiet(@This(), .javascript, quiet);
}

test "TIGER-741 a suppress import with a fallback still reports" {
    const loud = [_][]const u8{
        "try:\n" ++
            "    from contextlib import suppress\n" ++
            "except ImportError:\n" ++
            "    from contextlib2 import suppress\n" ++
            "def run():\n" ++
            "    with suppress(AssertionError):\n" ++
            "        work()\n",
        "try:\n" ++
            "    from contextlib import suppress\n" ++
            "except ImportError:\n" ++
            "    suppress = None\n" ++
            "def run():\n" ++
            "    with suppress(AssertionError):\n" ++
            "        work()\n",
        "import sys\n" ++
            "if sys.version_info >= (3, 4):\n" ++
            "    from contextlib import suppress as quiet\n" ++
            "else:\n" ++
            "    from contextlib2 import suppress as quiet\n" ++
            "with quiet(AssertionError):\n" ++
            "    work()\n",
        "try:\n" ++
            "    import contextlib\n" ++
            "except ImportError:\n" ++
            "    import contextlib2 as contextlib\n" ++
            "hush = contextlib.suppress\n" ++
            "with hush(AssertionError):\n" ++
            "    work()\n",
    };

    const quiet = [_][]const u8{
        "from contextlib import suppress\n" ++
            "from mylib import suppress\n" ++
            "with suppress(AssertionError):\n" ++
            "    work()\n",
        "try:\n" ++
            "    from contextlib2 import suppress\n" ++
            "except ImportError:\n" ++
            "    from mylib import suppress\n" ++
            "with suppress(AssertionError):\n" ++
            "    work()\n",
        "from .contextlib import suppress\n" ++
            "with suppress(AssertionError):\n" ++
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
