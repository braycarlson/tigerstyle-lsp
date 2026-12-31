const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const assert_parameters = @import("assert_parameters.zig");
const control = @import("../control.zig");
const languages = @import("../../linter.zig").languages;
const scan = scylla.scan;
const script_names = @import("script_names.zig");
const stream = scylla.stream;
const support = @import("../support.zig");
const testing = @import("../testing.zig");
const writes = @import("writes.zig");
const Context = @import("../context.zig");
const Function = scylla.View.Function;
const JavascriptKind = scylla.javascript.Kind;
const JavascriptView = scylla.javascript.View;
const Language = scylla.Language;
const Parameter = scylla.View.Parameter;
const Span = scylla.Span;
const Token = scylla.Token;
const TokenRange = Context.TokenRange;
const View = scylla.View;
const parameter_count_max = scylla.limits.parameter_count_max;

pub const Index = struct {
    alias_count: u32,
    alias_overflowed: bool,
    aliases: [alias_count_max]AliasEntry,
    called_count: u32,
    called_types: [called_count_max][]const u8,
    derived: [derived_count_max]AliasEntry,
    derived_count: u32,
    enum_count: u32,
    enum_overflowed: bool,
    enums: [enum_count_max]EnumEntry,

    const AliasEntry = struct {
        generic: bool,
        is_fn: State,
        name: []const u8,
        node: u32,
        rhs: u32,
    };

    const EnumEntry = struct {
        name: []const u8,
        node: u32,
    };

    const State = enum {
        no,
        unknown,
        yes,
    };

    pub const empty: Index = .{
        .alias_count = 0,
        .alias_overflowed = false,
        .aliases = undefined,
        .called_count = 0,
        .called_types = undefined,
        .derived = undefined,
        .derived_count = 0,
        .enum_count = 0,
        .enum_overflowed = false,
        .enums = undefined,
    };

    pub fn build(index: *Index, context: *const Context) void {
        assert(context.source.len <= std.math.maxInt(u32));
        assert(context.tokens.len <= std.math.maxInt(u32));

        index.alias_count = 0;
        index.alias_overflowed = false;
        index.called_count = 0;
        index.derived_count = 0;
        index.enum_count = 0;
        index.enum_overflowed = false;

        if (!is_javascript(context)) return;

        index.collect_called(context);
        index.collect_aliases(context);
        index.collect_derived(context);
        index.collect_enums(context);
        index.resolve_aliases(context);

        assert(index.alias_count <= alias_count_max);
        assert(index.derived_count <= derived_count_max);
        assert(index.enum_count <= enum_count_max);
    }

    fn collect_called(index: *Index, context: *const Context) void {
        assert(is_javascript(context));
        assert(index.called_count == 0);

        var called = support.called_types(context);

        for (0..context.front.node_count()) |_| {
            const name = called.next() orelse break;
            if (index.called_count == called_count_max) break;
            if (slice_contains(index.called_types[0..index.called_count], name)) continue;

            index.called_types[index.called_count] = name;
            index.called_count += 1;
        }
    }

    fn collect_aliases(index: *Index, context: *const Context) void {
        assert(is_javascript(context));
        assert(index.alias_count == 0);

        for (context.front.nodes_of(.declaration)) |position| {
            const held = context.view(position);
            if (held != .javascript) continue;
            if (held.javascript.kind() != .type_alias_declaration) continue;

            const parsed = alias_parts(context, held.javascript) orelse continue;

            if (index.alias_count == alias_count_max) {
                index.alias_overflowed = true;

                return;
            }

            index.aliases[index.alias_count] = .{
                .generic = parsed.generic,
                .is_fn = .unknown,
                .name = parsed.name,
                .node = position,
                .rhs = parsed.rhs,
            };

            index.alias_count += 1;
        }
    }

    fn collect_derived(index: *Index, context: *const Context) void {
        assert(is_javascript(context));
        assert(index.derived_count == 0);

        for (context.front.nodes_of(.@"struct")) |position| {
            const held = context.view(position);
            if (held != .javascript) continue;

            switch (held.javascript.kind()) {
                .abstract_class_declaration, .class_declaration, .interface_declaration => {},
                else => continue,
            }

            const container = held.as_container() orelse continue;
            const token = container.name_token() orelse continue;
            const name = context.front_text(token);
            if (name.len == 0) continue;

            if (calls_like_a_function(held.javascript)) {
                if (index.derived_count == derived_count_max) return;

                index.derived[index.derived_count] = .{
                    .generic = false,
                    .is_fn = .yes,
                    .name = name,
                    .node = position,
                    .rhs = position,
                };

                index.derived_count += 1;

                continue;
            }

            var bases = container.bases();

            for (0..bases.remaining) |_| {
                const base = bases.next() orelse break;
                if (index.derived_count == derived_count_max) return;

                index.derived[index.derived_count] = .{
                    .generic = false,
                    .is_fn = .unknown,
                    .name = name,
                    .node = position,
                    .rhs = base.index(),
                };

                index.derived_count += 1;
            }
        }
    }

    fn collect_enums(index: *Index, context: *const Context) void {
        assert(is_javascript(context));
        assert(index.enum_count == 0);

        for (context.front.nodes_of(.@"struct")) |position| {
            const held = context.view(position);
            if (held != .javascript) continue;
            if (held.javascript.kind() != .enum_declaration) continue;

            const container = held.as_container() orelse continue;
            const token = container.name_token() orelse continue;
            const name = context.front_text(token);
            if (name.len == 0) continue;

            if (index.enum_count == enum_count_max) {
                index.enum_overflowed = true;

                return;
            }

            index.enums[index.enum_count] = .{ .name = name, .node = position };
            index.enum_count += 1;
        }
    }

    fn resolve_aliases(index: *Index, context: *const Context) void {
        assert(is_javascript(context));
        assert(index.alias_count <= alias_count_max);

        for (0..alias_depth_max) |_| {
            const aliased = index.resolve_entries(context, index.aliases[0..index.alias_count]);
            const derived = index.resolve_entries(context, index.derived[0..index.derived_count]);
            const changed = aliased or derived;
            if (!changed) break;
        }
    }

    fn resolve_entries(index: *Index, context: *const Context, entries: []AliasEntry) bool {
        assert(is_javascript(context));
        assert(entries.len <= alias_count_max);

        var changed = false;

        for (entries) |*entry| {
            if (entry.is_fn == .yes) continue;

            const rhs = context.view(entry.rhs).javascript;
            const site = context.view(entry.node).javascript;
            const function_none: ?JavascriptView = null;

            const is_function = type_node_is_function(context, index, function_none, &.{
                .site = site,
                .start = rhs,
            });

            if (is_function) {
                entry.is_fn = .yes;
                changed = true;
            }
        }

        return changed;
    }

    fn has_called_type(index: *const Index, name: []const u8) bool {
        assert(name.len > 0);
        assert(index.called_count <= called_count_max);

        return slice_contains(index.called_types[0..index.called_count], name);
    }
};

pub const DestructuredBinding = struct {
    exempt: bool,
    name: []const u8,
};

const AliasParts = struct {
    generic: bool,
    name: []const u8,
    rhs: u32,
};

const AssertionCall = struct {
    arguments: TokenRange,
    expect_chain: bool,
    head: u32,
    kind: Kind,
    matcher_count: u32,
    matchers: [matcher_count_max]MatcherCall,

    const Kind = enum {
        fail,
        if_error,
        single_condition,
        two_value,
    };
};

const CalledMethod = struct {
    after: u32,
    method: ?[]const u8,
};

const CmpOp = enum {
    equal,
    greater,
    greater_equal,
    less,
    less_equal,
    not_equal,
};

const CmpSplit = struct {
    left: TokenRange,
    operator: CmpOp,
    right: TokenRange,
};

const FloatStep = union(enum) {
    can_float,
    follow: JavascriptView,
    non_float,
    push_children,
};

const MatcherCall = struct {
    arguments: TokenRange,
    equality: bool,
};

const MemberType = struct {
    has_default: bool,
    optional: bool,
    type_node: JavascriptView,
};

const TypeConstraint = struct {
    constrained: bool,
    node: JavascriptView,
};

const alias_count_max: u32 = 256;
const alias_depth_max: u32 = 8;
const argument_count_max: u32 = 16;
const assert_word = "assert";
const called_count_max: u32 = 64;
const derived_count_max: u32 = 128;
const enum_count_max: u32 = 128;
const expect_word = "expect";
const fail_word = "fail";
const function_marker = "Function";
const if_error_word = "ifError";
const invariant_word = "invariant";
const matcher_count_max: u32 = 16;
const namespace_depth_max: u32 = 8;
const ok_word = "ok";
const strict_word = "strict";
const type_walk_max: u32 = 32;

const equality_matchers = [_][]const u8{
    "eq",
    "eql",
    "equal",
    "toBe",
    "toEqual",
    "toStrictEqual",
};

const non_float_predefined = [_][]const u8{
    "bigint",
    "boolean",
    "never",
    "null",
    "object",
    "string",
    "symbol",
    "undefined",
    "void",
};

const two_value_equality_methods = [_][]const u8{
    "deepEqual",
    "deepStrictEqual",
    "equal",
    "notDeepEqual",
    "notDeepStrictEqual",
    "notEqual",
    "notStrictEqual",
    "strictEqual",
};

const two_value_strict_equality_methods = [_][]const u8{
    "deepStrictEqual",
    "notDeepStrictEqual",
    "notStrictEqual",
    "strictEqual",
};

const two_value_methods = [_][]const u8{
    "deepEqual",
    "deepStrictEqual",
    "doesNotMatch",
    "doesNotReject",
    "doesNotThrow",
    "equal",
    "match",
    "notDeepEqual",
    "notDeepStrictEqual",
    "notEqual",
    "notStrictEqual",
    "partialDeepStrictEqual",
    "rejects",
    "strictEqual",
    "throws",
};

const closed_predefined = [_][]const u8{
    "boolean",
    "never",
    "null",
    "undefined",
    "void",
};

pub fn is_javascript(context: *const Context) bool {
    assert(context.source.len <= std.math.maxInt(u32));
    assert(context.tokens.len <= std.math.maxInt(u32));

    return switch (context.front.language) {
        .javascript, .typescript => true,
        .css, .go, .markup, .odin, .python, .rust, .zig => false,
    };
}

pub fn is_directive(context: *const Context, statement: View) bool {
    assert(is_javascript(context));
    assert(statement == .javascript);

    if (statement.javascript.kind() != .expression_statement) return false;

    var children = statement.javascript.children();
    const first = children.next() orelse return false;
    if (children.next() != null) return false;

    return first.kind() == .string_node;
}

pub fn is_entry_declaration(statement: View) bool {
    assert(statement == .javascript);
    assert(statement.index() < statement.node_count());

    return switch (statement.javascript.kind()) {
        .abstract_class_declaration,
        .ambient_declaration,
        .class_declaration,
        .enum_declaration,
        .function_declaration,
        .function_signature,
        .generator_function_declaration,
        .interface_declaration,
        .internal_module,
        .lexical_declaration,
        .module,
        .type_alias_declaration,
        .variable_declaration,
        => true,
        else => false,
    };
}

pub fn assertion_head_index(context: *const Context, statement: View) ?u32 {
    assert(is_javascript(context));
    assert(statement == .javascript);

    if (statement.javascript.kind() != .expression_statement) return null;

    var expression = statement.javascript.child_first() orelse return null;

    for (0..8) |_| {
        switch (expression.kind()) {
            .await_expression, .parenthesized_expression => {
                expression = expression.child_first() orelse return null;
            },
            else => break,
        }
    }

    if (expression.kind() != .call_expression) return null;

    const root = call_chain_root(expression) orelse return null;
    const head_position = root.token_start();
    const head = context.lexer_index_at(root.token_at(head_position).offset) orelse return null;
    const token = context.tokens[head];

    if (!token.is_keyword(.assert)) {
        if (root.node != expression.node) return null;
        return if (calls_an_assert_namespace(context, head)) head else null;
    }

    const word = context.text(token);

    if (std.mem.eql(u8, word, expect_word)) {
        if (expect_chain_valid(&.{ .outer = expression, .root = root })) return head;
        return null;
    }

    if (root.node == expression.node) return head;
    return null;
}

pub fn direct_assertion_covers(
    context: *const Context,
    js_index: *const Index,
    function: Function,
    statement: View,
    name: []const u8,
) bool {
    assert(is_javascript(context));
    assert(name.len > 0);
    assert(function.view == .javascript);
    assert(statement == .javascript);

    const parsed = parse_assertion_call(context, statement) orelse return false;

    if (parsed.expect_chain) {
        return expect_chain_covers(context, js_index, function, &parsed, name);
    }

    return switch (parsed.kind) {
        .fail => false,
        .if_error => nth_argument_mentions(context, parsed.arguments, 0, name),
        .single_condition => single_condition_covers(
            context,
            js_index,
            function,
            parsed.arguments,
            name,
        ),
        .two_value => two_value_covers(context, js_index, function, &parsed, name),
    };
}

