const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const control = @import("control.zig");
const Context = @import("context.zig");
const PythonSemantic = scylla.python.Semantic;
const PythonView = scylla.python.View;
const Span = scylla.Span;
const Token = scylla.Token;
const View = scylla.View;
const scan = scylla.scan;
const stream = scylla.stream;
pub const check_return_value = @import("safety/check_return_value.zig");
pub const conditional_compilation = @import("safety/conditional_compilation.zig");
pub const django_atomic_update = @import("safety/django_atomic_update.zig");
pub const django_unordered_slice = @import("safety/django_unordered_slice.zig");
pub const no_bare_except = @import("safety/no_bare_except.zig");
pub const no_complex_macros = @import("safety/no_complex_macros.zig");
pub const no_dynamic_exec = @import("safety/no_dynamic_exec.zig");
pub const no_global_statement = @import("safety/no_global_statement.zig");
pub const no_lambda = @import("safety/no_lambda.zig");
pub const no_mutable_globals = @import("safety/no_mutable_globals.zig");
pub const no_panic_recovery = @import("safety/no_panic_recovery.zig");
pub const no_pass_in_except = @import("safety/no_pass_in_except.zig");
pub const no_recursion = @import("safety/no_recursion.zig");
pub const no_recursion_callbacks = @import("safety/no_recursion_callbacks.zig");
pub const no_recursion_python = @import("safety/no_recursion_python.zig");
pub const no_silent_error_swallow = @import("safety/no_silent_error_swallow.zig");
pub const no_star_import = @import("safety/no_star_import.zig");
pub const no_warning_suppression = @import("safety/no_warning_suppression.zig");

pub const HeaderPart = enum {
    condition,
    outside,
    statement,
};

pub const PythonClause = struct {
    end: u32,
    start: u32,
};

pub const PythonExceptionMatch = enum {
    alias,
    direct,
    none,
};

const builtins_module = "builtins";
const exception_alias_depth_max: u32 = 8;
const exception_expression_stack_max: u32 = 64;
const exception_expression_steps_max: u32 = 256;
const paren_peel_max: u32 = 32;

const argument_methods = [_][]const u8{
    "__delitem__",
    "__setitem__",
    "add",
    "append",
    "discard",
    "extend",
    "insert",
    "remove",
    "send",
    "setdefault",
    "update",
    "write",
};

pub const call_head_max: u32 = 8;
pub const import_path_max: u32 = 256;

pub fn attribute_marked(context: *const Context, bracket: u32) bool {
    assert(bracket < context.source.len);

    var start = bracket;

    if (start > 0) {
        if (context.source[start - 1] == '!') start -= 1;
    }

    assert(start <= bracket);

    if (start == 0) return false;
    return context.source[start - 1] == '#';
}

pub fn call_head(context: *const Context, call: Span) Span {
    assert(call.end() <= context.source.len);

    for (context.tokens_in(call)) |token| {
        if (!token.is_punctuation(.paren_open)) continue;

        assert(token.offset >= call.offset);
        assert(token.offset < call.end());

        return .{ .offset = call.offset, .length = token.offset - call.offset };
    }

    return call;
}

pub fn compounds_an_assignment(context: *const Context, token: Token) bool {
    assert(token.end() <= context.source.len);

    if (!token.is_punctuation(.other)) return false;

    const text = context.text(token);

    assert(text.len == token.length);

    if (text.len <= 1) return false;
    return text[text.len - 1] == '=';
}

pub fn follows_a_statement_break(context: *const Context, index: u32) bool {
    assert(index <= context.tokens.len);

    if (index == 0) return true;

    const token = context.tokens[index - 1];

    const breaks = switch (token.kind) {
        .block_end, .block_start, .comment, .newline => true,
        .punctuation => |punctuation| punctuation == .semicolon,
        .identifier, .keyword, .number, .string => false,
    };

    if (breaks) assert(token.kind != .identifier);

    return breaks;
}