pub fn direct_assertion_is_trivial(
    context: *const Context,
    js_index: *const Index,
    function: Function,
    statement: View,
) bool {
    assert(is_javascript(context));
    assert(statement == .javascript);
    assert(function.view == .javascript);

    const parsed = parse_assertion_call(context, statement) orelse return false;

    if (parsed.expect_chain) {
        return expect_chain_is_trivial(context, &parsed);
    }

    return switch (parsed.kind) {
        .fail => true,
        .if_error => false,
        .single_condition => single_condition_is_trivial(
            context,
            js_index,
            function,
            parsed.arguments,
        ),
        .two_value => two_value_is_trivial(context, js_index, function, &parsed),
    };
}

pub fn condition_covers(
    context: *const Context,
    js_index: *const Index,
    function: Function,
    range: TokenRange,
    name: []const u8,
) bool {
    assert(is_javascript(context));
    assert(name.len > 0);
    assert(range.start <= range.end);
    assert(function.view == .javascript);

    if (range.start >= range.end) return false;

    const peeled = peel_negation_and_parens(context, range) orelse return false;
    if (disjunction_truth(context, peeled.range) != null) return false;
    return conjunction_covers(context, js_index, function, peeled.range, name);
}

pub fn type_is_a_function(
    context: *const Context,
    js_index: *const Index,
    function: Function,
    parameter: Parameter,
) bool {
    assert(is_javascript(context));
    assert(function.view == .javascript);
    assert(parameter.span.end() <= context.source.len);

    const type_view = parameter.type_of orelse return false;
    const site = type_view.javascript;

    return type_node_is_function(context, js_index, function.view.javascript, &.{
        .site = site,
        .start = site,
    });
}

pub fn type_is_exempt(
    context: *const Context,
    js_index: *const Index,
    function: Function,
    parameter: Parameter,
) bool {
    assert(is_javascript(context));
    assert(function.view == .javascript);
    assert(parameter.node == .javascript);

    const type_view = parameter.type_of orelse return false;
    const type_node = type_view.javascript;

    return type_node_is_exempt(context, js_index, &.{
        .fn_view = function.view.javascript,
        .type_node = type_node,
    });
}

pub fn collect_destructured_bindings(
    context: *const Context,
    js_index: *const Index,
    function: Function,
    parameter: Parameter,
    out: *[parameter_count_max]DestructuredBinding,
) u32 {
    assert(is_javascript(context));
    assert(parameter.node == .javascript);
    assert(function.view == .javascript);

    const root = pattern_root(parameter.node.javascript) orelse return 0;
    const parameter_type = if (parameter.type_of) |held| peel_type_node(held.javascript) else null;
    var count: u32 = 0;
    var current: ?u32 = root.node;

    for (0..root.node_count()) |_| {
        const node_id = current orelse break;
        const held = root.at(node_id);

        current = pattern_advance(root, node_id);

        switch (held.kind()) {
            .identifier_node, .shorthand_property_identifier_pattern, .undefined => {
                var positions = held.positions();
                const token_position = positions.next() orelse continue;
                const name = context.front_text(token_position);
                if (name.len == 0) continue;
                if (count >= parameter_count_max) break;

                const exempt = destructured_binding_exempt(
                    context,
                    js_index,
                    function.view.javascript,
                    &.{ .binding = held, .parameter_type = parameter_type, .root = root },
                );

                out[count] = .{ .exempt = exempt, .name = name };
                count += 1;
            },
            else => {},
        }
    }

    assert(count <= parameter_count_max);

    return count;
}

pub fn span_mentions(context: *const Context, span: Span, name: []const u8) bool {
    assert(is_javascript(context));
    assert(span.end() <= context.source.len);
    assert(name.len > 0);

    const tokens = context.tokens_in(span);

    for (tokens, 0..) |token, position| {
        if (token.kind != .identifier) continue;
        if (!std.mem.eql(u8, context.text(token), name)) continue;
        if (preceded_by_dot(tokens, position)) continue;
        if (token_reads_binding(context, token)) return true;
    }

    return false;
}

fn token_reads_binding(context: *const Context, token: Token) bool {
    assert(is_javascript(context));
    assert(token.end() <= context.source.len);

    const owner = writes.owner_at(context, token.offset) orelse return true;
    if (owner != .javascript) return true;

    const held = owner.javascript;

    switch (held.kind()) {
        .jsx_namespace_name,
        .private_property_identifier,
        .property_identifier,
        .statement_identifier,
        .type_identifier,
        => return false,
        .shorthand_property_identifier => return true,
        .identifier_node => {
            const parent = held.parent() orelse return true;

            return switch (parent.kind()) {
                .break_statement,
                .continue_statement,
                .jsx_namespace_name,
                .labeled_statement,
                => false,
                .jsx_closing_element, .jsx_opening_element, .jsx_self_closing_element => found: {
                    const text = context.text(token);

                    break :found text.len > 0 and !std.ascii.isLower(text[0]);
                },
                .jsx_attribute, .pair => found: {
                    const first = parent.child_first() orelse break :found true;

                    break :found first.node != held.node;
                },
                .member_expression => found: {
                    const first = parent.child_first() orelse break :found true;

                    break :found first.node == held.node;
                },
                else => true,
            };
        },
        else => return true,
    }
}

fn preceded_by_dot(tokens: []const Token, index: usize) bool {
    assert(index < tokens.len);
    assert(tokens.len <= std.math.maxInt(u32));

    var cursor = index;

    for (0..8) |_| {
        if (cursor == 0) return false;

        cursor -= 1;

        if (tokens[cursor].kind == .comment) continue;
        if (tokens[cursor].kind == .newline) continue;
        return tokens[cursor].is_punctuation(.dot);
    }

    return false;
}

fn call_chain_root(expression: JavascriptView) ?JavascriptView {
    assert(expression.kind() == .call_expression);
    assert(expression.node < expression.node_count());

    var current = expression;
    var root = expression;

    for (0..16) |_| {
        switch (current.kind()) {
            .call_expression => {
                root = current;

                const call = current.as_call() orelse return root;
                const callee = call.callee() orelse return root;

                current = callee;
            },
            .instantiation_expression,
            .member_expression,
            .non_null_expression,
            .parenthesized_expression,
            => {
                current = current.child_first() orelse return root;
            },
            else => return root,
        }
    }

    return root;
}

fn expect_chain_valid(options: *const struct { outer: JavascriptView, root: JavascriptView }) bool {
    assert(options.outer.kind() == .call_expression);
    assert(options.root.kind() == .call_expression);

    var current = options.outer;

    for (0..16) |_| {
        if (current.node == options.root.node) return true;

        switch (current.kind()) {
            .call_expression => {
                const call = current.as_call() orelse return false;

                current = call.callee() orelse return false;
            },
            .instantiation_expression,
            .member_expression,
            .non_null_expression,
            .parenthesized_expression,
            => {
                current = current.child_first() orelse return false;
            },
            else => return false,
        }
    }

    return false;
}

fn parse_assertion_call(context: *const Context, statement: View) ?AssertionCall {
    assert(is_javascript(context));
    assert(statement == .javascript);

    const head = assertion_head_index(context, statement) orelse return null;
    const tokens = context.tokens;
    const word = context.text(tokens[head]);
    const called = called_method(context, head) orelse return null;
    const cursor = skip_type_arguments(context, called.after) orelse return null;
    if (!tokens[cursor].is_punctuation(.paren_open)) return null;

    const group = context.pairs.arguments_of(cursor) orelse return null;
    const arguments: TokenRange = .{ .end = group.last, .start = cursor + 1 };

    var result: AssertionCall = .{
        .arguments = arguments,
        .expect_chain = false,
        .head = head,
        .kind = classify_assertion_kind(word, called.method),
        .matcher_count = 0,
        .matchers = undefined,
    };

    if (!std.mem.eql(u8, word, expect_word)) return result;

    collect_expect_matchers(context, group.last, &result);

    return result;
}

fn collect_expect_matchers(context: *const Context, close: u32, result: *AssertionCall) void {
    assert(is_javascript(context));
    assert(close < context.tokens.len);

    const tokens = context.tokens;
    var after = context.significant_after(close) orelse return;

    for (0..matcher_count_max) |_| {
        if (!tokens[after].is_punctuation(.dot)) break;

        const member = context.significant_after(after) orelse break;
        if (!is_member_token(tokens[member])) break;

        const next = context.significant_after(member) orelse break;
        const call_open = skip_type_arguments(context, next) orelse break;

        if (tokens[call_open].is_punctuation(.paren_open)) {
            const matcher = context.pairs.arguments_of(call_open) orelse break;

            result.expect_chain = true;

            if (result.matcher_count < matcher_count_max) {
                const member_name = context.text(tokens[member]);

                result.matchers[result.matcher_count] = .{
                    .arguments = .{ .end = matcher.last, .start = call_open + 1 },
                    .equality = scan.word_in(&equality_matchers, member_name),
                };

                result.matcher_count += 1;
            }

            after = context.significant_after(matcher.last) orelse break;

            continue;
        }

        if (tokens[call_open].is_punctuation(.dot)) {
            after = call_open;

            continue;
        }

        break;
    }
}

fn classify_assertion_kind(word: []const u8, method: ?[]const u8) AssertionCall.Kind {
    assert(word.len > 0);
    if (method) |held| assert(held.len > 0);

    if (std.mem.eql(u8, word, invariant_word)) return .single_condition;
    if (std.mem.eql(u8, word, expect_word)) return .single_condition;

    const name = method orelse return .single_condition;
    if (std.mem.eql(u8, name, ok_word)) return .single_condition;
    if (std.mem.eql(u8, name, strict_word)) return .single_condition;
    if (std.mem.eql(u8, name, fail_word)) return .fail;
    if (std.mem.eql(u8, name, if_error_word)) return .if_error;
    if (scan.word_in(&two_value_methods, name)) return .two_value;
    return .single_condition;
}

fn skip_assert_members(
    context: *const Context,
    start: u32,
) ?CalledMethod {
    assert(is_javascript(context));
    assert(start < context.tokens.len);

    const tokens = context.tokens;
    var cursor = start;
    var method: ?[]const u8 = null;

    for (0..2) |step| {
        if (!tokens[cursor].is_punctuation(.dot)) return .{ .after = cursor, .method = method };

        const member = context.significant_after(cursor) orelse return null;
        if (!is_member_token(tokens[member])) return null;

        const name = context.text(tokens[member]);
        const after = context.significant_after(member) orelse return null;

        method = name;
        cursor = after;

        if (step == 0) {
            if (std.mem.eql(u8, name, strict_word)) continue;
        }

        return .{ .after = cursor, .method = method };
    }

    return .{ .after = cursor, .method = method };
}

fn skip_type_arguments(context: *const Context, start: u32) ?u32 {
    assert(is_javascript(context));
    assert(start < context.tokens.len);

    const tokens = context.tokens;
    if (!tokens[start].is_punctuation(.less)) return start;
    if (!std.mem.eql(u8, context.text(tokens[start]), "<")) return start;

    var angle_depth: u32 = 1;
    var group_depth: u32 = 0;

    for (start + 1..tokens.len) |position| {
        const index: u32 = @intCast(position);
        const token = tokens[index];
        const kind = token.exact_kind(JavascriptKind);

        if (token.opens_a_group_or_block()) {
            group_depth += 1;

            continue;
        }

        if (closes_group_or_block(token)) {
            group_depth -|= 1;

            continue;
        }

        if (group_depth > 0) continue;

        if (kind == .less) {
            angle_depth += 1;

            continue;
        }

        if (closing_angle_count(kind)) |closings| {
            angle_depth -|= closings;

            if (angle_depth == 0) return context.significant_after(index);
        }
    }

    return null;
}

fn split_arguments(
    context: *const Context,
    range: TokenRange,
    out: *[argument_count_max]TokenRange,
) u32 {
    assert(range.start <= range.end);
    assert(range.end <= context.tokens.len);

    if (range.start >= range.end) return 0;

    var count: u32 = 0;
    var depth: u32 = 0;
    var start = range.start;

    for (range.start..range.end) |position| {
        const index: u32 = @intCast(position);
        const token = context.tokens[index];

        if (control.opens_a_nesting(context, token)) {
            depth += 1;

            continue;
        }

        if (control.closes_a_nesting(context, token)) {
            depth -|= 1;

            continue;
        }

        if (depth > 0) continue;
        if (!token.is_punctuation(.comma)) continue;

        if (trim_range(context, .{ .end = index, .start = start })) |argument| {
            if (count < argument_count_max) {
                out[count] = argument;
                count += 1;
            }
        }

        start = index + 1;
    }

    if (trim_range(context, .{ .end = range.end, .start = start })) |tail| {
        if (count < argument_count_max) {
            out[count] = tail;
            count += 1;
        }
    }

    assert(count <= argument_count_max);

    return count;
}

fn nth_argument_mentions(
    context: *const Context,
    range: TokenRange,
    ordinal: u32,
    name: []const u8,
) bool {
    assert(range.start <= range.end);
    assert(name.len > 0);

    var arguments: [argument_count_max]TokenRange = undefined;
    const count = split_arguments(context, range, &arguments);
    if (ordinal >= count) return false;
    return range_mentions(context, arguments[ordinal], name);
}

fn expect_chain_covers(
    context: *const Context,
    js_index: *const Index,
    function: Function,
    parsed: *const AssertionCall,
    name: []const u8,
) bool {
    assert(parsed.expect_chain);
    assert(name.len > 0);

    var expect_arguments: [argument_count_max]TokenRange = undefined;
    const expect_count = split_arguments(context, parsed.arguments, &expect_arguments);
    if (expect_count == 0) return false;

    const actual = expect_arguments[0];

    for (parsed.matchers[0..parsed.matcher_count]) |matcher| {
        var matcher_arguments: [argument_count_max]TokenRange = undefined;
        const matcher_count = split_arguments(context, matcher.arguments, &matcher_arguments);

        if (matcher.equality) {
            if (matcher_count > 0) {
                if (same_single_identifier(context, .{
                    .left = actual,
                    .right = matcher_arguments[0],
                }) != null) {
                    return false;
                }
            }
        }

        for (matcher_arguments[0..matcher_count]) |argument| {
            if (range_mentions(context, argument, name)) return true;
        }
    }

    if (range_mentions(context, actual, name)) return true;
    _ = js_index;
    _ = function;
    return false;
}

fn expect_chain_is_trivial(context: *const Context, parsed: *const AssertionCall) bool {
    assert(is_javascript(context));
    assert(parsed.expect_chain);

    var expect_arguments: [argument_count_max]TokenRange = undefined;
    const expect_count = split_arguments(context, parsed.arguments, &expect_arguments);
    if (expect_count == 0) return true;

    const actual = expect_arguments[0];

    for (parsed.matchers[0..parsed.matcher_count]) |matcher| {
        if (!matcher.equality) continue;

        var matcher_arguments: [argument_count_max]TokenRange = undefined;
        const matcher_count = split_arguments(context, matcher.arguments, &matcher_arguments);
        if (matcher_count == 0) continue;

        if (same_single_identifier(context, .{
            .left = actual,
            .right = matcher_arguments[0],
        }) != null) return true;
    }

    return false;
}

fn two_value_is_trivial(
    context: *const Context,
    js_index: *const Index,
    function: Function,
    parsed: *const AssertionCall,
) bool {
    assert(is_javascript(context));
    assert(parsed.kind == .two_value);
    assert(function.view == .javascript);

    var arguments: [argument_count_max]TokenRange = undefined;
    const count = split_arguments(context, parsed.arguments, &arguments);
    if (count == 0) return true;
    if (count < 2) return false;

    return two_value_self_comparison_trivial(
        context,
        js_index,
        function,
        parsed.head,
        arguments[0..2],
    );
}

fn single_condition_is_trivial(
    context: *const Context,
    js_index: *const Index,
    function: Function,
    range: TokenRange,
) bool {
    assert(is_javascript(context));
    assert(range.start <= range.end);
    assert(function.view == .javascript);

    var arguments: [argument_count_max]TokenRange = undefined;
    const count = split_arguments(context, range, &arguments);
    if (count == 0) return true;

    const peeled = peel_negation_and_parens(context, arguments[0]) orelse return true;
    if (disjunction_truth(context, peeled.range) != null) return true;
    return conjunction_wholly_trivial(context, js_index, function, peeled.range);
}

fn conjunction_wholly_trivial(
    context: *const Context,
    js_index: *const Index,
    function: Function,
    range: TokenRange,
) bool {
    assert(range.start < range.end);
    assert(range.end <= context.tokens.len);
    assert(function.view == .javascript);

    var depth: u32 = 0;
    var part_start = range.start;

    for (context.tokens[range.start..range.end], range.start..) |token, cursor| {
        if (control.opens_a_nesting(context, token)) {
            depth += 1;

            continue;
        }

        if (control.closes_a_nesting(context, token)) {
            depth -|= 1;

            continue;
        }

        if (depth > 0) continue;
        if (!token.is_punctuation(.ampersand_double)) continue;

        const part_end: u32 = @intCast(cursor);

        if (part_start < part_end) {
            const part: TokenRange = .{ .end = part_end, .start = part_start };
            if (!atom_is_trivial(context, js_index, function, part)) return false;
        }

        part_start = part_end + 1;
    }

    if (part_start < range.end) {
        const tail: TokenRange = .{ .end = range.end, .start = part_start };
        if (!atom_is_trivial(context, js_index, function, tail)) return false;
    }

    return true;
}

fn atom_is_trivial(
    context: *const Context,
    js_index: *const Index,
    function: Function,
    part: TokenRange,
) bool {
    assert(part.start < part.end);
    assert(part.end <= context.tokens.len);
    assert(function.view == .javascript);

    if (atom_truth(context, part) != null) return true;
    return atom_is_trivial_self_comparison(context, js_index, function, part);
}

fn two_value_covers(
    context: *const Context,
    js_index: *const Index,
    function: Function,
    parsed: *const AssertionCall,
    name: []const u8,
) bool {
    assert(parsed.kind == .two_value);
    assert(name.len > 0);
    assert(function.view == .javascript);

    var arguments: [argument_count_max]TokenRange = undefined;
    const count = split_arguments(context, parsed.arguments, &arguments);
    if (count == 0) return false;

    const checked_count = @min(count, 2);

    if (checked_count == 2) {
        if (two_value_self_comparison_trivial(
            context,
            js_index,
            function,
            parsed.head,
            arguments[0..2],
        )) return false;
    }

    for (arguments[0..checked_count]) |argument| {
        if (range_mentions(context, argument, name)) return true;
    }

    return false;
}

fn two_value_self_comparison_trivial(
    context: *const Context,
    js_index: *const Index,
    function: Function,
    head: u32,
    pair: []const TokenRange,
) bool {
    assert(is_javascript(context));
    assert(pair.len == 2);
    assert(function.view == .javascript);
    assert(head < pair[0].start);

    const ident = same_single_identifier(context, .{
        .left = pair[0],
        .right = pair[1],
    }) orelse return false;

    const method = assert_method_name(context, head) orelse return false;
    if (scan.word_in(&two_value_strict_equality_methods, method)) return true;
    if (!scan.word_in(&two_value_equality_methods, method)) return false;
    return !parameter_can_be_float(context, js_index, function, ident);
}

fn assert_method_name(context: *const Context, head: u32) ?[]const u8 {
    assert(is_javascript(context));
    assert(head < context.tokens.len);

    const called = called_method(context, head) orelse return null;

    return called.method;
}

fn called_method(context: *const Context, head: u32) ?CalledMethod {
    assert(is_javascript(context));
    assert(head < context.tokens.len);

    const token = context.tokens[head];
    const word = context.text(token);
    const start = context.significant_after(head) orelse return null;
    const named = token.is_keyword(.assert) and !std.mem.eql(u8, word, assert_word);

    if (!named) return skip_assert_members(context, start);
    if (scan.word_in(&.{ expect_word, invariant_word }, word)) {
        return .{ .after = start, .method = null };
    }

    return .{ .after = start, .method = imported_method(context, head) };
}

fn calls_an_assert_namespace(context: *const Context, head: u32) bool {
    assert(is_javascript(context));
    assert(head < context.tokens.len);

    if (context.tokens[head].kind != .identifier) return false;

    const start = context.significant_after(head) orelse return false;
    if (!context.tokens[start].is_punctuation(.dot)) return false;

    const skipped = skip_assert_members(context, start) orelse return false;
    const last = context.significant_before(skipped.after) orelse return false;
    const method = skipped.method orelse return false;
    if (!context.tokens[last].is_keyword(.assert)) return false;

    return !scan.word_in(&.{ assert_word, expect_word, invariant_word }, method);
}

fn imported_method(context: *const Context, head: u32) ?[]const u8 {
    assert(is_javascript(context));
    assert(head < context.tokens.len);

    const word = context.text(context.tokens[head]);
    const bindings = context.front.bindings();
    const reference = bindings.reference_bound_named(context.tokens[head].span()) orelse
        return assert_method_of(word);

    const bound = switch (bindings.reference_at(reference).resolution) {
        .bound => |index| index,
        .builtin, .external, .maybe, .unresolved => return assert_method_of(word),
    };
    if (bound >= bindings.count()) return assert_method_of(word);

    const position = context.lexer_index_from(bindings.at(bound).name.offset);
    if (position >= context.tokens.len) return assert_method_of(word);

    return assert_method_of(written_name(context, position));
}

fn assert_method_of(name: []const u8) ?[]const u8 {
    assert(name.len > 0);
    assert(name.len <= std.math.maxInt(u32));

    if (scan.word_in(&two_value_methods, name)) return name;
    return if (scan.word_in(&.{ fail_word, if_error_word, ok_word }, name)) name else null;
}

fn written_name(context: *const Context, position: u32) []const u8 {
    assert(is_javascript(context));
    assert(position < context.tokens.len);

    const tokens = context.tokens;
    const own = context.text(tokens[position]);

    if (context.significant_before(position)) |before| {
        if (scan.word_in(&.{ ":", "as" }, context.text(tokens[before]))) {
            const original = context.significant_before(before) orelse return own;

            return context.text(tokens[original]);
        }
    }

    const equal = context.significant_after(position) orelse return own;
    if (!std.mem.eql(u8, context.text(tokens[equal]), "=")) return own;

    var last = context.significant_after(equal) orelse return own;

    for (0..namespace_depth_max) |_| {
        const dot = context.significant_after(last) orelse break;
        if (!tokens[dot].is_punctuation(.dot)) break;

        last = context.significant_after(dot) orelse break;
    }

    return context.text(tokens[last]);
}

fn single_condition_covers(
    context: *const Context,
    js_index: *const Index,
    function: Function,
    range: TokenRange,
    name: []const u8,
) bool {
    assert(is_javascript(context));
    assert(name.len > 0);
    assert(function.view == .javascript);
    assert(range.start <= range.end);

    var arguments: [argument_count_max]TokenRange = undefined;
    const count = split_arguments(context, range, &arguments);
    if (count == 0) return false;

    const peeled = peel_negation_and_parens(context, arguments[0]) orelse return false;
    if (disjunction_truth(context, peeled.range) != null) return false;
    return conjunction_covers(context, js_index, function, peeled.range, name);
}

fn conjunction_covers(
    context: *const Context,
    js_index: *const Index,
    function: Function,
    range: TokenRange,
    name: []const u8,
) bool {
    assert(range.start < range.end);
    assert(name.len > 0);
    assert(function.view == .javascript);

    var depth: u32 = 0;
    var part_start = range.start;
    var covered = false;

    for (context.tokens[range.start..range.end], range.start..) |token, cursor| {
        if (control.opens_a_nesting(context, token)) {
            depth += 1;

            continue;
        }

        if (control.closes_a_nesting(context, token)) {
            depth -|= 1;

            continue;
        }

        if (depth > 0) continue;
        if (!token.is_punctuation(.ampersand_double)) continue;

        const part_end: u32 = @intCast(cursor);

        if (part_start < part_end) {
            const part: TokenRange = .{ .end = part_end, .start = part_start };
            if (atom_truth(context, part) == false) return false;
            if (conjunct_covers(context, js_index, function, part, name)) covered = true;
        }

        part_start = part_end + 1;
    }

    if (part_start < range.end) {
        const tail: TokenRange = .{ .end = range.end, .start = part_start };
        if (atom_truth(context, tail) == false) return false;
        if (conjunct_covers(context, js_index, function, tail, name)) covered = true;
    }

    return covered;
}

fn conjunct_covers(
    context: *const Context,
    js_index: *const Index,
    function: Function,
    part: TokenRange,
    name: []const u8,
) bool {
    assert(part.start < part.end);
    assert(name.len > 0);

    if (atom_truth(context, part) != null) return false;
    if (atom_is_trivial_self_comparison(context, js_index, function, part)) return false;
    return range_mentions(context, part, name);
}