pub fn follows_a_statement_or_header(context: *const Context, index: u32) bool {
    assert(index <= context.tokens.len);

    if (follows_a_statement_break(context, index)) return true;
    if (context.front.language != .python) return false;
    if (index == 0) return false;

    const previous = context.tokens[index - 1];

    assert(previous.end() <= context.source.len);

    if (!previous.is_punctuation(.colon)) return false;
    return previous.length == 1;
}

pub fn header_part_of(
    context: *const Context,
    options: struct { head: u32, held: View },
) HeaderPart {
    assert(options.head < context.tokens.len);
    assert(options.held.index() < options.held.node_count());

    switch (context.front.language) {
        .go, .odin => {},
        else => return .outside,
    }

    const head = options.head;
    const holder = statement_holder_of(options.held) orelse return .outside;
    const keyword = header_keyword_of(context, holder) orelse return .outside;
    const header = control.header_range(context, keyword);
    if (head < header.start) return .outside;
    if (head >= header.end) return .outside;

    const condition = control.condition_of(context, keyword);
    if (head < condition.start) return .statement;
    return if (head < condition.end) .condition else .statement;
}

fn statement_holder_of(held: View) ?View {
    assert(held.index() < held.node_count());

    const parent = held.parent() orelse return null;
    const statement = if (parent.category() == .expression) parent else held;
    const holder = statement.parent() orelse return null;

    assert(holder.index() < held.index());

    return if (holds_statements(holder)) holder else null;
}

fn header_keyword_of(context: *const Context, holder: View) ?u32 {
    assert(holds_statements(holder));

    const start = span_start(context, holder.span());
    const stop = span_end(context, holder.span());

    assert(start <= stop);
    assert(stop <= context.tokens.len);

    for (context.tokens[start..stop], start..) |token, position| {
        if (token.kind != .keyword) continue;

        const heads = token.is_keyword(.branch) or token.is_keyword(.loop) or
            token.is_keyword(.match);

        const keyword: u32 = @intCast(position);

        assert(keyword >= start);

        return if (heads) keyword else null;
    }

    return null;
}

pub fn holds_statements(parent: View) bool {
    assert(parent.index() < parent.node_count());

    const holds = switch (parent.category()) {
        .block, .branch, .except, .file, .loop, .match, .@"try" => true,
        else => false,
    };

    if (holds) assert(parent.category() != .call);
    if (!holds) assert(parent.category() != .block);

    return holds;
}

pub fn is_mutator_name(context: *const Context, name: []const u8, argued: bool) bool {
    assert(name.len > 0);
    assert(name.len <= context.source.len);

    if (!scan.word_listed(context.conventions.mutation_methods, name)) return false;
    if (argued) return true;
    return !scan.word_in(&argument_methods, name);
}

pub fn member_signature_of(
    context: *const Context,
    options: *const struct { callee: []const u8, owner: []const u8 },
) ?View {
    assert(options.callee.len > 0);
    assert(options.owner.len <= context.source.len);

    if (options.owner.len == 0) return null;

    const owner = context.nodes().first(&.{
        .category = .@"struct",
        .name = options.owner,
    }) orelse return null;

    const container = owner.as_container() orelse return null;
    var fields = container.fields();

    for (0..fields.remaining) |_| {
        const field = fields.next() orelse return null;
        const member = field.as_field() orelse continue;
        const named = member.name_token() orelse continue;
        if (!std.mem.eql(u8, context.front_text(named), options.callee)) continue;

        const spelled = member.type_of() orelse return null;
        if (spelled.category() != .parameters) return null;

        assert(spelled.index() > field.index());

        return spelled;
    }

    return null;
}

pub fn resolved(context: *const Context, name: []const u8) []const u8 {
    assert(name.len <= context.source.len);

    const target = context.tables.alias_of(name) orelse return name;

    assert(target.end() <= context.source.len);

    return context.span_text(target);
}