fn atom_is_trivial_self_comparison(
    context: *const Context,
    js_index: *const Index,
    function: Function,
    operand: TokenRange,
) bool {
    assert(is_javascript(context));
    assert(operand.start < operand.end);
    assert(function.view == .javascript);

    const peeled = peel_negation_and_parens(context, operand) orelse return false;
    const comparison = split_comparison(context, peeled.range) orelse return false;

    const ident = same_single_identifier(context, .{
        .left = comparison.left,
        .right = comparison.right,
    }) orelse return false;

    if (comparison.operator == .less) return true;
    if (comparison.operator == .greater) return true;
    return !parameter_can_be_float(context, js_index, function, ident);
}

fn same_single_identifier(
    context: *const Context,
    pair: struct { left: TokenRange, right: TokenRange },
) ?[]const u8 {
    assert(pair.left.start <= pair.left.end);
    assert(pair.right.start <= pair.right.end);

    const lhs = peel_parens_only(context, pair.left) orelse return null;
    const rhs = peel_parens_only(context, pair.right) orelse return null;
    if (lhs.start + 1 != lhs.end) return null;
    if (rhs.start + 1 != rhs.end) return null;

    const first = context.tokens[lhs.start];
    const second = context.tokens[rhs.start];
    if (first.kind != .identifier) return null;
    if (second.kind != .identifier) return null;

    const name = context.text(first);
    if (!std.mem.eql(u8, name, context.text(second))) return null;
    return name;
}

fn parameter_can_be_float(
    context: *const Context,
    js_index: *const Index,
    function: Function,
    name: []const u8,
) bool {
    assert(is_javascript(context));
    assert(name.len > 0);
    assert(function.view == .javascript);

    var parameters = function.parameters();

    for (0..parameter_count_max + 1) |_| {
        const parameter = parameters.next() orelse break;

        if (parameter.name) |position| {
            if (!std.mem.eql(u8, context.front_text(position), name)) continue;

            const type_view = parameter.type_of orelse return true;

            return type_node_can_be_float(context, js_index, &.{
                .fn_view = function.view.javascript,
                .start = type_view.javascript,
            });
        }

        if (destructured_binding_type(context, parameter, name)) |found| {
            return switch (found) {
                .untyped => true,
                .typed => |node| type_node_can_be_float(context, js_index, &.{
                    .fn_view = function.view.javascript,
                    .start = node,
                }),
            };
        }
    }

    return true;
}

fn destructured_binding_type(
    context: *const Context,
    parameter: Parameter,
    name: []const u8,
) ?union(enum) { typed: JavascriptView, untyped } {
    assert(is_javascript(context));
    assert(name.len > 0);
    assert(parameter.node == .javascript);

    const root = pattern_root(parameter.node.javascript) orelse return null;
    const parameter_type = if (parameter.type_of) |held| peel_type_node(held.javascript) else null;
    var current: ?u32 = root.node;

    for (0..root.node_count()) |_| {
        const node_id = current orelse break;
        const held = root.at(node_id);

        current = pattern_advance(root, node_id);

        switch (held.kind()) {
            .identifier_node, .shorthand_property_identifier_pattern, .undefined => {
                var positions = held.positions();
                const token_position = positions.next() orelse continue;
                if (!std.mem.eql(u8, context.front_text(token_position), name)) continue;

                const member = inline_member_type(
                    context,
                    &.{ .binding = held, .root = root },
                    parameter_type,
                ) orelse {
                    return .untyped;
                };

                if (member.optional) {
                    if (!member.has_default) return .untyped;
                }

                return .{ .typed = member.type_node };
            },
            else => {},
        }
    }

    return null;
}

fn type_node_can_be_float(
    context: *const Context,
    js_index: *const Index,
    options: *const struct { fn_view: JavascriptView, start: JavascriptView },
) bool {
    assert(is_javascript(context));
    assert(options.start.node < options.start.node_count());
    assert(options.fn_view.node < context.front.node_count());

    var stack: [type_walk_max]JavascriptView = undefined;
    var stack_length: u32 = 1;
    var hops: u32 = 0;

    stack[0] = options.start;

    for (0..type_walk_max * 2) |_| {
        if (stack_length == 0) return false;

        stack_length -= 1;

        const current = peel_type_node(stack[stack_length]);

        switch (type_node_float_step(context, js_index, &.{
            .current = current,
            .fn_view = options.fn_view,
        })) {
            .can_float => return true,
            .non_float => {},
            .push_children => push_type_children(current, &stack, &stack_length),
            .follow => |next| {
                if (hops < alias_depth_max) {
                    if (stack_length < type_walk_max) {
                        stack[stack_length] = next;
                        stack_length += 1;
                        hops += 1;
                    }
                }
            },
        }
    }

    return true;
}

fn type_node_float_step(
    context: *const Context,
    js_index: *const Index,
    options: *const struct { current: JavascriptView, fn_view: JavascriptView },
) FloatStep {
    assert(is_javascript(context));
    assert(options.current.node < options.current.node_count());

    return switch (options.current.kind()) {
        .predefined_type => if (scan.word_in(
            &non_float_predefined,
            scan.trim_ascii(options.current.text(context.source)),
        )) .non_float else .can_float,
        .literal_type => if (options.current.child_first()) |child|
            if (child.kind() == .number_node) .can_float else .non_float
        else
            .non_float,
        .union_type, .intersection_type => .push_children,
        .type_identifier => identifier_float_step(context, js_index, &.{
            .current = options.current,
            .fn_view = options.fn_view,
        }),
        .nested_type_identifier => if (find_alias_rhs(
            context,
            js_index,
            options.current,
            scan.trim_ascii(options.current.text(context.source)),
        )) |rhs| .{ .follow = rhs } else .non_float,
        .array_type,
        .constructor_type,
        .function_type,
        .generic_type,
        .object_type,
        .template_literal_type,
        .tuple_type,
        => .non_float,
        else => .can_float,
    };
}

fn identifier_float_step(
    context: *const Context,
    js_index: *const Index,
    options: *const struct { current: JavascriptView, fn_view: JavascriptView },
) FloatStep {
    assert(options.current.kind() == .type_identifier);
    assert(is_javascript(context));

    const text = scan.trim_ascii(options.current.text(context.source));
    if (text.len == 0) return .non_float;
    if (std.mem.eql(u8, text, "Number")) return .can_float;
    if (scan.word_in(&.{ "BigInt", "Boolean", "Object", "String", "Symbol" }, text)) {
        return .non_float;
    }

    if (type_parameter_constraint(context, options.fn_view, text)) |bound| {
        if (bound.constrained) return .{ .follow = bound.node };
        return .can_float;
    }

    if (find_alias_rhs(context, js_index, options.current, text)) |rhs| return .{ .follow = rhs };
    return .non_float;
}

fn push_type_children(
    parent: JavascriptView,
    stack: *[type_walk_max]JavascriptView,
    stack_length: *u32,
) void {
    assert(parent.node < parent.node_count());
    assert(stack_length.* <= type_walk_max);

    var children = parent.children();

    for (0..children.remaining) |_| {
        const child = children.next() orelse break;
        if (stack_length.* >= type_walk_max) break;

        stack[stack_length.*] = child;
        stack_length.* += 1;
    }
}

fn type_node_is_exempt(
    context: *const Context,
    js_index: *const Index,
    options: *const struct { fn_view: JavascriptView, type_node: JavascriptView },
) bool {
    assert(is_javascript(context));
    assert(options.type_node.node < options.type_node.node_count());

    const peeled = peel_type_node(options.type_node);

    if (type_node_is_function(context, js_index, options.fn_view, &.{
        .site = peeled,
        .start = peeled,
    })) return true;

    return type_node_is_closed(context, js_index, &.{
        .fn_view = options.fn_view,
        .start = peeled,
    });
}

fn type_node_is_closed(
    context: *const Context,
    js_index: *const Index,
    options: *const struct { fn_view: JavascriptView, start: JavascriptView },
) bool {
    assert(options.fn_view.node < options.fn_view.node_count());
    assert(is_javascript(context));
    assert(options.start.node < options.start.node_count());

    var stack: [type_walk_max]JavascriptView = undefined;
    var stack_length: u32 = 1;
    var hops: u32 = 0;

    stack[0] = options.start;

    for (0..type_walk_max * 2) |_| {
        if (stack_length == 0) return true;

        stack_length -= 1;

        const current = peel_type_node(stack[stack_length]);

        switch (current.kind()) {
            .constructor_type, .function_type, .literal_type => {},
            .predefined_type => {
                const text = scan.trim_ascii(current.text(context.source));
                if (!scan.word_in(&closed_predefined, text)) return false;
            },
            .union_type => {
                if (!push_union_members(current, &stack, &stack_length)) return false;
            },
            .nested_type_identifier, .type_identifier => {
                if (type_node_is_enum(context, js_index, current)) continue;

                if (type_node_is_function(context, js_index, options.fn_view, &.{
                    .site = current,
                    .start = current,
                })) continue;

                if (hops >= alias_depth_max) return false;

                const target = closed_type_target(context, js_index, &.{
                    .current = current,
                    .fn_view = options.fn_view,
                }) orelse return false;

                if (stack_length >= type_walk_max) return false;

                stack[stack_length] = target;
                stack_length += 1;
                hops += 1;
            },
            else => return false,
        }
    }

    return false;
}

fn push_union_members(
    union_node: JavascriptView,
    stack: *[type_walk_max]JavascriptView,
    stack_length: *u32,
) bool {
    assert(union_node.kind() == .union_type);
    assert(stack_length.* <= type_walk_max);

    var children = union_node.children();
    var pushed: u32 = 0;

    for (0..children.remaining) |_| {
        const child = children.next() orelse break;
        if (stack_length.* >= type_walk_max) return false;

        stack[stack_length.*] = child;
        stack_length.* += 1;
        pushed += 1;
    }

    return pushed > 0;
}

fn closed_type_target(
    context: *const Context,
    js_index: *const Index,
    options: *const struct { current: JavascriptView, fn_view: JavascriptView },
) ?JavascriptView {
    assert(is_javascript(context));
    assert(options.current.node < options.current.node_count());

    const raw = scan.trim_ascii(options.current.text(context.source));
    if (raw.len == 0) return null;

    if (options.current.kind() == .type_identifier) {
        if (type_parameter_constraint(context, options.fn_view, raw)) |bound| {
            return if (bound.constrained) bound.node else null;
        }
    }

    return find_non_generic_alias_rhs(context, js_index, options.current, raw);
}

fn find_non_generic_alias_rhs(
    context: *const Context,
    js_index: *const Index,
    site: JavascriptView,
    reference: []const u8,
) ?JavascriptView {
    assert(is_javascript(context));
    assert(reference.len > 0);
    assert(site.node < context.front.node_count());

    const leaf = segment_last(reference);

    for (js_index.aliases[0..js_index.alias_count]) |entry| {
        if (entry.generic) continue;
        if (!std.mem.eql(u8, entry.name, leaf)) continue;
        if (declaration_matches_reference(context, entry.node, site, reference)) {
            return context.view(entry.rhs).javascript;
        }
    }

    if (!js_index.alias_overflowed) return null;
    return scan_non_generic_alias_rhs(context, site, reference);
}

fn scan_non_generic_alias_rhs(
    context: *const Context,
    site: JavascriptView,
    reference: []const u8,
) ?JavascriptView {
    assert(is_javascript(context));
    assert(reference.len > 0);
    assert(site.node < context.front.node_count());

    const leaf = segment_last(reference);
    const query: script_names.Query = .{ .name = reference, .site = site, .wanted = .type };

    switch (script_names.referenced(context, &query)) {
        .absent => return null,
        .node => |found| {
            const parsed = alias_at(context, found.node) orelse return null;
            if (parsed.generic) return null;
            return context.view(parsed.rhs).javascript;
        },
        .unindexed => {},
    }

    for (context.front.nodes_of(.declaration)) |position| {
        const held = context.view(position);
        if (held != .javascript) continue;
        if (held.javascript.kind() != .type_alias_declaration) continue;

        const parsed = alias_parts(context, held.javascript) orelse continue;
        if (parsed.generic) continue;
        if (!std.mem.eql(u8, parsed.name, leaf)) continue;
        if (declaration_matches_reference(context, position, site, reference)) {
            return context.view(parsed.rhs).javascript;
        }
    }

    return null;
}

fn type_node_is_function(
    context: *const Context,
    js_index: *const Index,
    fn_view: ?JavascriptView,
    options: *const struct { site: JavascriptView, start: JavascriptView },
) bool {
    assert(is_javascript(context));
    assert(options.start.node < options.start.node_count());
    if (fn_view) |held| assert(held.node < context.front.node_count());
    assert(options.site.node < context.front.node_count());

    var stack: [type_walk_max]JavascriptView = undefined;
    var stack_length: u32 = 1;
    var bound_hops: u32 = 0;

    stack[0] = options.start;

    for (0..type_walk_max * 2) |_| {
        if (stack_length == 0) return false;

        stack_length -= 1;

        const current = peel_type_node(stack[stack_length]);

        switch (current.kind()) {
            .constructor_type, .function_type => return true,
            .object_type => {
                if (calls_like_a_function(current)) return true;
            },
            .union_type, .intersection_type => push_type_children(current, &stack, &stack_length),
            .generic_type => {
                if (stack_length < type_walk_max) {
                    const base = current.child_first() orelse continue;

                    stack[stack_length] = base;
                    stack_length += 1;
                }
            },
            .identifier_node, .nested_type_identifier, .type_identifier => {
                const raw = scan.trim_ascii(current.text(context.source));
                if (raw.len == 0) continue;
                if (spells_function_marker(segment_last(raw))) return true;
                if (js_index.has_called_type(raw)) return true;
                if (alias_is_function(context, js_index, options.site, raw)) return true;

                if (bound_hops >= alias_depth_max) continue;

                if (stack_length < type_walk_max) {
                    const target = follow_function_type(
                        context,
                        js_index,
                        fn_view,
                        &.{ .current = current, .site = options.site },
                        raw,
                    ) orelse continue;

                    stack[stack_length] = target;
                    stack_length += 1;
                    bound_hops += 1;
                }
            },
            else => {},
        }
    }

    return false;
}

fn follow_function_type(
    context: *const Context,
    js_index: *const Index,
    fn_view: ?JavascriptView,
    options: *const struct { current: JavascriptView, site: JavascriptView },
    raw: []const u8,
) ?JavascriptView {
    assert(is_javascript(context));
    assert(raw.len > 0);
    assert(options.site.node < context.front.node_count());

    if (bound_type_of(context, fn_view, options.current, raw)) |bound| return bound;
    if (!js_index.alias_overflowed) return null;
    return scan_alias_rhs(context, options.site, raw);
}

fn bound_type_of(
    context: *const Context,
    fn_view: ?JavascriptView,
    current: JavascriptView,
    raw: []const u8,
) ?JavascriptView {
    assert(is_javascript(context));
    assert(raw.len > 0);

    const owner = fn_view orelse return null;
    if (current.kind() != .type_identifier) return null;

    const bound = type_parameter_constraint(context, owner, raw) orelse return null;
    if (!bound.constrained) return null;
    return bound.node;
}

fn type_node_is_enum(
    context: *const Context,
    js_index: *const Index,
    start: JavascriptView,
) bool {
    assert(is_javascript(context));
    assert(start.node < start.node_count());

    const peeled = peel_type_node(start);

    switch (peeled.kind()) {
        .nested_type_identifier, .type_identifier => {},
        else => return false,
    }

    const raw = scan.trim_ascii(peeled.text(context.source));
    if (raw.len == 0) return false;

    if (names_an_enum(context, js_index, peeled, raw)) return true;

    const dot = std.mem.findScalarLast(u8, raw, '.') orelse return false;
    const owner = scan.trim_ascii(raw[0..dot]);
    if (owner.len == 0) return false;

    return names_an_enum(context, js_index, peeled, owner);
}

fn names_an_enum(
    context: *const Context,
    js_index: *const Index,
    site: JavascriptView,
    reference: []const u8,
) bool {
    assert(is_javascript(context));
    assert(reference.len > 0);
    assert(site.node < site.node_count());

    const leaf = segment_last(reference);

    for (js_index.enums[0..js_index.enum_count]) |entry| {
        if (!std.mem.eql(u8, entry.name, leaf)) continue;
        if (declaration_matches_reference(context, entry.node, site, reference)) return true;
    }

    if (!js_index.enum_overflowed) return false;

    const query: script_names.Query = .{ .name = reference, .site = site, .wanted = .type };

    switch (script_names.referenced(context, &query)) {
        .absent => return false,
        .node => |found| return context.view(found.node).javascript.kind() == .enum_declaration,
        .unindexed => {},
    }

    for (context.front.nodes_of(.@"struct")) |position| {
        const held = context.view(position);
        if (held != .javascript) continue;
        if (held.javascript.kind() != .enum_declaration) continue;

        const container = held.as_container() orelse continue;
        const token = container.name_token() orelse continue;
        if (!std.mem.eql(u8, context.front_text(token), leaf)) continue;
        if (declaration_matches_reference(context, position, site, reference)) return true;
    }

    return false;
}

fn alias_is_function(
    context: *const Context,
    js_index: *const Index,
    site: JavascriptView,
    reference: []const u8,
) bool {
    assert(is_javascript(context));
    assert(reference.len > 0);
    assert(site.node < context.front.node_count());

    const leaf = segment_last(reference);

    const lists = [_][]const Index.AliasEntry{
        js_index.aliases[0..js_index.alias_count],
        js_index.derived[0..js_index.derived_count],
    };

    for (lists) |entries| {
        for (entries) |entry| {
            if (entry.is_fn != .yes) continue;
            if (!std.mem.eql(u8, entry.name, leaf)) continue;
            if (declaration_matches_reference(context, entry.node, site, reference)) return true;
        }
    }

    return false;
}

fn find_alias_rhs(
    context: *const Context,
    js_index: *const Index,
    site: JavascriptView,
    reference: []const u8,
) ?JavascriptView {
    assert(is_javascript(context));
    assert(reference.len > 0);
    assert(site.node < context.front.node_count());

    const leaf = segment_last(reference);

    for (js_index.aliases[0..js_index.alias_count]) |entry| {
        if (!std.mem.eql(u8, entry.name, leaf)) continue;
        if (declaration_matches_reference(context, entry.node, site, reference)) {
            return context.view(entry.rhs).javascript;
        }
    }

    if (!js_index.alias_overflowed) return null;
    return scan_alias_rhs(context, site, reference);
}

fn scan_alias_rhs(
    context: *const Context,
    site: JavascriptView,
    reference: []const u8,
) ?JavascriptView {
    assert(is_javascript(context));
    assert(reference.len > 0);
    assert(site.node < context.front.node_count());

    const leaf = segment_last(reference);
    const query: script_names.Query = .{ .name = reference, .site = site, .wanted = .type };

    switch (script_names.referenced(context, &query)) {
        .absent => return null,
        .node => |found| {
            const parsed = alias_at(context, found.node) orelse return null;

            return context.view(parsed.rhs).javascript;
        },
        .unindexed => {},
    }

    for (context.front.nodes_of(.declaration)) |position| {
        const held = context.view(position);
        if (held != .javascript) continue;
        if (held.javascript.kind() != .type_alias_declaration) continue;

        const parsed = alias_parts(context, held.javascript) orelse continue;
        if (!std.mem.eql(u8, parsed.name, leaf)) continue;
        if (declaration_matches_reference(context, position, site, reference)) {
            return context.view(parsed.rhs).javascript;
        }
    }

    return null;
}

fn alias_at(context: *const Context, node: u32) ?AliasParts {
    assert(is_javascript(context));
    assert(node < context.front.node_count());

    const declaration = context.view(node).javascript;
    if (declaration.kind() != .type_alias_declaration) return null;
    return alias_parts(context, declaration);
}

fn alias_parts(context: *const Context, declaration: JavascriptView) ?AliasParts {
    assert(declaration.kind() == .type_alias_declaration);
    assert(declaration.node < declaration.node_count());

    var children = declaration.children();
    const name_node = children.next() orelse return null;
    if (name_node.kind() != .type_identifier) return null;

    const name = scan.trim_ascii(name_node.text(context.source));
    if (name.len == 0) return null;

    var generic = false;
    var rhs: ?JavascriptView = null;

    for (0..children.remaining) |_| {
        const child = children.next() orelse break;

        if (child.kind() == .type_parameters) {
            generic = true;

            continue;
        }

        rhs = child;
    }

    const value = rhs orelse return null;

    return .{ .generic = generic, .name = name, .rhs = value.node };
}

fn declaration_matches_reference(
    context: *const Context,
    declaration_node: u32,
    site: JavascriptView,
    reference: []const u8,
) bool {
    assert(declaration_node < context.front.node_count());
    assert(reference.len > 0);
    assert(site.node < context.front.node_count());

    const declaration = context.view(declaration_node).javascript;
    var namespace_parts: [namespace_depth_max][]const u8 = undefined;
    const namespace_count = collect_enclosing_namespaces(context, declaration, &namespace_parts);

    if (std.mem.findScalarLast(u8, reference, '.')) |dot| {
        const qualifier = scan.trim_ascii(reference[0..dot]);

        return namespaces_match_qualifier(namespace_parts[0..namespace_count], qualifier);
    }

    const query: script_names.Query = .{ .name = reference, .site = site, .wanted = .type };
    if (script_names.binds(context, &query, declaration_node)) |bound| return bound;

    if (namespace_count == 0) {
        return declaration_scope_encloses(&.{ .declaration = declaration, .site = site });
    }

    var current = site;

    for (0..32) |_| {
        if (is_namespace_node(current)) {
            if (current.span().contains(declaration.span().offset)) return true;
        }

        current = current.parent() orelse break;
    }

    return false;
}

fn declaration_scope_encloses(
    options: *const struct { declaration: JavascriptView, site: JavascriptView },
) bool {
    assert(options.declaration.node < options.declaration.node_count());
    assert(options.site.node < options.site.node_count());

    var current = options.declaration;

    for (0..16) |_| {
        const parent = current.parent() orelse return true;

        switch (parent.kind()) {
            .program => return true,
            .statement_block => return parent.span().contains(options.site.span().offset),
            else => current = parent,
        }
    }

    return true;
}

fn collect_enclosing_namespaces(
    context: *const Context,
    node: JavascriptView,
    out: *[namespace_depth_max][]const u8,
) u32 {
    assert(is_javascript(context));
    assert(node.node < node.node_count());

    var reverse: [namespace_depth_max][]const u8 = undefined;
    var count: u32 = 0;
    var current = node;

    for (0..32) |_| {
        const parent = current.parent() orelse break;

        if (namespace_name_of(context, parent)) |text| {
            if (count < namespace_depth_max) {
                reverse[count] = text;
                count += 1;
            }
        }

        current = parent;
    }

    for (0..count) |index| {
        out[index] = reverse[count - 1 - index];
    }

    assert(count <= namespace_depth_max);

    return count;
}

fn namespaces_match_qualifier(parts: []const []const u8, qualifier: []const u8) bool {
    assert(parts.len <= namespace_depth_max);
    assert(qualifier.len <= std.math.maxInt(u32));

    if (parts.len == 0) return false;
    if (qualifier.len == 0) return false;

    var buffer: [256]u8 = undefined;
    var length: usize = 0;

    for (parts) |part| {
        var segments = std.mem.splitScalar(u8, part, '.');

        for (0..part.len + 1) |_| {
            const segment = scan.trim_ascii(segments.next() orelse break);
            if (segment.len == 0) continue;

            if (length > 0) {
                if (length + 1 > buffer.len) return false;

                buffer[length] = '.';
                length += 1;
            }

            if (length + segment.len > buffer.len) return false;

            @memcpy(buffer[length..][0..segment.len], segment);
            length += segment.len;
        }
    }

    var target_buffer: [256]u8 = undefined;
    var target_length: usize = 0;
    var wanted = std.mem.splitScalar(u8, qualifier, '.');

    for (0..qualifier.len + 1) |_| {
        const segment = scan.trim_ascii(wanted.next() orelse break);
        if (segment.len == 0) continue;

        if (target_length > 0) {
            if (target_length + 1 > target_buffer.len) return false;

            target_buffer[target_length] = '.';
            target_length += 1;
        }

        if (target_length + segment.len > target_buffer.len) return false;

        @memcpy(target_buffer[target_length..][0..segment.len], segment);
        target_length += segment.len;
    }

    const full = buffer[0..length];
    const target = target_buffer[0..target_length];
    if (std.mem.eql(u8, full, target)) return true;
    if (full.len <= target.len) return false;
    if (!std.mem.endsWith(u8, full, target)) return false;
    return full[full.len - target.len - 1] == '.';
}

fn type_parameter_constraint(
    context: *const Context,
    fn_view: JavascriptView,
    name: []const u8,
) ?TypeConstraint {
    assert(is_javascript(context));
    assert(name.len > 0);

    const query: script_names.Query = .{ .name = name, .site = fn_view, .wanted = .type_parameter };

    return switch (script_names.declared(context, &query)) {
        .absent => null,
        .node => |found| constraint_of(context.view(found.node).javascript),
        .unindexed => declared_constraint(context, fn_view, name),
    };
}