pub fn signature_result(signature: View) ?View {
    assert(signature.category() == .parameters);

    var lists = signature.children_of(.parameters);
    const parameters = lists.next() orelse return null;
    const result = lists.next() orelse return null;

    assert(result.index() > parameters.index());

    return result;
}

pub fn span_end(context: *const Context, span: Span) u32 {
    assert(span.end() <= context.source.len);

    const index = stream.index_starting_from(Token, context.tokens, span.end());

    assert(index <= context.tokens.len);
    if (index > 0) assert(context.tokens[index - 1].offset < span.end());

    return index;
}

pub fn span_start(context: *const Context, span: Span) u32 {
    assert(span.end() <= context.source.len);

    const index = stream.index_starting_from(Token, context.tokens, span.offset);

    assert(index <= context.tokens.len);
    if (index < context.tokens.len) assert(context.tokens[index].offset >= span.offset);

    return index;
}

pub fn unquoted(text: []const u8) []const u8 {
    assert(text.len <= std.math.maxInt(u32));

    if (text.len < 2) return text;

    const quote = text[0];

    const quoted = switch (quote) {
        '"', '\'', '`' => text[text.len - 1] == quote,
        else => false,
    };

    if (!quoted) return text;

    const inner = text[1 .. text.len - 1];

    assert(inner.len + 2 == text.len);
    assert(text[text.len - 1] == quote);

    return inner;
}

pub fn python_clause_token_matches(
    context: *const Context,
    clause: PythonClause,
    offset: u32,
    names: []const []const u8,
) PythonExceptionMatch {
    assert(clause.start <= offset);
    assert(offset < clause.end);
    assert(names.len > 0);

    const token = context.tokens[offset];
    if (token.kind != .identifier) return .none;
    if (python_inside_a_call(context, clause, offset)) return .none;

    if (offset + 1 < clause.end) {
        const next = context.tokens[offset + 1];
        if (next.is_punctuation(.dot)) return .none;
        if (next.opens_a_group()) return .none;
    }

    const spelled = context.text(token);

    if (offset > clause.start) {
        if (context.tokens[offset - 1].is_punctuation(.dot)) {
            if (!scan.word_listed(names, spelled)) return .none;
            return python_builtins_qualifier(context, clause, offset - 1);
        }
    }

    if (context.front.language != .python) {
        return if (scan.word_listed(names, spelled)) .direct else .none;
    }

    const semantic = switch (context.front.bindings()) {
        .python => |held| held,
        else => return if (scan.word_listed(names, spelled)) .direct else .none,
    };

    const reference = semantic.reference_bound_named(token.span()) orelse {
        return if (scan.word_listed(names, spelled)) .direct else .none;
    };

    const bound = semantic.reference_at(reference).resolution.bound;

    return python_binding_exception_match(context, semantic, &.{
        .bound = bound,
        .names = names,
        .spelled = spelled,
    });
}

fn python_inside_a_call(context: *const Context, clause: PythonClause, offset: u32) bool {
    assert(clause.start <= offset);
    assert(offset < clause.end);

    var depth: u32 = 0;

    for (0..offset - clause.start) |step| {
        const cursor = offset - 1 - @as(u32, @intCast(step));
        const token = context.tokens[cursor];

        if (token.closes_a_group()) depth += 1;
        if (!token.opens_a_group()) continue;

        if (depth > 0) {
            depth -= 1;

            continue;
        }

        if (cursor == clause.start) return false;

        const before = context.tokens[cursor - 1];
        if (before.kind == .identifier) return true;
        if (before.closes_a_group()) return true;
    }

    return false;
}

fn python_builtins_qualifier(
    context: *const Context,
    clause: PythonClause,
    dot: u32,
) PythonExceptionMatch {
    assert(clause.start <= dot);
    assert(context.tokens[dot].is_punctuation(.dot));

    if (dot == clause.start) return .none;

    const module = context.tokens[dot - 1];
    if (module.kind != .identifier) return .none;

    if (dot - 1 > clause.start) {
        if (context.tokens[dot - 2].is_punctuation(.dot)) return .none;
    }

    const direct = std.mem.eql(u8, context.text(module), builtins_module);
    if (context.front.language != .python) return if (direct) .direct else .none;

    const semantic = switch (context.front.bindings()) {
        .python => |held| held,
        else => return if (direct) .direct else .none,
    };

    const reference = semantic.reference_bound_named(module.span()) orelse {
        return if (direct) .direct else .none;
    };

    const bound = semantic.reference_at(reference).resolution.bound;
    if (!python_binding_is_builtins_module(context, semantic, bound)) return .none;
    return if (direct) .direct else .alias;
}

fn python_binding_exception_match(
    context: *const Context,
    semantic: *const PythonSemantic,
    options: *const struct { bound: u32, names: []const []const u8, spelled: []const u8 },
) PythonExceptionMatch {
    assert(context.front.language == .python);
    assert(options.bound < semantic.count());
    assert(options.names.len > 0);

    if (!python_binding_is_unique(context, semantic, options.bound)) return .none;

    const binding = semantic.at(options.bound);

    if (binding.kind == .import_from) {
        const fact = context.named_import_of(options.bound) orelse return .none;
        if (!std.mem.eql(u8, context.span_text(fact.specifier), builtins_module)) return .none;

        const remote = context.span_text(fact.remote);
        if (!scan.word_listed(options.names, remote)) return .none;
        return if (std.mem.eql(u8, options.spelled, remote)) .direct else .alias;
    }

    if (python_resolve_bound_exception(context, semantic, options.bound, options.names)) {
        return .alias;
    }

    return .none;
}

fn python_resolve_bound_exception(
    context: *const Context,
    semantic: *const PythonSemantic,
    start_bound: u32,
    names: []const []const u8,
) bool {
    assert(context.front.language == .python);
    assert(start_bound < semantic.count());
    assert(names.len > 0);

    const initial = python_binding_rhs(context, semantic, start_bound) orelse return false;
    var stack: [exception_expression_stack_max]PythonView = undefined;
    var count: u32 = 1;
    var hops: u32 = 0;

    stack[0] = initial;

    for (0..exception_expression_steps_max) |_| {
        if (count == 0) return false;

        count -= 1;

        const current = python_peel_parens(stack[count]);

        switch (current.kind()) {
            .tuple => python_push_tuple_children(current, &stack, &count),
            .attribute => {
                if (python_attribute_is_exception(context, semantic, current, names)) return true;
            },
            .name_node => {
                if (python_name_is_or_pushes_exception(context, semantic, &.{
                    .count = &count,
                    .hops = &hops,
                    .name = current,
                    .names = names,
                    .stack = &stack,
                })) {
                    return true;
                }
            },
            else => {},
        }
    }

    return false;
}

fn python_push_tuple_children(
    tuple: PythonView,
    stack: *[exception_expression_stack_max]PythonView,
    count: *u32,
) void {
    assert(tuple.kind() == .tuple);
    assert(count.* <= exception_expression_stack_max);

    var children = tuple.children();

    for (0..tuple.node_count()) |_| {
        const child = children.next() orelse break;
        if (count.* == exception_expression_stack_max) break;

        stack[count.*] = child;
        count.* += 1;
    }
}

fn python_attribute_is_exception(
    context: *const Context,
    semantic: *const PythonSemantic,
    attribute: PythonView,
    names: []const []const u8,
) bool {
    assert(attribute.kind() == .attribute);
    assert(names.len > 0);

    const position = attribute.token_first(.identifier) orelse return false;
    const attribute_name = context.text(attribute.token_at(position));
    if (!scan.word_listed(names, attribute_name)) return false;

    const receiver = python_peel_parens(attribute.child_first() orelse return false);
    return python_expression_is_builtins_module(context, semantic, receiver);
}