fn declared_constraint(
    context: *const Context,
    owner: JavascriptView,
    name: []const u8,
) ?TypeConstraint {
    assert(is_javascript(context));
    assert(name.len > 0);

    const list = owner.child_first_of(.type_parameters) orelse return null;
    var parameters = list.children();

    for (0..parameters.remaining) |_| {
        const parameter = parameters.next() orelse break;
        if (parameter.kind() != .type_parameter) continue;

        const ident = parameter.child_first_of(.type_identifier) orelse continue;
        if (!std.mem.eql(u8, scan.trim_ascii(ident.text(context.source)), name)) continue;
        return constraint_of(parameter);
    }

    return null;
}

fn constraint_of(parameter: JavascriptView) TypeConstraint {
    assert(parameter.kind() == .type_parameter);
    assert(parameter.node < parameter.node_count());

    if (parameter.child_first_of(.constraint)) |constraint| {
        if (constraint.child_first()) |bound| return .{ .constrained = true, .node = bound };
    }

    return .{ .constrained = false, .node = parameter };
}

fn peel_type_node(node: JavascriptView) JavascriptView {
    assert(node.node < node.node_count());
    assert(node.token_start() <= node.token_end());

    var current = node;

    for (0..16) |_| {
        switch (current.kind()) {
            .parenthesized_type, .readonly_type, .type_annotation => {
                current = current.child_first() orelse return current;
            },
            else => return current,
        }
    }

    return current;
}

fn spells_function_marker(name: []const u8) bool {
    assert(name.len > 0);
    assert(name.len <= std.math.maxInt(u32));

    if (std.mem.eql(u8, name, function_marker)) return true;
    if (name.len <= function_marker.len) return false;
    if (!std.mem.endsWith(u8, name, function_marker)) return false;

    const before = name[name.len - function_marker.len - 1];

    return std.ascii.isLower(before) or std.ascii.isDigit(before);
}

fn segment_last(text: []const u8) []const u8 {
    assert(text.len > 0);
    assert(text.len <= std.math.maxInt(u32));

    const dot = std.mem.findScalarLast(u8, text, '.') orelse return text;

    return scan.trim_ascii(text[dot + 1 ..]);
}

fn is_member_token(token: Token) bool {
    assert(token.offset <= std.math.maxInt(u32));
    assert(token.length <= std.math.maxInt(u32));

    return switch (token.kind) {
        .identifier, .keyword => true,
        else => false,
    };
}

fn closes_group_or_block(token: Token) bool {
    assert(token.offset <= std.math.maxInt(u32));
    assert(token.length <= std.math.maxInt(u32));

    if (token.closes_a_group()) return true;
    return token.kind == .block_end;
}

fn closing_angle_count(kind: ?JavascriptKind) ?u32 {
    const held = kind orelse return null;

    assert(@backingInt(held) <= std.math.maxInt(u16));

    return switch (held) {
        .greater => 1,
        .greater_greater => 2,
        .greater_greater_greater => 3,
        else => null,
    };
}

fn is_namespace_node(node: JavascriptView) bool {
    assert(node.node < node.node_count());
    assert(node.token_start() <= node.token_end());

    return switch (node.kind()) {
        .internal_module, .module => true,
        else => false,
    };
}

fn namespace_name_of(context: *const Context, node: JavascriptView) ?[]const u8 {
    assert(is_javascript(context));
    assert(node.node < node.node_count());

    if (!is_namespace_node(node)) return null;

    const first = node.child_first() orelse return null;
    if (first.kind() == .string_node) return null;

    const text = scan.trim_ascii(first.text(context.source));
    if (text.len == 0) return null;
    return text;
}

fn pattern_root(node: JavascriptView) ?JavascriptView {
    assert(node.node < node.node_count());
    assert(node.token_start() <= node.token_end());

    var current = node;

    for (0..8) |_| {
        switch (current.kind()) {
            .array_pattern, .object_pattern => return current,
            .assignment_pattern,
            .optional_parameter,
            .required_parameter,
            .rest_pattern,
            => {
                current = child_undecorated(current) orelse return null;
            },
            else => return null,
        }
    }

    return null;
}

fn calls_like_a_function(node: JavascriptView) bool {
    assert(node.node < node.node_count());
    assert(node.token_start() <= node.token_end());

    const body = switch (node.kind()) {
        .object_type => node,
        .interface_declaration => node.child_first_of(.interface_body) orelse
            node.child_first_of(.object_type) orelse return false,
        else => return false,
    };

    var members = body.children();

    for (0..members.remaining) |_| {
        const member = members.next() orelse return false;
        if (member.kind() == .call_signature) return true;
    }

    return false;
}

fn child_undecorated(node: JavascriptView) ?JavascriptView {
    assert(node.node < node.node_count());
    assert(node.token_start() <= node.token_end());

    var children = node.children();

    for (0..children.remaining) |_| {
        const child = children.next() orelse return null;

        switch (child.kind()) {
            .accessibility_modifier, .decorator, .override_modifier => {},
            else => return child,
        }
    }

    return null;
}

fn pattern_child(view: JavascriptView, node: u32) ?u32 {
    assert(node < view.tree.count());
    assert(view.tree.kind_at(node).is_node());

    return switch (view.tree.kind_at(node)) {
        .array_pattern,
        .assignment_pattern,
        .object_assignment_pattern,
        .object_pattern,
        .rest_pattern,
        => view.tree.child_first_of(node),
        .pair_pattern => found: {
            const key = view.tree.child_first_of(node) orelse break :found null;

            break :found view.tree.sibling_next_of(key);
        },
        else => null,
    };
}

fn pattern_advance(root: JavascriptView, node: u32) ?u32 {
    assert(node >= root.node);
    assert(node < root.tree.count());

    if (pattern_child(root, node)) |child| return child;

    var cursor = node;

    for (0..root.tree.count()) |_| {
        if (cursor == root.node) return null;

        const above = root.tree.parent_of(cursor) orelse return null;

        switch (root.tree.kind_at(above)) {
            .array_pattern, .object_pattern => {
                if (root.tree.sibling_next_of(cursor)) |sibling| return sibling;
            },
            else => {},
        }

        cursor = above;
    }

    return null;
}

fn destructured_binding_exempt(
    context: *const Context,
    js_index: *const Index,
    fn_view: JavascriptView,
    options: *const struct {
        binding: JavascriptView,
        parameter_type: ?JavascriptView,
        root: JavascriptView,
    },
) bool {
    assert(is_javascript(context));
    assert(options.binding.node >= options.root.node);
    assert(fn_view.node < context.front.node_count());

    const member = inline_member_type(
        context,
        &.{ .binding = options.binding, .root = options.root },
        options.parameter_type,
    ) orelse return false;

    if (member.optional) {
        if (!member.has_default) return false;
    }

    return type_node_is_exempt(context, js_index, &.{
        .fn_view = fn_view,
        .type_node = member.type_node,
    });
}

fn inline_member_type(
    context: *const Context,
    options: *const struct { binding: JavascriptView, root: JavascriptView },
    parameter_type: ?JavascriptView,
) ?MemberType {
    assert(is_javascript(context));
    assert(options.binding.node >= options.root.node);
    if (parameter_type) |held| assert(held.node < context.front.node_count());

    const typed = parameter_type orelse return null;

    if (options.root.kind() == .object_pattern) {
        if (typed.kind() == .object_type) {
            return inline_object_property_type(context, &.{
                .binding = options.binding,
                .object_type = typed,
                .root = options.root,
            });
        }
    }

    if (options.root.kind() == .array_pattern) {
        if (typed.kind() == .tuple_type) {
            return inline_tuple_element_type(&.{
                .binding = options.binding,
                .root = options.root,
                .tuple_type = typed,
            });
        }
    }

    return null;
}

fn inline_object_property_type(context: *const Context, options: *const struct {
    binding: JavascriptView,
    object_type: JavascriptView,
    root: JavascriptView,
}) ?MemberType {
    assert(options.root.kind() == .object_pattern);
    assert(options.object_type.kind() == .object_type);
    assert(options.binding.node >= options.root.node);

    const key_information = object_binding_key(context, &.{
        .binding = options.binding,
        .root = options.root,
    }) orelse return null;

    var fields = options.object_type.children();

    for (0..fields.remaining) |_| {
        const field = fields.next() orelse break;
        if (field.kind() != .property_signature) continue;

        const property = field.child_first_of(
            .property_identifier,
        ) orelse field.child_first() orelse
            continue;

        if (!std.mem.eql(u8, scan.trim_ascii(property.text(context.source)), key_information.key)) {
            continue;
        }

        const annotation = field.child_first_of(.type_annotation) orelse return null;
        const inner = annotation.child_first() orelse return null;

        return .{
            .has_default = key_information.has_default,
            .optional = field.holds(.question),
            .type_node = inner,
        };
    }

    return null;
}

fn object_binding_key(
    context: *const Context,
    options: *const struct { binding: JavascriptView, root: JavascriptView },
) ?struct { has_default: bool, key: []const u8 } {
    assert(options.root.kind() == .object_pattern);
    assert(options.binding.node >= options.root.node);

    const parent = options.binding.parent() orelse return null;

    if (parent.node == options.root.node) {
        return .{
            .has_default = false,
            .key = scan.trim_ascii(options.binding.text(context.source)),
        };
    }

    if (parent.kind() == .object_assignment_pattern) {
        const owner = parent.parent() orelse return null;
        if (owner.node != options.root.node) return null;

        return .{
            .has_default = true,
            .key = scan.trim_ascii(options.binding.text(context.source)),
        };
    }

    if (parent.kind() == .pair_pattern) {
        const owner = parent.parent() orelse return null;
        if (owner.node != options.root.node) return null;

        const key = parent.child_first() orelse return null;
        if (key.kind() != .property_identifier) return null;
        return .{ .has_default = false, .key = scan.trim_ascii(key.text(context.source)) };
    }

    if (parent.kind() == .assignment_pattern) {
        const pair = parent.parent() orelse return null;
        if (pair.kind() != .pair_pattern) return null;

        const owner = pair.parent() orelse return null;
        if (owner.node != options.root.node) return null;

        const key = pair.child_first() orelse return null;
        if (key.kind() != .property_identifier) return null;
        return .{ .has_default = true, .key = scan.trim_ascii(key.text(context.source)) };
    }

    return null;
}

fn inline_tuple_element_type(options: *const struct {
    binding: JavascriptView,
    root: JavascriptView,
    tuple_type: JavascriptView,
}) ?MemberType {
    assert(options.root.kind() == .array_pattern);
    assert(options.tuple_type.kind() == .tuple_type);

    const parent = options.binding.parent() orelse return null;
    var has_default = false;
    var slot = options.binding;

    if (parent.kind() == .assignment_pattern) {
        const owner = parent.parent() orelse return null;
        if (owner.node != options.root.node) return null;

        has_default = true;
        slot = parent;
    } else if (parent.node == options.root.node) {} else {
        return null;
    }

    var ordinal: u32 = 0;
    var items = options.root.children();

    for (0..items.remaining) |_| {
        const item = items.next() orelse return null;
        if (item.node == slot.node) break;

        ordinal += 1;
    }

    var types = options.tuple_type.children();

    for (0..ordinal) |_| {
        _ = types.next() orelse return null;
    }

    const element = types.next() orelse return null;
    if (element.kind() == .rest_type) return null;

    if (element.kind() == .optional_type) {
        const inner = element.child_first() orelse return null;

        return .{ .has_default = has_default, .optional = true, .type_node = inner };
    }

    return .{ .has_default = has_default, .optional = false, .type_node = element };
}

fn range_mentions(context: *const Context, range: TokenRange, name: []const u8) bool {
    assert(range.start <= range.end);
    assert(name.len > 0);

    if (range.start >= range.end) return false;

    const span = stream.span_of_range(context.tokens, .{
        .start = range.start,
        .until = range.end,
    });

    return span_mentions(context, span, name);
}

fn trim_range(context: *const Context, range: TokenRange) ?TokenRange {
    assert(range.start <= range.end);
    assert(range.end <= context.tokens.len);

    const start = stream.significant_next(context.tokens, .{
        .from = range.start,
        .until = range.end,
    }) orelse return null;

    var end = range.end;

    for (0..range.end - start) |_| {
        if (Token.is_significant(context.tokens[end - 1].kind)) break;

        end -= 1;
    }

    if (start >= end) return null;
    return .{ .end = end, .start = start };
}

fn peel_parens_only(context: *const Context, range: TokenRange) ?TokenRange {
    assert(range.start <= range.end);
    assert(range.end <= context.tokens.len);

    var current = trim_range(context, range) orelse return null;

    for (0..16) |_| {
        const inner = parenthesised_range(context, current) orelse break;

        current = trim_range(context, inner) orelse return null;
    }

    return current;
}

fn peel_negation_and_parens(
    context: *const Context,
    range: TokenRange,
) ?struct { negated: bool, range: TokenRange } {
    assert(range.start <= range.end);
    assert(range.end <= context.tokens.len);

    var current = trim_range(context, range) orelse return null;
    var negated = false;

    for (0..current.end - current.start) |_| {
        if (context.tokens[current.start].is_punctuation(.bang)) {
            if (current.start + 1 >= current.end) return null;

            negated = !negated;

            current = trim_range(context, .{
                .end = current.end,
                .start = current.start + 1,
            }) orelse return null;

            continue;
        }

        const inner = parenthesised_range(context, current) orelse break;

        current = trim_range(context, inner) orelse return null;
    }

    return .{ .negated = negated, .range = current };
}

fn parenthesised_range(context: *const Context, range: TokenRange) ?TokenRange {
    assert(range.start < range.end);
    assert(range.end <= context.tokens.len);

    if (range.start + 2 >= range.end) return null;
    if (!context.tokens[range.start].is_punctuation(.paren_open)) return null;

    const partner = context.pairs.partner_of(range.start) orelse return null;
    if (partner != range.end - 1) return null;

    const inside: TokenRange = .{ .end = partner, .start = range.start + 1 };
    if (control.top_level_punctuation(context, inside, .comma) != null) return null;
    return inside;
}

fn disjunction_truth(context: *const Context, operand: TokenRange) ?bool {
    assert(operand.start < operand.end);
    assert(operand.end <= context.tokens.len);

    var depth: u32 = 0;
    var part_start = operand.start;
    var split = false;
    var all_false = true;

    for (context.tokens[operand.start..operand.end], operand.start..) |token, cursor| {
        if (control.opens_a_nesting(context, token)) {
            depth += 1;

            continue;
        }

        if (control.closes_a_nesting(context, token)) {
            depth -|= 1;

            continue;
        }

        if (depth > 0) continue;
        if (!token.is_punctuation(.bar_double)) continue;

        split = true;

        const part_end: u32 = @intCast(cursor);
        if (part_start >= part_end) return null;

        const value = conjunction_truth(context, .{ .end = part_end, .start = part_start });
        if (value == true) return true;
        if (value == null) all_false = false;

        part_start = part_end + 1;
    }

    if (!split) return conjunction_truth(context, operand);
    if (part_start >= operand.end) return null;

    const tail = conjunction_truth(context, .{ .end = operand.end, .start = part_start });
    if (tail == true) return true;

    if (tail == false) {
        if (all_false) return false;
    }

    return null;
}

fn conjunction_truth(context: *const Context, operand: TokenRange) ?bool {
    assert(operand.start < operand.end);
    assert(operand.end <= context.tokens.len);

    const peeled = peel_negation_and_parens(context, operand) orelse return null;
    const inner = peeled.range;
    const negated = peeled.negated;
    var depth: u32 = 0;
    var part_start = inner.start;
    var split = false;
    var all_true = true;

    for (context.tokens[inner.start..inner.end], inner.start..) |token, cursor| {
        if (control.opens_a_nesting(context, token)) {
            depth += 1;

            continue;
        }

        if (control.closes_a_nesting(context, token)) {
            depth -|= 1;

            continue;
        }

        if (depth > 0) continue;
        if (!token.is_punctuation(.ampersand_double)) continue;

        split = true;

        const part_end: u32 = @intCast(cursor);
        if (part_start >= part_end) return null;

        const value = atom_truth(context, .{ .end = part_end, .start = part_start });
        if (value == false) return false != negated;
        if (value == null) all_true = false;

        part_start = part_end + 1;
    }

    if (!split) {
        const atomic = atom_truth(context, inner) orelse return null;

        return atomic != negated;
    }

    if (part_start >= inner.end) return null;

    const tail = atom_truth(context, .{ .end = inner.end, .start = part_start });
    if (tail == false) return false != negated;

    if (tail == true) {
        if (all_true) return true != negated;
    }

    return null;
}

fn atom_truth(context: *const Context, operand: TokenRange) ?bool {
    assert(operand.start < operand.end);
    assert(operand.end <= context.tokens.len);

    const peeled = peel_negation_and_parens(context, operand) orelse return null;
    const inner = peeled.range;

    if (inner.start + 1 == inner.end) {
        const text = context.text(context.tokens[inner.start]);
        const negated = peeled.negated;
        if (scan.word_in(&.{ "1", "true" }, text)) return true != negated;
        if (scan.word_in(&.{ "0", "false", "null", "undefined" }, text)) return false != negated;
    }

    return null;
}

fn split_comparison(context: *const Context, range: TokenRange) ?CmpSplit {
    assert(range.start < range.end);
    assert(range.end <= context.tokens.len);

    var depth: u32 = 0;
    var found_at: ?u32 = null;
    var found_op: CmpOp = .equal;

    for (context.tokens[range.start..range.end], range.start..) |token, cursor| {
        if (control.opens_a_nesting(context, token)) {
            depth += 1;

            continue;
        }

        if (control.closes_a_nesting(context, token)) {
            depth -|= 1;

            continue;
        }

        if (depth > 0) continue;
        if (token.is_punctuation(.ampersand_double)) return null;
        if (token.is_punctuation(.bar_double)) return null;

        const operator = comparison_operator_of(token) orelse continue;
        if (found_at != null) return null;

        found_at = @intCast(cursor);
        found_op = operator;
    }

    const at = found_at orelse return null;
    const left = trim_range(context, .{ .end = at, .start = range.start }) orelse return null;
    const right = trim_range(context, .{ .end = range.end, .start = at + 1 }) orelse return null;

    return .{ .left = left, .operator = found_op, .right = right };
}

fn comparison_operator_of(token: Token) ?CmpOp {
    assert(token.length <= std.math.maxInt(u32) - token.offset);
    assert(token.length > 0);

    const kind = token.exact_kind(JavascriptKind) orelse return null;

    return switch (kind) {
        .equal_equal, .equal_equal_equal => .equal,
        .bang_equal, .bang_equal_equal => .not_equal,
        .greater => .greater,
        .greater_equal => .greater_equal,
        .less => .less,
        .less_equal => .less_equal,
        else => null,
    };
}

fn slice_contains(items: []const []const u8, needle: []const u8) bool {
    assert(needle.len > 0);
    assert(items.len <= alias_count_max);

    for (items) |item| {
        if (std.mem.eql(u8, item, needle)) return true;
    }

    return false;
}

fn expect_mentions(language: Language, source: []const u8, parts: []const []const u8) !void {
    assert(languages.linted_set.contains(language));
    assert(source.len > 0);
    assert(parts.len > 0);

    var findings = try testing.analyze(assert_parameters, language, source);
    defer findings.deinit();

    if (findings.count() != parts.len) findings.print();

    try std.testing.expectEqual(parts.len, findings.count());

    for (parts, 0..) |part, index| {
        const message = findings.message(@intCast(index));

        try std.testing.expect(std.mem.find(u8, message, part) != null);
    }
}

test "contextual keyword parameters are recognized and asserted in javascript and typescript" {
    const source_javascript = "function g(of) {\n    assert(of > 0);\n    return of;\n}\n";
    const ts_bare = "const f = type => 1;\n";
    const ts_checked = "const f = type => {\n    assert(type > 0);\n    return type;\n};\n";
    const ts_multi = "function h(async: number, readonly: number) {\n" ++
        "    assert(async > 0 && readonly > 0);\n    return async + readonly;\n}\n";

    try testing.expect_quiet(assert_parameters, .javascript, source_javascript);
    try expect_mentions(.typescript, ts_bare, &.{"assert type at entry"});
    try testing.expect_quiet(assert_parameters, .typescript, ts_checked);
    try testing.expect_quiet(assert_parameters, .typescript, ts_multi);
}

test "bodiless typescript signatures are silent regardless of closing token" {
    const source = "interface Reader {\n" ++
        "    read(sector: number): void;\n" ++
        "    seek(offset: number): void\n" ++
        "    write(sector: number): void /* sync */;\n" ++
        "    peek(count: number): void,\n" ++
        "    close(id: number): void }\n" ++
        "declare function open(path: string): void\n" ++
        "abstract class Base {\n" ++
        "    abstract run(steps: number): void\n" ++
        "    overload(x: number): void\n" ++
        "    overload(x: number): void {\n        assert(x > 0);\n    }\n" ++
        "}\n";

    try testing.expect_quiet(assert_parameters, .typescript, source);
}

test "javascript directives and nested declarations leave the entry window open unless they read" {
    const quiet = "function strict(count) {\n    \"use strict\"\n    assert(count > 0);\n}\n\n" ++
        "function strictSemicolon(count) {\n    \"use strict\";\n    assert(count > 0);\n}\n\n" ++
        "function nested(count) {\n    function helper() {\n        return 1;\n    }\n" ++
        "    assert(count > 0);\n    return helper();\n}\n\n" ++
        "function typed(count: number) {\n    class Local {}\n" ++
        "    interface Shape { n: number }\n" ++
        "    enum Mode { A, B }\n    type Id = number;\n    assert(count > 0);\n" ++
        "    return new Local();\n}\n";

    const reads = "function readsBefore(count) {\n" ++
        "    function helper() {\n        return count;\n    }\n" ++
        "    assert(count > 0);\n    return helper();\n}\n";

    try testing.expect_quiet(assert_parameters, .typescript, quiet);
    try expect_mentions(.javascript, reads, &.{"assert count at entry"});
}

test "javascript assertion helpers check matcher arguments and ignore failure messages" {
    const source = "function matcher(actual, expected) {\n" ++
        "    expect(actual).toBe(expected);\n}\n\n" ++
        "function negated(actual, expected) {\n" ++
        "    expect(actual).not.toEqual(expected);\n}\n\n" ++
        "function message(count, label) {\n" ++
        "    invariant(count > 0, 'count for ' + label);\n}\n\n" ++
        "function equalMessage(count, label) {\n" ++
        "    assert.equal(count, 1, label);\n}\n\n" ++
        "function strictEqualMessage(count, label) {\n" ++
        "    assert.strict.equal(count, 1, label);\n}\n\n" ++
        "function expectMessage(actual, label) {\n" ++
        "    expect(actual, label).toBe(1);\n}\n\n" ++
        "function failOnly(label) {\n" ++
        "    assert.fail(label);\n}\n";

    try expect_mentions(.javascript, source, &.{
        "assert label at entry",
        "assert label at entry",
        "assert label at entry",
        "assert label at entry",
        "assert label at entry",
    });
}

test "javascript awaited assertions stay in the entry window" {
    const source = "async function rejects(promise) {\n" ++
        "    await assert.rejects(promise);\n}\n\n" ++
        "async function resolves(promise) {\n" ++
        "    await expect(promise).resolves.toBe(1);\n}\n\n" ++
        "async function both(promise, expected) {\n" ++
        "    await expect(promise).resolves.toEqual(expected);\n}\n";

    try testing.expect_quiet(assert_parameters, .javascript, source);
}

test "javascript unlisted helpers and receiver methods do not count as entry assertions" {
    const source = "function prefixed(count) {\n    assertPositive(count);\n}\n\n" ++
        "function receiver(count) {\n    console.assert(count > 0);\n}\n\n" ++
        "function method(count) {\n    this.expect(count);\n}\n";

    try expect_mentions(.javascript, source, &.{
        "assert count at entry",
        "assert count at entry",
        "assert count at entry",
    });
}

test "javascript if statements and loops holding only assertions count as entry assertions" {
    const quiet = "function branch(count, limit) {\n    if (limit > 0) {\n" ++
        "        assert(count < limit);\n    }\n}\n\n" ++
        "function loop(items) {\n    for (const item of items) {\n" ++
        "        assert(item > 0);\n    }\n}\n\n" ++
        "function braceless(count, limit) {\n    if (limit > 0) assert(count < limit);\n" ++
        "    assert(limit < 10);\n}\n\n" ++
        "function bothBranches(from, to, total) {\n    if (from <= to) assert(to < total);\n" ++
        "    else assert(from < total);\n}\n";

    const mixed = "function sideWork(count, limit) {\n    if (limit > 0) {\n" ++
        "        log(limit);\n        assert(count < limit);\n    }\n}\n\n" ++
        "function trivial(count, limit) {\n    if (limit > 0) assert(true);\n" ++
        "    return count;\n}\n";

    try testing.expect_quiet(assert_parameters, .javascript, quiet);
    try expect_mentions(.javascript, mixed, &.{
        "assert count, limit at entry",
        "assert count, limit at entry",
    });
}