fn python_name_is_or_pushes_exception(
    context: *const Context,
    semantic: *const PythonSemantic,
    options: *const struct {
        count: *u32,
        hops: *u32,
        name: PythonView,
        names: []const []const u8,
        stack: *[exception_expression_stack_max]PythonView,
    },
) bool {
    assert(options.name.kind() == .name_node);
    assert(options.count.* <= exception_expression_stack_max);

    const reference = semantic.reference_bound_named(options.name.span()) orelse {
        return scan.word_listed(options.names, options.name.text(context.source));
    };

    if (options.hops.* >= exception_alias_depth_max) return false;

    options.hops.* += 1;

    const bound_next = semantic.reference_at(reference).resolution.bound;
    if (!python_binding_is_unique(context, semantic, bound_next)) return false;

    if (semantic.at(bound_next).kind == .import_from) {
        return python_import_from_builtins(context, bound_next, options.names);
    }

    const rhs_next = python_binding_rhs(context, semantic, bound_next) orelse return false;
    if (options.count.* == exception_expression_stack_max) return false;

    options.stack[options.count.*] = rhs_next;
    options.count.* += 1;

    return false;
}

fn python_binding_is_unique(
    context: *const Context,
    semantic: *const PythonSemantic,
    bound: u32,
) bool {
    assert(context.front.language == .python);
    assert(bound < semantic.count());

    const binding = semantic.at(bound);
    const name = binding.name.text(context.source);
    var scoped = semantic.bindings_of(binding.scope);

    for (0..semantic.count() + 1) |_| {
        const index = scoped.next() orelse break;
        if (index == bound) continue;

        const other = semantic.at(index);
        if (other.kind == .annotation) continue;
        if (other.kind == .import_star) return false;
        if (std.mem.eql(u8, other.name.text(context.source), name)) return false;
    }

    for (semantic.reference_slice()) |reference| {
        if (reference.context == .load) continue;
        if (reference.name.offset == binding.name.offset) continue;
        if (!std.mem.eql(u8, reference.name.text(context.source), name)) continue;
        if (reference.scope == binding.scope) return false;

        switch (reference.resolution) {
            .bound => |target| if (semantic.at(target).scope == binding.scope) return false,
            else => {},
        }
    }

    return true;
}

fn python_binding_rhs(
    context: *const Context,
    semantic: *const PythonSemantic,
    bound: u32,
) ?PythonView {
    assert(context.front.language == .python);
    assert(bound < semantic.count());

    const binding = semantic.at(bound);
    if (binding.node >= context.front.node_count()) return null;

    if (binding.kind == .named) {
        const held = context.view(binding.node).python;
        const named = if (held.kind() == .named_expr) held else held.parent() orelse return null;
        if (named.kind() != .named_expr) return null;
        return named.child_at(1);
    }

    if (binding.kind != .assignment) return null;

    var declared = context.view(binding.node).python;

    for (0..paren_peel_max) |_| {
        switch (declared.kind()) {
            .ann_assign, .assign => break,
            .list, .name_node, .parenthesized, .tuple => {
                declared = declared.parent() orelse return null;
            },
            else => return null,
        }
    }

    const assign = declared.as_assign() orelse return null;
    const value = assign.value() orelse return null;

    if (declared.kind() == .ann_assign) {
        const target = declared.child_first() orelse return null;
        if (target.kind() != .name_node) return null;
        if (target.index() != binding.node) return null;
        return value;
    }

    if (declared.kind() != .assign) return null;

    var targets = assign.targets();

    for (0..declared.node_count()) |_| {
        const target = targets.next() orelse break;
        const peeled = python_peel_parens(target);

        if (peeled.kind() == .name_node) {
            if (peeled.index() == binding.node) return value;
        }

        const is_sequence = peeled.kind() == .tuple or peeled.kind() == .list;

        if (is_sequence) {
            if (python_unpacked_element(
                &.{ .target_sequence = peeled, .value_expression = value },
                binding.node,
            )) |element| return element;
        }
    }

    return null;
}

fn python_unpacked_element(
    options: *const struct { target_sequence: PythonView, value_expression: PythonView },
    binding_node: u32,
) ?PythonView {
    assert(options.target_sequence.kind() == .tuple or options.target_sequence.kind() == .list);
    assert(options.value_expression.node < options.value_expression.node_count());

    const value_sequence = python_peel_parens(options.value_expression);

    if (value_sequence.kind() != .tuple) {
        if (value_sequence.kind() != .list) return null;
    }

    var targets = options.target_sequence.children();
    var values = value_sequence.children();
    var matched: ?PythonView = null;

    for (0..options.target_sequence.node_count() + 1) |_| {
        const target = targets.next();
        const value = values.next();

        if (target == null) {
            if (value == null) return matched;
        }

        if (target == null) return null;
        if (value == null) return null;

        const target_held = python_peel_parens(target.?);
        const value_held = value.?;
        if (target_held.kind() == .starred) return null;
        if (value_held.kind() == .starred) return null;

        if (target_held.kind() == .name_node) {
            if (target_held.index() == binding_node) {
                matched = value_held;
            }
        }
    }

    return null;
}

fn python_expression_is_builtins_module(
    context: *const Context,
    semantic: *const PythonSemantic,
    root: PythonView,
) bool {
    assert(context.front.language == .python);
    assert(root.node < root.node_count());

    const current = python_peel_parens(root);
    if (current.kind() != .name_node) return false;

    const reference = semantic.reference_bound_named(current.span()) orelse {
        return std.mem.eql(u8, current.text(context.source), builtins_module);
    };

    const bound = semantic.reference_at(reference).resolution.bound;
    return python_binding_is_builtins_module(context, semantic, bound);
}

fn python_binding_is_builtins_module(
    context: *const Context,
    semantic: *const PythonSemantic,
    start_bound: u32,
) bool {
    assert(context.front.language == .python);
    assert(start_bound < semantic.count());

    var current = start_bound;

    for (0..exception_alias_depth_max) |_| {
        if (!python_binding_is_unique(context, semantic, current)) return false;

        const binding = semantic.at(current);

        if (binding.kind == .import) {
            const fact = context.named_import_of(current) orelse return false;
            return std.mem.eql(u8, context.span_text(fact.specifier), builtins_module);
        }

        const rhs = python_peel_parens(
            python_binding_rhs(context, semantic, current) orelse return false,
        );

        if (rhs.kind() != .name_node) return false;

        const reference = semantic.reference_bound_named(rhs.span()) orelse {
            return std.mem.eql(u8, rhs.text(context.source), builtins_module);
        };

        const next = semantic.reference_at(reference).resolution.bound;
        if (next == current) return false;

        current = next;
    }

    return false;
}

fn python_import_from_builtins(
    context: *const Context,
    bound: u32,
    names: []const []const u8,
) bool {
    assert(context.front.language == .python);
    assert(names.len > 0);
    assert(bound < context.front.bindings().count());

    const fact = context.named_import_of(bound) orelse return false;
    if (!std.mem.eql(u8, context.span_text(fact.specifier), builtins_module)) return false;
    return scan.word_listed(names, context.span_text(fact.remote));
}

fn python_peel_parens(root: PythonView) PythonView {
    assert(root.node < root.node_count());
    assert(root.kind().is_node());

    var current = root;

    for (0..paren_peel_max) |_| {
        switch (current.kind()) {
            .named_expr => current = current.child_at(1) orelse break,
            .parenthesized => current = current.child_first() orelse break,
            else => break,
        }
    }

    return current;
}

pub fn rust_awaited_by(call: View) ?View {
    assert(call == .rust);
    assert(call.category() == .call);

    var current = call.rust;

    for (0..paren_peel_max) |_| {
        const parent = current.parent() orelse return null;

        switch (parent.kind()) {
            .expr_await => return .{ .rust = parent },
            .expr_group, .expr_paren => current = parent,
            else => return null,
        }
    }

    return null;
}