test "javascript returned assertions and expression-bodied arrows do not satisfy entry checks" {
    const source = "function returned(actual) {\n    return expect(actual);\n}\n\n" ++
        "function checked(value) {\n    return invariant(value !== null);\n}\n\n" ++
        "function matched(actual) {\n    return expect(actual).toBe(1);\n}\n\n" ++
        "const arrow = (count) => assert(count > 0);\n";

    try expect_mentions(.javascript, source, &.{
        "assert actual at entry",
        "assert value at entry",
        "assert actual at entry",
        "assert count at entry",
    });
}

test "javascript self-comparison checks for nan while typed non-floats stay trivial" {
    const source_javascript = "function finite(value) {\n    assert(value === value);\n}\n\n" ++
        "function ordering(value) {\n    assert(value < value);\n}\n";

    const source_typescript =
        "function num(value: number) {\n    assert(value === value);\n}\n\n" ++
        "function text(value: string) {\n    assert(value === value);\n}\n\n" ++
        "function both(value: string, count: number) {\n" ++
        "    assert(value === value && count === count);\n}\n";

    try expect_mentions(.javascript, source_javascript, &.{"assert value at entry"});
    try expect_mentions(.typescript, source_typescript, &.{
        "assert value at entry",
        "assert value at entry",
    });
}

test "typescript generic extends bounds that name functions exempt parameters" {
    const source = "type Handler = () => void;\n\n" ++
        "function run<F extends (value: number) => void>(callback: F, count: number) {\n" ++
        "    assert(count > 0);\n    callback(count);\n}\n\n" ++
        "const withKeys = <T extends (event: string) => any>(fn: T, count: number) => {\n" ++
        "    assert(count > 0);\n    return fn;\n};\n\n" ++
        "function aliased<F extends Handler>(callback: F | undefined, count: number) {\n" ++
        "    assert(count > 0);\n    void callback;\n}\n\n" ++
        "function container<F extends Promise<() => void>>(pending: F, count: number) {\n" ++
        "    assert(count > 0);\n    void pending;\n}\n";

    try expect_mentions(.typescript, source, &.{"assert pending at entry"});
}

test "typescript object types, generic containers, and conditional types are not function values" {
    const source = "type AssertEqual<T, U> = (<G>() => G extends T ? 1 : 2) extends " ++
        "(<G>() => G extends U ? 1 : 2) ? true : false;\n\n" ++
        "function click(handlers: { onClick: () => void }, count: number) {\n" ++
        "    assert(count > 0);\n}\n\n" ++
        "function later(pending: Promise<() => void>, count: number) {\n" ++
        "    assert(count > 0);\n}\n\n" ++
        "function check<A, B>(val: AssertEqual<A, B>, count: number) {\n" ++
        "    assert(count > 0);\n    void val;\n}\n";

    try expect_mentions(.typescript, source, &.{
        "assert handlers at entry",
        "assert pending at entry",
        "assert val at entry",
    });
}

test "typescript function type aliases with braces, defaults, declare, namespaces, and unions" {
    const source = "type Brace = (options: { size: number }) => void;\n" ++
        "type Defaulted<T extends unknown[] = []> = (...values: T) => void;\n" ++
        "declare type Declared = () => void;\n" ++
        "namespace inner {\n    export type Nested = () => void;\n}\n" ++
        "type Plain = () => void;\n" ++
        "type Either = Plain | Brace;\n" ++
        "type NonFnDefault<T = () => void> = T | T[];\n\n" ++
        "function use(a: Brace, b: Defaulted, c: Declared, d: inner.Nested, e: Either, " ++
        "count: number) {\n    assert(count > 0);\n}\n\n" ++
        "function nonFn(hook: NonFnDefault<number>, count: number) {\n" ++
        "    assert(count > 0);\n    void hook;\n}\n";

    try expect_mentions(.typescript, source, &.{"assert hook at entry"});
}

test "typescript call signature type parameters and value bindings do not alias callbacks" {
    const source = "interface Grouping<T> {\n" ++
        "    <K, E>(key: (value: T) => K, element: (value: T) => E): void;\n}\n\n" ++
        "type D6 = number;\n" ++
        "const D6 = (a: number) => {\n    assert(a > 0);\n    return a;\n};\n\n" ++
        "function pick<K>(key: K, count: number) {\n    assert(count > 0);\n}\n\n" ++
        "function takes(value: D6, count: number) {\n    assert(count > 0);\n}\n";

    try expect_mentions(.typescript, source, &.{
        "assert key at entry",
        "assert value at entry",
    });
}

test "typescript enums with colon member text or namespace qualifiers are fieldless" {
    const source = "enum Scheme {\n    Http = 'http:',\n    File = 'file:',\n}\n" ++
        "namespace kinds {\n    export enum Kind {\n        A,\n        B,\n    }\n}\n\n" ++
        "function open(scheme: Scheme, kind: kinds.Kind, count: number) {\n" ++
        "    assert(count > 0);\n}\n";

    try testing.expect_quiet(assert_parameters, .typescript, source);
}

test "a typescript namespace block sees the types another block of the namespace exports" {
    const source = "namespace held {\n" ++
        "    export type Handler = (value: number) => void;\n" ++
        "    export enum Kind {\n        First,\n        Second,\n    }\n" ++
        "    type Hidden = (value: number) => void;\n}\n\n" ++
        "namespace held {\n" ++
        "    export function run(call: Handler, hidden: Hidden, kind: Kind, count: number) {\n" ++
        "        assert(count > 0);\n    }\n}\n\n" ++
        "namespace other {\n" ++
        "    export function run(action: Handler, count: number) {\n" ++
        "        assert(count > 0);\n    }\n}\n";

    try expect_mentions(.typescript, source, &.{
        "assert hidden at entry",
        "assert action at entry",
    });
}

test "javascript and typescript destructured parameters check each bound name" {
    const source_javascript = "function first([head, tail]) {\n    return head + tail;\n}\n\n" ++
        "function options({ size, mode }) {\n    return size + mode;\n}\n\n" ++
        "function partial({ size: s, mode = 'a' }) {\n" ++
        "    assert(s > 0);\n    return mode;\n}\n\n" ++
        "function empty({}, []) {\n    return 1;\n}\n";

    const source_typescript =
        "function first([head, tail]: number[]) {\n    return head + tail;\n}\n\n" ++
        "function options({ size, mode }: { size: number; mode: number }) {\n" ++
        "    return size + mode;\n}\n\n" ++
        "function mixed({ size, verbose }: { size: number; verbose: boolean }) {\n" ++
        "    assert(size > 0);\n    return verbose;\n}\n";

    try expect_mentions(.javascript, source_javascript, &.{
        "assert head, tail at entry",
        "assert size, mode at entry",
        "assert mode at entry",
    });

    try expect_mentions(.typescript, source_typescript, &.{
        "assert head, tail at entry",
        "assert size, mode at entry",
    });
}

test "bare arrow parameters are checked in javascript and typescript" {
    const source_javascript = "export const read = sector => {\n    return sector * 2;\n};\n";
    const source_typescript = "export const read = sector => {\n    return sector * 2;\n};\n";
    const quiet = "export const read = sector => {\n" ++
        "    assert(sector > 0);\n    return sector;\n};\n";

    try expect_mentions(.javascript, source_javascript, &.{"assert sector at entry"});
    try expect_mentions(.typescript, source_typescript, &.{"assert sector at entry"});
    try testing.expect_quiet(assert_parameters, .javascript, quiet);
}

test "an unreferenced javascript variadic reports while a forwarded one is quiet" {
    const source = "function ignore(count, ...rest) {\n    assert(count > 0);\n}\n\n" ++
        "function forward(count, ...rest) {\n    assert(count > 0);\n" ++
        "    return target(...rest);\n}\n";

    try expect_mentions(.javascript, source, &.{"assert rest at entry"});
}

test "named and anonymous javascript function expressions are both reporting units" {
    const source = "const read = function readSector(sector) {\n    return sector * 2;\n};\n" ++
        "const anonymous = function (sector) {\n    return sector * 2;\n};\n";

    try expect_mentions(.javascript, source, &.{
        "assert sector at entry",
        "assert sector at entry",
    });
}

test "javascript keys, class members, labels, and jsx attributes do not mention parameters" {
    const source_typescript = "function keyed(size: number, count: number) {\n" ++
        "    assert.deepEqual(count, { size: 1 });\n}\n\n" ++
        "function member(size: number, count: number) {\n" ++
        "    assert.equal(count, class { size = 1; }.name);\n}\n\n" ++
        "function labelled(size: number, count: number) {\n" ++
        "    assert.ok(count > 0 && (() => { size: for (;;) break size; " ++
        "return true; })());\n}\n\n" ++
        "function shorthand(size: number, count: number) {\n" ++
        "    assert.deepEqual(count, { size });\n}\n\n" ++
        "function computed(size: number, count: number) {\n" ++
        "    assert.deepEqual(count, { [size]: 1 });\n}\n\n" ++
        "function initializer(size: number, count: number) {\n" ++
        "    assert.equal(count, class { field = size; }.name);\n}\n";

    const jsx = "function attribute(size, count) {\n" ++
        "    assert.equal(count, <div size=\"1\" />);\n}\n\n" ++
        "function value(size, count) {\n" ++
        "    assert.equal(count, <div prop={size} />);\n}\n";

    try expect_mentions(.typescript, source_typescript, &.{
        "assert size at entry",
        "assert size at entry",
        "assert size at entry",
    });

    try expect_mentions(.javascript, jsx, &.{"assert size at entry"});
}

test "typescript literal unions and aliases of closed types are exempt in TS022" {
    const quiet = "type Direction = \"forward\" | \"backward\";\n" ++
        "type Extended = Direction | \"idle\";\n" ++
        "enum Mode { A, B }\n" ++
        "type ClosedUnion = Mode | \"other\" | null;\n\n" ++
        "function b01(direction: \"forward\" | \"backward\") { return direction; }\n" ++
        "function b02(direction: Direction) { return direction; }\n" ++
        "function b03(flag: true | false) { return flag; }\n" ++
        "function b04(code: 1 | 2 | 3) { return code; }\n" ++
        "function b05(ext: Extended, u: ClosedUnion) { return [ext, u]; }\n";

    const open = "type Open = \"a\" | string;\n" ++
        "function f01(x: \"a\" | number) { return x; }\n" ++
        "function f02(x: Open) { return x; }\n" ++
        "function f03(x: string | null) { return x; }\n";

    try testing.expect_quiet(assert_parameters, .typescript, quiet);
    try expect_mentions(.typescript, open, &.{
        "assert x at entry",
        "assert x at entry",
        "assert x at entry",
    });
}

test "javascript unbound anonymous function expressions are silent like arrows" {
    const quiet = "it('works', function (done) { done(); });\n" ++
        "[1, 2].forEach(function (item) { use(item); });\n" ++
        "it('works too', (done) => { done(); });\n" ++
        "[1, 2].forEach((item) => { use(item); });\n" ++
        "router.use(function (req, res, next) { next(); });\n";

    const reported = "const f = function (sector) { return sector * 2; };\n" ++
        "obj.b = function (x) { return x * 2; };\n" ++
        "it('named', function handler(done) { done(); });\n";

    const default_exports = "export default function (x) { return x * 2; }\n";
    const default_async = "export default async function (x) { return x * 2; }\n";
    const default_generator = "export default function* (x) { yield x; }\n";
    const default_ts = "export default function (x: number): number { return x * 2; }\n";
    const default_call = "export default call(function (x) { return x * 2; });\n";

    try testing.expect_quiet(assert_parameters, .javascript, quiet);
    try testing.expect_quiet(assert_parameters, .javascript, default_call);
    try expect_mentions(.javascript, reported, &.{
        "assert sector at entry",
        "assert x at entry",
        "assert done at entry",
    });
    try expect_mentions(.javascript, default_exports, &.{"assert x at entry"});
    try expect_mentions(.javascript, default_async, &.{"assert x at entry"});
    try expect_mentions(.javascript, default_generator, &.{"assert x at entry"});
    try expect_mentions(.typescript, default_ts, &.{"assert x at entry"});
}

test "lambdas bound through members, indexes, parens, and casts report under TS022" {
    const source_javascript = "obj.b = (x) => x * 2;\n" ++
        "this.c = (x) => x * 2;\n" ++
        "handlers[\"d\"] = (x) => x * 2;\n" ++
        "exports.i = (x) => { return x * 2; };\n" ++
        "const e = ((x) => x * 2);\n" ++
        "const j = ((x: number) => x * 2) as F;\n" ++
        "const k = ((x: number) => x * 2) satisfies F;\n";

    try expect_mentions(.typescript, source_javascript, &.{
        "assert x at entry",
        "assert x at entry",
        "assert x at entry",
        "assert x at entry",
        "assert x at entry",
        "assert x at entry",
        "assert x at entry",
    });
}