pub fn odin_qualified_call_outer(call: View) View {
    assert(call == .odin);
    assert(call.category() == .call);

    if (call.odin.kind() != .call_expression) return call;

    const parent = call.odin.parent() orelse return call;
    if (parent.kind() != .member_expression) return call;

    const first = parent.child_first() orelse return call;
    if (first.index() == call.index()) return call;

    return .{ .odin = parent };
}

pub fn odin_qualified_call_name(context: *const Context, call: View) ?[]const u8 {
    assert(context.front.language == .odin);
    assert(call.category() == .call);

    if (call.odin.kind() != .call_expression) return null;

    const outer = odin_qualified_call_outer(call);
    if (outer.index() == call.index()) return null;

    const receiver = outer.odin.child_first() orelse return null;
    if (!tokens_are_dotted_path(context, receiver.span())) return null;

    const held = call.as_call() orelse return null;
    const named = held.name_token() orelse return null;
    const end = context.front_token(named).end();
    const start = receiver.span().offset;
    if (start >= end) return null;
    if (end > context.source.len) return null;

    return scan.trim_ascii(context.source[start..end]);
}

fn tokens_are_dotted_path(context: *const Context, span: Span) bool {
    assert(span.end() <= context.source.len);
    assert(context.source.len <= std.math.maxInt(u32));

    var expect_ident = true;
    var count: u32 = 0;

    for (context.tokens_in(span)) |token| {
        if (!Token.is_significant(token.kind)) continue;

        if (expect_ident) {
            if (token.kind != .identifier) return false;

            expect_ident = false;
            count += 1;
        } else {
            if (!token.is_punctuation(.dot)) return false;

            expect_ident = true;
        }
    }

    return count > 0 and !expect_ident;
}

pub fn import_fact_qualified_name(
    context: *const Context,
    options: *const struct { separator: []const u8, written: []const u8 },
    buffer: *[import_path_max]u8,
) ?[]const u8 {
    assert(options.written.len > 0);
    assert(options.separator.len > 0);

    const split = std.mem.find(u8, options.written, options.separator);
    const head = if (split) |at| options.written[0..at] else options.written;
    const rest = if (split) |at| options.written[at..] else "";
    if (head.len == 0) return null;

    var facts = context.facts_named(head);

    for (0..context.front.facts().len) |_| {
        const fact = facts.next() orelse return null;
        if (fact.kind != .import_named) continue;
        if (fact.local.length == 0) continue;

        const specifier = fact.specifier_span() orelse continue;

        if (context.front.language == .rust) {
            const remote = fact.remote_span() orelse continue;
            const remote_text = context.span_text(remote);

            if (specifier.offset == remote.offset) {
                if (specifier.length == remote.length) {
                    return join_path(buffer, &.{ remote_text, rest });
                }
            }

            var module: [import_path_max]u8 = undefined;
            const module_text = context.front.specifier_of(fact.*, &module) orelse continue;

            return join_path(buffer, &.{ module_text, options.separator, remote_text, rest });
        }

        const package = package_leaf(context.span_text(specifier));
        if (package.len == 0) return null;
        return join_path(buffer, &.{ package, rest });
    }

    return null;
}

fn package_leaf(specifier: []const u8) []const u8 {
    assert(specifier.len <= std.math.maxInt(u32));

    var start: usize = 0;

    for (specifier, 0..) |byte, index| {
        const separates = byte == '/' or byte == ':';
        if (separates) start = index + 1;
    }

    return specifier[start..];
}

fn join_path(buffer: *[import_path_max]u8, parts: []const []const u8) ?[]const u8 {
    assert(parts.len > 0);
    assert(buffer.len == import_path_max);

    var length: usize = 0;

    for (parts) |part| {
        if (part.len == 0) continue;
        if (part.len > buffer.len - length) return null;

        @memcpy(buffer[length..][0..part.len], part);
        length += part.len;
    }

    if (length == 0) return null;
    return buffer[0..length];
}
