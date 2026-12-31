const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const languages = @import("../../linter.zig").languages;
const no_dynamic_alloc = @import("no_dynamic_alloc.zig");
const scan = scylla.scan;
const testing = @import("../testing.zig");
const Binding = scylla.Front.Bindings.Binding;
const Context = @import("../context.zig");
const JavascriptKind = scylla.javascript.Kind;
const JavascriptView = scylla.javascript.View;
const Language = scylla.Language;
const Sink = scylla.rule.Sink;
const Span = scylla.Span;
const Token = scylla.Token;
const View = scylla.View;

const ClassInfo = struct {
    body: JavascriptView,
    class_node: u32,
    constructed: bool,
    constructor_node: ?u32,
    name: ?[]const u8,
    super_name: ?[]const u8,
};

const ClassList = struct {
    count: u32,
    items: [class_count_max]ClassInfo,

    const empty: ClassList = .{
        .count = 0,
        .items = undefined,
    };

    fn mark_constructed_node(list: *ClassList, class_node: u32) bool {
        assert(list.count <= class_count_max);

        for (list.items[0..list.count]) |*item| {
            if (item.class_node != class_node) continue;
            if (item.constructed) return false;

            item.constructed = true;

            if (item.super_name) |super| _ = list.mark_constructed_with_bases(super);

            return true;
        }

        return false;
    }

    fn mark_constructed_with_bases(list: *ClassList, name: []const u8) bool {
        assert(list.count <= class_count_max);
        assert(name.len > 0);

        var changed = false;
        var target: ?[]const u8 = name;

        for (0..inheritance_depth_max) |_| {
            const sought = target orelse break;
            var super_next: ?[]const u8 = null;

            for (list.items[0..list.count]) |*item| {
                const item_name = item.name orelse continue;
                if (!std.mem.eql(u8, item_name, sought)) continue;

                if (!item.constructed) {
                    item.constructed = true;
                    changed = true;
                }

                if (super_next == null) super_next = item.super_name;
            }

            target = super_next;
        }

        return changed;
    }

    fn field_watch_at(list: *const ClassList, context: *const Context, offset: u32) ?bool {
        assert(list.count <= class_count_max);
        assert(offset <= context.source.len);

        var current = context.front.enclosing(.declaration, offset);

        for (0..context.front.node_count()) |_| {
            const declaration = current orelse return null;

            if (list.field_of(declaration.javascript, offset)) |field| {
                if (context.function_at(offset)) |function| {
                    if (function.span().offset >= field.span.offset) return null;
                }

                return field.constructed;
            }

            current = declaration.ancestor_of(.declaration);
        }

        return null;
    }

    fn field_of(list: *const ClassList, member: JavascriptView, offset: u32) ?FieldSpan {
        assert(list.count <= class_count_max);
        assert(member.node < member.node_count());

        const value = instance_field_value(member) orelse return null;
        const span = value.span();
        if (!span.contains(offset)) return null;

        const body = member.parent() orelse return null;

        for (list.items[0..list.count]) |*item| {
            if (item.body.node == body.node) {
                return .{ .constructed = item.constructed, .span = span };
            }
        }

        return null;
    }
};

const FieldSpan = struct {
    constructed: bool,
    span: Span,
};

pub const State = struct {
    field_count: u32,
    fields: [field_span_max]FieldSpan,
    overflowed: bool,

    pub const empty: State = .{
        .field_count = 0,
        .fields = undefined,
        .overflowed = false,
    };

    pub fn contains(state: *const State, offset: u32) bool {
        assert(state.field_count <= field_span_max);

        for (state.fields[0..state.field_count]) |field| {
            if (field.constructed) {
                const span: Span = field.span;
                if (span.contains(offset)) return true;
            }
        }

        return false;
    }

    fn innermost_field(state: *const State, offset: u32) ?FieldSpan {
        assert(state.field_count <= field_span_max);

        var best: ?FieldSpan = null;

        for (state.fields[0..state.field_count]) |field| {
            const span: Span = field.span;
            if (!span.contains(offset)) continue;

            if (best) |held| {
                if (span.length < held.span.length) best = field;
            } else {
                best = field;
            }
        }

        return best;
    }

    fn push_field(state: *State, field: FieldSpan) void {
        assert(state.field_count <= field_span_max);
        assert(field.span.length > 0);

        if (state.field_count == field_span_max) {
            state.overflowed = true;

            return;
        }

        state.fields[state.field_count] = field;
        state.field_count += 1;
    }
};

const alias_chain_max: u32 = 4;
const argument_scan_max: u32 = 64;
const class_count_max: u32 = 128;
const constructor_name = "constructor";

pub const extra_allocation_functions = [_][]const u8{
    "Buffer.alloc",
    "Buffer.from",
    "Date",
    "Error",
    "JSON.stringify",
    "Object.entries",
    "Object.fromEntries",
    "Object.keys",
    "Object.values",
    "Promise",
    "RegExp",
    "String",
    "String.fromCharCode",
    "String.fromCodePoint",
    "String.raw",
    "URL",
    "structuredClone",
};

pub const extra_allocation_methods = [_][]const u8{
    "add",
    "flat",
    "flatMap",
    "join",
    "normalize",
    "padEnd",
    "padStart",
    "repeat",
    "replace",
    "replaceAll",
    "set",
    "splice",
    "split",
    "substr",
    "substring",
    "toLocaleLowerCase",
    "toLocaleUpperCase",
    "toLowerCase",
    "toReversed",
    "toSorted",
    "toSpliced",
    "toUpperCase",
    "toWellFormed",
    "trim",
    "trimEnd",
    "trimLeft",
    "trimRight",
    "trimStart",
    "unshift",
    "with",
};

const field_ancestor_max: u32 = 128;
const field_span_max: u32 = 256;
const global_hosts = [_][]const u8{ "globalThis", "window" };
const inheritance_depth_max: u32 = 8;
const normalize_method = "normalize";
const plus_spine_max: u32 = 256;
const string_expression_depth_max: u32 = 64;
const string_expression_steps_max: u32 = 256;
const string_word = "String";
const suffix_none: ?[]const u8 = null;
const to_string_method = "toString";
const unicode_forms = [_][]const u8{ "NFC", "NFD", "NFKC", "NFKD" };
const unwrap_depth_max: u32 = 16;
const listing_string_methods = [_][]const u8{ "match", "matchAll", "split" };

const optional_argument_string_methods = [_][]const u8{
    "normalize",
    "toLocaleLowerCase",
    "toLocaleUpperCase",
};

const measuring_string_members = [_][]const u8{
    "charCodeAt",
    "codePointAt",
    "endsWith",
    "includes",
    "indexOf",
    "isWellFormed",
    "lastIndexOf",
    "length",
    "localeCompare",
    "search",
    "startsWith",
};

const one_or_two_argument_string_methods = [_][]const u8{
    "padEnd",
    "padStart",
    "substr",
    "substring",
};

const zero_argument_string_methods = [_][]const u8{
    "toLowerCase",
    "toUpperCase",
    "toWellFormed",
    "trim",
    "trimEnd",
    "trimLeft",
    "trimRight",
    "trimStart",
};

pub fn is_script(language: Language) bool {
    const result = language == .javascript or language == .typescript;

    if (result) assert(languages.linted_set.contains(language));

    return result;
}

pub fn is_initialization_function(context: *const Context, node: u32, name: []const u8) bool {
    assert(node < context.front.node_count());
    assert(name.len > 0);

    if (!is_script(context.front.language)) return false;
    if (!std.mem.eql(u8, name, constructor_name)) return false;

    const view = context.view(node);
    if (view != .javascript) return false;
    if (view.javascript.kind() != .method_definition) return false;
    if (view.javascript.holds(.static_keyword)) return false;

    const parent = view.javascript.parent() orelse return false;
    return parent.kind() == .class_body;
}

pub fn bound_name(context: *const Context, node: u32, fallback: []const u8) ?[]const u8 {
    assert(is_script(context.front.language));
    assert(node < context.front.node_count());
    assert(fallback.len > 0);

    const view = context.view(node);
    if (view != .javascript) return fallback;

    switch (view.javascript.kind()) {
        .function_declaration, .generator_function_declaration, .method_definition => {
            return fallback;
        },
        .arrow_function, .function_expression, .generator_function => {},
        else => return fallback,
    }

    if (view.javascript.as_function()) |function| {
        if (function.name_token()) |token| {
            const own = context.front_text(token);
            if (own.len > 0) return own;
        }
    }

    const parent = enclosing_binding_parent(view.javascript) orelse return null;

    return switch (parent.kind()) {
        .field_definition, .pair, .public_field_definition => fallback,
        .variable_declarator => declarator_identifier_name(context, parent),
        .assignment_expression => assignment_identifier_name(context, parent),
        else => null,
    };
}

fn enclosing_binding_parent(node: JavascriptView) ?JavascriptView {
    assert(node.node < node.node_count());

    var current = node;

    for (0..unwrap_depth_max) |_| {
        const parent = current.parent() orelse return null;

        switch (parent.kind()) {
            .as_expression,
            .non_null_expression,
            .parenthesized_expression,
            .satisfies_expression,
            .type_assertion,
            => {
                current = parent;

                continue;
            },
            else => return parent,
        }
    }

    return null;
}

fn declarator_identifier_name(context: *const Context, node: JavascriptView) ?[]const u8 {
    assert(node.kind() == .variable_declarator);
    assert(context.source.len <= std.math.maxInt(u32));

    const declarator = node.as_declarator() orelse return null;
    const target = declarator.target() orelse return null;
    if (target.kind() != .identifier_node) return null;

    const text = target.text(context.source);
    return if (text.len > 0) text else null;
}

fn assignment_identifier_name(context: *const Context, node: JavascriptView) ?[]const u8 {
    assert(node.kind() == .assignment_expression);
    assert(context.source.len <= std.math.maxInt(u32));

    const lhs = unwrap_callee(node.child_first() orelse return null);
    if (lhs.kind() != .identifier_node) return null;

    const text = lhs.text(context.source);
    return if (text.len > 0) text else null;
}

pub fn field_watch(context: *const Context, state: *const State, offset: u32) ?bool {
    assert(is_script(context.front.language));
    assert(offset <= context.source.len);

    const field = state.innermost_field(offset) orelse return null;

    if (context.function_at(offset)) |function| {
        if (function.span().offset >= field.span.offset) return null;
    }

    return field.constructed;
}

pub fn in_instance_field(context: *const Context, call: View) bool {
    assert(is_script(context.front.language));
    assert(call == .javascript);

    var current: ?JavascriptView = call.javascript;

    for (0..field_ancestor_max) |_| {
        const held = current orelse return false;

        switch (held.kind()) {
            .field_definition, .public_field_definition => {
                return !held.holds(.static_keyword);
            },
            .class, .class_body, .class_declaration, .program => return false,
            else => {},
        }

        current = held.parent();
    }

    return false;
}

fn collect_classes(context: *const Context) ClassList {
    assert(is_script(context.front.language));
    assert(context.front.node_count() <= std.math.maxInt(u32));

    var list: ClassList = .empty;
    var containers = context.views(.@"struct");

    for (0..containers.remaining) |_| {
        const view = containers.next() orelse break;
        if (list.count == class_count_max) break;
        if (view != .javascript) continue;

        const information = class_information_of(context, view.javascript) orelse continue;

        list.items[list.count] = information;
        list.count += 1;
    }

    assert(list.count <= class_count_max);

    return list;
}

fn class_information_of(context: *const Context, view: JavascriptView) ?ClassInfo {
    assert(is_script(context.front.language));
    assert(view.node < view.node_count());

    switch (view.kind()) {
        .abstract_class_declaration, .class, .class_declaration => {},
        else => return null,
    }

    const body = view.child_first_of(.class_body) orelse return null;
    const name = class_name_of(context, view);
    const super_name = class_super_name_of(context, view);
    const constructor_node = class_constructor_node(context, body);

    return .{
        .body = body,
        .class_node = view.index(),
        .constructed = false,
        .constructor_node = constructor_node,
        .name = name,
        .super_name = super_name,
    };
}

fn class_name_of(context: *const Context, view: JavascriptView) ?[]const u8 {
    assert(view.node < view.node_count());
    assert(context.source.len <= std.math.maxInt(u32));

    if (view.child_first_of(.identifier_node)) |ident| {
        const text = ident.text(context.source);
        if (text.len > 0) return text;
    }

    if (view.child_first_of(.type_identifier)) |ident| {
        const text = ident.text(context.source);
        if (text.len > 0) return text;
    }

    const parent = view.parent() orelse return null;
    if (parent.kind() != .variable_declarator) return null;

    const declarator = parent.as_declarator() orelse return null;
    const target = declarator.target() orelse return null;
    if (target.kind() != .identifier_node) return null;

    const text = target.text(context.source);
    return if (text.len > 0) text else null;
}

fn class_super_name_of(context: *const Context, view: JavascriptView) ?[]const u8 {
    assert(view.node < view.node_count());
    assert(context.source.len <= std.math.maxInt(u32));

    const heritage = view.child_first_of(.class_heritage) orelse return null;
    const extends = heritage.child_first_of(.extends_clause) orelse heritage;
    const base = unwrap_callee(extends.child_first() orelse return null);
    if (base.kind() != .identifier_node) return null;

    const text = base.text(context.source);
    return if (text.len > 0) text else null;
}

fn class_constructor_node(context: *const Context, body: JavascriptView) ?u32 {
    assert(body.kind() == .class_body);
    assert(body.node < body.node_count());

    var members = body.children_of(.method_definition);

    for (0..members.remaining) |_| {
        const member = members.next() orelse break;
        if (member.holds(.static_keyword)) continue;

        const function = member.as_function() orelse continue;
        const token = function.name_token() orelse continue;
        if (std.mem.eql(u8, context.front_text(token), constructor_name)) return member.index();
    }

    return null;
}

fn new_target_name(context: *const Context, call: View) ?[]const u8 {
    assert(is_script(context.front.language));
    assert(call.category() == .call);

    if (call.javascript.kind() != .new_expression) return null;

    const js_call = call.javascript.as_call() orelse return null;
    const callee = unwrap_callee(js_call.callee() orelse return null);
    if (callee.kind() != .identifier_node) return null;

    const text = callee.text(context.source);
    return if (text.len > 0) text else null;
}

fn new_target_class_node(call: View) ?u32 {
    assert(call == .javascript);
    assert(call.category() == .call);

    if (call.javascript.kind() != .new_expression) return null;

    const js_call = call.javascript.as_call() orelse return null;
    const callee = unwrap_callee(js_call.callee() orelse return null);
    if (callee.kind() != .class) return null;

    return callee.index();
}

fn state_from_classes(classes: *const ClassList) State {
    assert(classes.count <= class_count_max);

    var state: State = .empty;

    for (classes.items[0..classes.count]) |*class| {
        var members = class.body.children();

        for (0..members.remaining) |_| {
            const member = members.next() orelse break;
            const value = instance_field_value(member) orelse continue;
            const span = value.span();

            if (span.length > 0) {
                state.push_field(.{ .constructed = class.constructed, .span = span });
            }
        }
    }

    assert(state.field_count <= field_span_max);

    return state;
}

fn instance_field_value(member: JavascriptView) ?JavascriptView {
    assert(member.node < member.node_count());

    switch (member.kind()) {
        .field_definition, .public_field_definition => {},
        else => return null,
    }

    if (member.holds(.static_keyword)) return null;

    const equal = member.token_first(.equal) orelse return null;
    var children = member.children();

    for (0..children.remaining) |_| {
        const child = children.next() orelse return null;
        if (child.token_start() > equal) return child;
    }

    return null;
}

pub fn head_span(context: *const Context, call: View) ?Span {
    assert(is_script(context.front.language));
    assert(call.category() == .call);

    const js_call = call.javascript.as_call() orelse return null;

    if (call.javascript.kind() == .call_expression) {
        if (call.javascript.child_first_of(.arguments) == null) return null;
    }

    const callee = unwrap_callee(js_call.callee() orelse return null);
    const extent = callee.span();
    if (extent.length == 0) return null;

    return trailing_path_span(context, extent);
}

fn trailing_path_span(context: *const Context, extent: Span) ?Span {
    assert(extent.end() <= context.source.len);
    assert(extent.length > 0);

    const tokens = context.tokens_in(extent);
    const leaf = trailing_word_index(tokens) orelse return null;
    var first = leaf;

    for (0..leaf) |_| {
        const dot = significant_previous(tokens, first) orelse break;
        if (tokens[dot].exact_kind(JavascriptKind) != .dot) break;

        const segment = significant_previous(tokens, dot) orelse break;
        if (tokens[segment].kind != .identifier) break;

        first = segment;
    }

    assert(first <= leaf);

    return Span.between(.{ .start = tokens[first].offset, .stop = tokens[leaf].end() });
}

fn trailing_word_index(tokens: []const Token) ?usize {
    assert(tokens.len <= std.math.maxInt(u32));

    const last = significant_previous(tokens, tokens.len) orelse return null;

    return switch (tokens[last].kind) {
        .identifier, .keyword => last,
        else => null,
    };
}

fn significant_previous(tokens: []const Token, limit: usize) ?usize {
    assert(limit <= tokens.len);

    var cursor = limit;

    for (0..limit) |_| {
        cursor -= 1;

        if (Token.is_significant(tokens[cursor].kind)) {
            assert(cursor < limit);

            return cursor;
        }
    }

    return null;
}

pub fn allocates_call(context: *const Context, call: View) bool {
    assert(is_script(context.front.language));
    assert(call.category() == .call);

    const kind = call.javascript.kind();

    if (kind == .call_expression) {
        if (call.javascript.child_first_of(.arguments) == null) return false;
    }

    const js_call = call.javascript.as_call() orelse return false;
    const callee = unwrap_callee(js_call.callee() orelse return false);

    if (callee.kind() == .identifier_node) {
        if (is_listed_function(context, callee.text(context.source))) return true;
        return allocates_aliased_callee(context, callee, suffix_none);
    }

    if (callee.kind() != .member_expression) return false;

    return allocates_member_call(context, &.{ .call = call.javascript, .callee = callee });
}

fn allocates_member_call(
    context: *const Context,
    options: *const struct { call: JavascriptView, callee: JavascriptView },
) bool {
    assert(options.callee.kind() == .member_expression);
    assert(options.call.kind() == .call_expression or options.call.kind() == .new_expression);

    const member = options.callee.as_member() orelse return false;
    const object = unwrap_callee(member.object() orelse return false);
    const property = member.property() orelse return false;
    const leaf = property.text(context.source);
    if (leaf.len == 0) return false;

    if (trailing_object_name(context, object)) |head| {
        if (scan.word_in(&global_hosts, head)) {
            if (is_listed_function(context, leaf)) return true;
        }

        if (is_qualified_function(context, &.{ .head = head, .leaf = leaf })) return true;
    }

    if (object.kind() == .identifier_node) {
        if (allocates_aliased_callee(context, object, leaf)) return true;
    }

    if (options.call.kind() != .call_expression) return false;
    if (!is_listed_method(context, leaf)) return false;
    if (!method_arity_matches(options.call, leaf)) return false;
    if (!std.mem.eql(u8, leaf, normalize_method)) return true;
    if (names_a_unicode_form(context, options.call)) return true;

    return is_string_receiver(context, object);
}

fn names_a_unicode_form(context: *const Context, call: JavascriptView) bool {
    assert(call.kind() == .call_expression);
    assert(call.span().end() <= context.source.len);

    const held = call.as_call() orelse return false;
    var arguments = held.arguments();
    const first = arguments.next() orelse return false;
    if (first.kind() != .string_node) return false;

    const written = first.text(context.source);
    if (written.len < 2) return false;

    return scan.word_in(&unicode_forms, written[1 .. written.len - 1]);
}

fn is_string_receiver(context: *const Context, object: JavascriptView) bool {
    assert(is_script(context.front.language));
    assert(object.node < object.node_count());

    var current = object;

    for (0..string_expression_depth_max) |_| {
        current = unwrap_callee(current);

        switch (current.kind()) {
            .call_expression => {
                if (is_string_operand(context, current)) return true;
                return is_string_call(context, current);
            },
            .identifier_node => {
                const bound = binding_of_span(context, current.span()) orelse return false;
                if (is_typed_as_a_string(context, bound)) return true;

                const value = binding_value_of(context, bound) orelse return false;
                current = value.javascript;
            },
            else => return is_string_operand(context, current),
        }
    }

    return false;
}

fn is_string_call(context: *const Context, call: JavascriptView) bool {
    assert(call.kind() == .call_expression);
    assert(call.span().end() <= context.source.len);

    const callee = unwrap_callee(call.child_first() orelse return false);

    if (callee.kind() == .identifier_node) {
        return std.mem.eql(u8, callee.text(context.source), string_word);
    }

    if (callee.kind() != .member_expression) return false;

    const member = callee.as_member() orelse return false;
    const property = member.property() orelse return false;
    const leaf = property.text(context.source);
    if (scan.word_in(&zero_argument_string_methods, leaf)) return true;
    if (scan.word_in(&one_or_two_argument_string_methods, leaf)) return true;
    return std.mem.eql(u8, leaf, to_string_method);
}

fn is_typed_as_a_string(context: *const Context, bound: Binding) bool {
    assert(bound.name.end() <= context.source.len);
    assert(is_script(context.front.language));

    if (bound.node >= context.front.node_count()) return false;

    var current = context.view(bound.node).javascript;

    for (0..unwrap_depth_max) |_| {
        switch (current.kind()) {
            .optional_parameter, .required_parameter, .variable_declarator => {
                const annotation = current.child_first_of(.type_annotation) orelse return false;
                const written = std.mem.trim(u8, annotation.text(context.source), ": \t\r\n");
                return std.mem.eql(u8, written, "string");
            },
            else => current = current.parent() orelse return false,
        }
    }

    return false;
}

fn allocates_aliased_callee(
    context: *const Context,
    initial: JavascriptView,
    suffix_initial: ?[]const u8,
) bool {
    assert(initial.kind() == .identifier_node);
    assert(is_script(context.front.language));
    if (suffix_initial) |suffix| assert(suffix.len <= context.source.len);

    var head = initial;
    var suffix = suffix_initial;

    for (0..alias_chain_max) |_| {
        const bound = binding_of_span(context, head.span()) orelse return false;

        if (bound.class != .constant) {
            if (bound.class != .local) return false;
        }

        const value_view = binding_value_of(context, bound) orelse return false;
        if (value_view != .javascript) return false;

        const value = unwrap_callee(value_view.javascript);

        if (value.kind() == .identifier_node) {
            const name = value.text(context.source);
            if (name.len == 0) return false;

            if (matches_aliased_identifier(context, name, suffix)) return true;
            if (value.span().offset == head.span().offset) return false;

            head = value;

            continue;
        }

        if (value.kind() != .member_expression) return false;

        const member = value.as_member() orelse return false;
        const object = unwrap_callee(member.object() orelse return false);
        const property = member.property() orelse return false;
        const leaf = property.text(context.source);
        if (leaf.len == 0) return false;

        if (suffix) |tail| {
            return is_qualified_function(context, &.{ .head = leaf, .leaf = tail });
        }

        if (trailing_object_name(context, object)) |object_name| {
            if (matches_aliased_identifier(context, object_name, leaf)) return true;
        }

        if (object.kind() != .identifier_node) return false;
        if (object.span().offset == head.span().offset) return false;

        head = object;
        suffix = leaf;
    }

    return false;
}

fn matches_aliased_identifier(
    context: *const Context,
    head: []const u8,
    suffix: ?[]const u8,
) bool {
    assert(head.len > 0);
    assert(is_script(context.front.language));
    if (suffix) |held| assert(held.len <= context.source.len);

    const tail = suffix orelse return is_listed_function(context, head);

    if (scan.word_in(&global_hosts, head)) {
        if (is_listed_function(context, tail)) return true;
    }

    return is_qualified_function(context, &.{ .head = head, .leaf = tail });
}

fn binding_of_span(context: *const Context, span: Span) ?Binding {
    assert(span.end() <= context.source.len);
    assert(span.length > 0);

    const bindings = context.front.bindings();
    const reference = bindings.reference_bound_named(span) orelse return null;

    return switch (bindings.reference_at(reference).resolution) {
        .bound => |index| if (index < bindings.count()) bindings.at(index) else null,
        .builtin, .external, .maybe, .unresolved => null,
    };
}

fn binding_value_of(context: *const Context, bound: Binding) ?View {
    assert(bound.name.end() <= context.source.len);
    assert(context.source.len <= std.math.maxInt(u32));

    if (bound.node >= context.front.node_count()) return null;

    const declaration = context.view(bound.node).declaring_of().as_declaration() orelse
        return null;

    return declaration.value();
}

fn trailing_object_name(context: *const Context, object: JavascriptView) ?[]const u8 {
    assert(object.node < object.node_count());
    assert(context.source.len <= std.math.maxInt(u32));

    if (object.kind() == .identifier_node) {
        const text = object.text(context.source);
        return if (text.len > 0) text else null;
    }

    if (object.kind() != .member_expression) return null;

    const member = object.as_member() orelse return null;
    const property = member.property() orelse return null;
    const text = property.text(context.source);
    return if (text.len > 0) text else null;
}

fn is_listed_function(context: *const Context, name: []const u8) bool {
    assert(name.len <= context.source.len);
    assert(is_script(context.front.language));

    if (scan.word_listed(context.conventions.allocation_functions, name)) return true;
    return scan.word_listed(&extra_allocation_functions, name);
}

fn is_qualified_function(
    context: *const Context,
    options: *const struct { head: []const u8, leaf: []const u8 },
) bool {
    assert(options.head.len > 0);
    assert(options.leaf.len > 0);

    if (matches_qualified(context.conventions.allocation_functions, &.{
        .head = options.head,
        .leaf = options.leaf,
    })) return true;

    return matches_qualified(&extra_allocation_functions, &.{
        .head = options.head,
        .leaf = options.leaf,
    });
}

fn matches_qualified(
    entries: []const []const u8,
    options: *const struct { head: []const u8, leaf: []const u8 },
) bool {
    assert(options.head.len > 0);
    assert(options.leaf.len > 0);

    for (entries) |entry| {
        const qualified = std.mem.cutPrefix(u8, entry, options.head) orelse continue;
        const name = std.mem.cutPrefix(u8, qualified, ".") orelse continue;
        if (std.mem.eql(u8, name, options.leaf)) return true;
    }

    return false;
}

fn is_listed_method(context: *const Context, leaf: []const u8) bool {
    assert(leaf.len > 0);
    assert(is_script(context.front.language));

    if (scan.word_listed(context.conventions.allocation_methods, leaf)) return true;
    return scan.word_listed(&extra_allocation_methods, leaf);
}

fn method_arity_matches(call: JavascriptView, leaf: []const u8) bool {
    assert(call.kind() == .call_expression);
    assert(leaf.len > 0);

    const js_call = call.as_call() orelse return true;
    const count = call_argument_count(js_call) orelse return true;

    if (std.mem.eql(u8, leaf, "add")) return count == 1;
    if (std.mem.eql(u8, leaf, "repeat")) return count == 1;
    if (std.mem.eql(u8, leaf, "set")) return count == 2;
    if (std.mem.eql(u8, leaf, "with")) return count == 2;
    if (std.mem.eql(u8, leaf, "replace")) return count == 2;
    if (std.mem.eql(u8, leaf, "replaceAll")) return count == 2;
    if (std.mem.eql(u8, leaf, "unshift")) return count >= 1;

    if (scan.word_in(&zero_argument_string_methods, leaf)) return count == 0;
    if (scan.word_in(&one_or_two_argument_string_methods, leaf)) return count == 1 or count == 2;
    if (scan.word_in(&optional_argument_string_methods, leaf)) return count <= 1;

    return true;
}

fn call_argument_count(call: scylla.javascript.Call) ?u32 {
    assert(call.view.node < call.view.node_count());

    var arguments = call.arguments();
    var count: u32 = 0;

    for (0..argument_scan_max) |_| {
        const argument = arguments.next() orelse return count;
        if (argument.kind() == .spread_element) return null;

        count += 1;
    }

    return null;
}

fn unwrap_callee(node: JavascriptView) JavascriptView {
    assert(node.node < node.node_count());

    var current = node;

    for (0..unwrap_depth_max) |_| {
        const next = switch (current.kind()) {
            .instantiation_expression,
            .non_null_expression,
            .parenthesized_expression,
            => current.child_first() orelse return current,
            else => return current,
        };

        assert(next.node > current.node);

        current = next;
    }

    return current;
}

pub fn resolve_state(context: *const Context, bridge: anytype) State {
    assert(is_script(context.front.language));
    assert(context.source.len <= std.math.maxInt(u32));
    comptime assert(std.meta.hasMethod(@TypeOf(bridge), "watched"));

    var classes = collect_classes(context);
    if (classes.count == 0) return .empty;

    for (0..inheritance_depth_max) |_| {
        var changed = false;

        for (classes.items[0..classes.count]) |*class| {
            const node = class.constructor_node orelse continue;
            if (class.constructed) continue;
            if (!bridge.is_run(node)) continue;

            if (class.name) |name| {
                if (classes.mark_constructed_with_bases(name)) changed = true;
            } else if (classes.mark_constructed_node(class.class_node)) {
                changed = true;
            } else {}
        }

        if (mark_constructed_from_calls(context, &classes, bridge)) changed = true;

        var promoted = false;

        for (classes.items[0..classes.count]) |*class| {
            if (!class.constructed) continue;

            const node = class.constructor_node orelse continue;
            if (bridge.promote(node)) promoted = true;
        }

        if (promoted) {
            bridge.propagate();
            changed = true;
        }

        if (!changed) break;
    }

    return state_from_classes(&classes);
}

fn mark_constructed_from_calls(
    context: *const Context,
    classes: *ClassList,
    bridge: anytype,
) bool {
    assert(is_script(context.front.language));
    assert(classes.count <= class_count_max);
    comptime assert(std.meta.hasMethod(@TypeOf(bridge), "watched"));

    var changed = false;
    var calls = context.views(.call);

    for (0..calls.remaining) |_| {
        const call = calls.next() orelse break;
        const offset = call.span().offset;
        const runs = classes.field_watch_at(context, offset) orelse bridge.watched(offset);

        if (!runs) continue;
        if (bridge.is_test(offset)) continue;

        if (new_target_name(context, call)) |target| {
            if (classes.mark_constructed_with_bases(target)) changed = true;
        } else if (new_target_class_node(call)) |class_node| {
            if (classes.mark_constructed_node(class_node)) changed = true;
        } else {}
    }

    return changed;
}

pub fn literals_scan(context: *const Context, sink: *Sink, watcher: anytype) void {
    assert(is_script(context.front.language));
    assert(context.source.len <= std.math.maxInt(u32));
    comptime assert(std.meta.hasMethod(@TypeOf(watcher), "watched"));

    var expressions = context.views(.expression);

    for (0..expressions.remaining) |_| {
        const expression = expressions.next() orelse break;
        const anchor = literal_anchor(expression) orelse continue;
        if (!watcher.watched(anchor.offset)) continue;
        if (watcher.is_test(anchor.offset)) continue;

        sink.report(
            anchor,
            "the expression allocates a collection; reserve the memory during initialization",
        );
    }
}

pub fn strings_scan(context: *const Context, sink: *Sink, watcher: anytype) void {
    assert(is_script(context.front.language));
    assert(context.source.len <= std.math.maxInt(u32));
    comptime assert(std.meta.hasMethod(@TypeOf(watcher), "watched"));

    var expressions = context.views(.expression);

    for (0..expressions.remaining) |_| {
        const expression = expressions.next() orelse break;

        switch (expression.javascript.kind()) {
            .template_string => {
                if (template_build_span(expression.javascript)) |span| {
                    report_string_span(sink, watcher, span);
                }
            },
            .binary_expression => {
                if (expression.javascript.token_first(.plus) == null) continue;
                if (is_left_plus_child(expression.javascript)) continue;

                report_binary_concat_chain(context, sink, watcher, expression.javascript);
            },
            else => {},
        }
    }

    var assignments = context.views(.assignment);

    for (0..assignments.remaining) |_| {
        const assignment = assignments.next() orelse break;
        const span = string_assignment_span(context, assignment) orelse continue;

        report_string_span(sink, watcher, span);
    }
}

fn report_string_span(sink: *Sink, watcher: anytype, span: Span) void {
    assert(span.length > 0);
    assert(span.offset <= std.math.maxInt(u32) - span.length);
    comptime assert(std.meta.hasMethod(@TypeOf(watcher), "watched"));

    if (!watcher.watched(span.offset)) return;
    if (watcher.is_test(span.offset)) return;

    sink.report(
        span,
        "the expression builds a string; format into a fixed buffer reserved during " ++
            "initialization",
    );
}

fn is_left_plus_child(binary: JavascriptView) bool {
    assert(binary.kind() == .binary_expression);
    assert(binary.node < binary.node_count());

    const parent = binary.parent() orelse return false;
    if (parent.kind() != .binary_expression) return false;
    if (parent.token_first(.plus) == null) return false;

    const lhs = parent.child_at(0) orelse return false;
    return lhs.index() == binary.index();
}

fn report_binary_concat_chain(
    context: *const Context,
    sink: *Sink,
    watcher: anytype,
    root: JavascriptView,
) void {
    assert(root.kind() == .binary_expression);
    assert(root.node < root.node_count());
    comptime assert(std.meta.hasMethod(@TypeOf(watcher), "watched"));

    var spans: [plus_spine_max]Span = undefined;
    var count: u32 = 0;
    var current = root;

    for (0..root.node_count()) |_| {
        if (binary_concat_span(context, current)) |span| {
            if (count < plus_spine_max) {
                spans[count] = span;
                count += 1;
            } else {
                report_string_span(sink, watcher, span);
            }
        }

        const lhs = current.child_at(0) orelse break;
        if (lhs.kind() != .binary_expression) break;
        if (lhs.token_first(.plus) == null) break;

        assert(lhs.node > current.node);

        current = lhs;
    }

    var cursor = count;

    for (0..count) |_| {
        cursor -= 1;

        report_string_span(sink, watcher, spans[cursor]);
    }
}

fn literal_anchor(view: View) ?Span {
    assert(view == .javascript);
    assert(view.index() < view.node_count());

    const token_position = switch (view.javascript.kind()) {
        .array => view.javascript.token_first(.bracket_open) orelse return null,
        .object => view.javascript.token_first(.brace_open) orelse return null,
        else => return null,
    };

    return view.javascript.token_at(token_position).span();
}

fn string_assignment_span(context: *const Context, view: View) ?Span {
    assert(view == .javascript);
    assert(view.index() < view.node_count());

    if (view.javascript.kind() != .augmented_assignment_expression) return null;

    const plus_equal = view.javascript.token_first(.plus_equal) orelse return null;
    const rhs = view.javascript.child_at(1) orelse return null;
    if (!is_string_operand(context, rhs)) return null;

    return view.javascript.token_at(plus_equal).span();
}

fn template_build_span(template: JavascriptView) ?Span {
    assert(template.kind() == .template_string);
    assert(template.node < template.node_count());

    if (is_tagged_template(template)) return null;
    if (template.child_first_of(.template_substitution) == null) return null;

    return template.span();
}

fn is_tagged_template(template: JavascriptView) bool {
    assert(template.kind() == .template_string);
    assert(template.node < template.node_count());

    const parent = template.parent() orelse return false;
    if (parent.kind() != .call_expression) return false;

    const callee = parent.child_first() orelse return false;
    return callee.index() != template.index();
}

fn binary_concat_span(context: *const Context, binary: JavascriptView) ?Span {
    assert(binary.kind() == .binary_expression);
    assert(binary.node < binary.node_count());

    const plus = binary.token_first(.plus) orelse return null;
    const lhs = binary.child_at(0) orelse return null;
    const rhs = binary.child_at(1) orelse return null;

    if (is_constant_string(lhs)) {
        if (is_constant_string(rhs)) return null;
        return binary.token_at(plus).span();
    }

    if (is_string_operand(context, lhs)) return binary.token_at(plus).span();
    if (is_string_operand(context, rhs)) return binary.token_at(plus).span();

    return null;
}

fn is_string_operand(context: *const Context, root: JavascriptView) bool {
    assert(root.node < root.node_count());

    var pending: [string_expression_depth_max]JavascriptView = undefined;
    var count: u32 = 1;

    pending[0] = root;

    for (0..string_expression_steps_max) |_| {
        if (count == 0) return false;

        count -= 1;

        const current = unwrap_parens(pending[count]);

        switch (current.kind()) {
            .string_node => return true,
            .template_string => if (!is_tagged_template(current)) return true,
            .binary_expression => {
                if (current.token_first(.plus) == null) continue;

                const lhs = current.child_at(0) orelse continue;
                const rhs = current.child_at(1) orelse continue;
                if (count + 2 > string_expression_depth_max) continue;

                pending[count] = lhs;
                pending[count + 1] = rhs;
                count += 2;
            },
            .call_expression, .member_expression, .subscript_expression => {
                if (literal_member_yields_a_string(context, current)) return true;
            },
            else => {},
        }
    }

    return false;
}

fn literal_member_yields_a_string(context: *const Context, root: JavascriptView) bool {
    assert(root.node < root.node_count());
    assert(is_script(context.front.language));

    var current = root;
    var holds_a_list = true;

    for (0..string_expression_depth_max) |_| {
        switch (current.kind()) {
            .call_expression => {
                const callee = unwrap_callee(current.child_first() orelse return false);
                if (callee.kind() != .member_expression) return false;

                current = callee;
            },
            .member_expression => {
                const member = current.as_member() orelse return false;
                const property = member.property() orelse return false;
                const name = property.text(context.source);
                if (scan.word_listed(&measuring_string_members, name)) return false;

                if (scan.word_listed(&listing_string_methods, name)) {
                    if (!holds_a_list) return false;
                }

                holds_a_list = false;
                current = unwrap_callee(member.object() orelse return false);
            },
            .string_node => return true,
            .subscript_expression => {
                holds_a_list = true;
                current = unwrap_callee(current.child_first() orelse return false);
            },
            .template_string => return !is_tagged_template(current),
            else => return false,
        }
    }

    return false;
}

fn is_constant_string(root: JavascriptView) bool {
    assert(root.node < root.node_count());

    var pending: [string_expression_depth_max]JavascriptView = undefined;
    var count: u32 = 1;

    pending[0] = root;

    for (0..string_expression_steps_max) |_| {
        if (count == 0) return true;

        count -= 1;

        const current = unwrap_parens(pending[count]);

        switch (current.kind()) {
            .string_node => {},
            .template_string => {
                if (is_tagged_template(current)) return false;
                if (current.child_first_of(.template_substitution) != null) return false;
            },
            .binary_expression => {
                if (current.token_first(.plus) == null) return false;

                const lhs = current.child_at(0) orelse return false;
                const rhs = current.child_at(1) orelse return false;
                if (count + 2 > string_expression_depth_max) return false;

                pending[count] = lhs;
                pending[count + 1] = rhs;
                count += 2;
            },
            else => return false,
        }
    }

    return false;
}

fn unwrap_parens(node: JavascriptView) JavascriptView {
    assert(node.node < node.node_count());

    var current = node;

    for (0..unwrap_depth_max) |_| {
        if (current.kind() != .parenthesized_expression) return current;

        const inner = current.child_first() orelse return current;

        assert(inner.node > current.node);

        current = inner;
    }

    return current;
}

fn expect_count(language: Language, source: []const u8, expected: u32) !void {
    assert(is_script(language));
    assert(source.len > 0);
    assert(expected <= testing.limits.diagnostic_count_max);

    var findings = try testing.analyze(no_dynamic_alloc, language, source);
    defer findings.deinit();

    if (findings.count() != expected) findings.print();

    try std.testing.expectEqual(expected, findings.count());
}

test "a javascript collection literal in a closure reports" {
    const source = "function setup(values) {\n    return values.map((value) => [value]);\n}\n";

    try testing.expect_anchors(no_dynamic_alloc, .javascript, source, &.{.{ 2, 34 }});
}

test "a javascript destructuring pattern binds names rather than building an array" {
    const source = "function run(entries, list) {\n" ++
        "    for (const [key, value] of Object.entries(entries)) {\n" ++
        "        work(key, value);\n    }\n\n    const [first, second] = list;\n" ++
        "    const copy = [first, second];\n\n    return copy;\n}\n";

    try testing.expect_anchors(no_dynamic_alloc, .javascript, source, &.{ .{ 2, 32 }, .{ 7, 18 } });
}

test "a javascript literal inside or around a nested function reports once" {
    const inside = "function work() {\n    function a() {\n        const values = [1];\n" ++
        "    }\n    return a;\n}\n";

    const around = "function work() {\n    const a = [1];\n    function inner() {\n" ++
        "        return 2;\n    }\n    const b = [3];\n}\n";

    try expect_count(.javascript, inside, 1);
    try expect_count(.javascript, around, 2);
}

test "a typescript optional chain ends the receiver path" {
    const chained = "function work(a: A) {\n    return a.items?.map(f);\n}\n";
    const mapped = [_][]const u8{"map allocates; reserve the memory during initialization"};

    try testing.expect_findings(no_dynamic_alloc, .typescript, chained, &mapped);
}

test "a typescript call chain wrapped across lines is named as it is on one line" {
    const wrapped = "function work(values: string[]): string {\n    return values\n" ++
        "        .filter((k) => k.length > 0)\n        .map((o) => o.trim())\n" ++
        "        .join(\"|\");\n}\n";

    const single = "function work(values: string[]): string {\n" ++
        "    return values.filter((k) => k.length > 0).map((o) => o.trim()).join(\"|\");\n}\n";

    const chained = [_][]const u8{
        "join allocates; reserve the memory during initialization",
        "map allocates; reserve the memory during initialization",
        "values.filter allocates; reserve the memory during initialization",
        "o.trim allocates; reserve the memory during initialization",
    };

    try testing.expect_findings(no_dynamic_alloc, .typescript, wrapped, &chained);
    try testing.expect_findings(no_dynamic_alloc, .typescript, single, &chained);
}

test "nested interpolated template strings each report" {
    const conditional = "function work(x: number): string {\n" ++
        "    return `a${x ? `b${x}` : ''}`;\n}\n";

    const mapped = "export function list(items) {\n" ++
        "    return `<ul>${items.map((n) => `<li>${n}</li>`).join(\"\")}</ul>`;\n}\n";

    try expect_count(.typescript, conditional, 2);
    try expect_count(.javascript, mapped, 4);
}

test "javascript string concatenation and constant folding match the rule" {
    const concat = "function work(name) {\n    const a = name + 'x';\n" ++
        "    const b = 'x' + name;\n    const c = +'5';\n" ++
        "    return a.length + b.length + c;\n}\n";

    const folded = "function usage(label) {\n    return ['<ul>' +\n        '<li>' +\n" ++
        "        '</ul>', 'a' + 'b' + label, label + 'a' + 'b'].length;\n}\n";

    try expect_count(.javascript, concat, 2);
    try testing.expect_anchors(no_dynamic_alloc, .javascript, folded, &.{
        .{ 2, 12 },
        .{ 4, 28 },
        .{ 4, 43 },
        .{ 4, 49 },
    });
}

test "a javascript object literal and a typed array are reported" {
    const source = "function work(x) {\n    const o = {};\n    const p = { ...x };\n" ++
        "    if (x) {\n        return o;\n    }\n    return new Uint8Array(4);\n}\n";

    const switched = "function work(x) {\n    switch (x) {\n        case 1: {\n" ++
        "            return 2;\n        }\n    }\n    return x.map(f);\n}\n";

    try expect_count(.javascript, source, 3);
    try expect_count(.javascript, switched, 1);
}

test "a template literal is reported and a type literal is not" {
    const source = "function work(x: number): string {\n" ++
        "    const held: { a: number } = { a: x };\n    return `a${x}`;\n}\n";

    try expect_count(.typescript, source, 2);
}

test "a comment does not hide the name a subscript belongs to" {
    const source = "function work() {\n    const x = items /* note */ [0];\n}\n";
    const literal = "function work() {\n    const values = [ /* note */ 1];\n}\n";

    try testing.expect_quiet(no_dynamic_alloc, .javascript, source);
    try expect_count(.javascript, literal, 1);
}

test "jsx text is not a template" {
    const source = "function work(x) {\n    return <p>The `{x}` file</p>;\n}\n";

    try testing.expect_quiet(no_dynamic_alloc, .javascript, source);
}

test "a logical assignment opens an object literal" {
    const source = "function work(a: A) {\n    a.x ??= {};\n    a.y ||= {};\n    a.z &&= {};\n}\n";

    try expect_count(.typescript, source, 3);
}

test "a template finding spans the whole literal" {
    const source = "function f(a) {\n    const s = `x${a}`;\n    return s;\n}\n";

    try testing.expect_spans(no_dynamic_alloc, .javascript, source, &.{.{ 30, 37 }});
}

test "jsx attribute braces are quiet while an object literal inside them anchors on its brace" {
    const quiet = "function View(setExpanded, stats) {\n" ++
        "    return <Filter setExpanded={setExpanded} priority={8} stats={stats} />;\n}\n";

    const nested = "function View() {\n    return <div style={{ a: 1 }} />;\n}\n";

    try testing.expect_quiet(no_dynamic_alloc, .javascript, quiet);
    try testing.expect_anchors(no_dynamic_alloc, .javascript, nested, &.{.{ 2, 24 }});
}

test "element access after this non-null optional chain or closing brace is quiet" {
    const quiet = "class C {\n" ++
        "    work(caches: any, config: any, key: string, attrName: string) {\n" ++
        "        const a = this[caches].get(\"vars\");\n        const b = config?.[key];\n" ++
        "        const c = getByBindingPropertyName(attrName)![0];\n" ++
        "        return a || b || c;\n    }\n}\n";

    const braced = "function work(k: string) {\n    return ({ a: 1 })[k];\n}\n";

    try testing.expect_quiet(no_dynamic_alloc, .typescript, quiet);
    try testing.expect_anchors(no_dynamic_alloc, .typescript, braced, &.{.{ 2, 13 }});
}

test "computed property keys in objects and classes are quiet" {
    const object_key = "function work(key, value) {\n    return { [key]: value };\n}\n";

    const class_key = "class Iter {\n    [Symbol.iterator]() {\n        return this;\n    }\n" ++
        "    get [Symbol.toStringTag]() {\n        return \"Iter\";\n    }\n}\n";

    try testing.expect_anchors(no_dynamic_alloc, .javascript, object_key, &.{.{ 2, 12 }});
    try testing.expect_quiet(no_dynamic_alloc, .javascript, class_key);
}

test "typescript type syntax inside functions builds nothing" {
    const quiet = "function work<T>(value: T) {\n    type A = { a: number };\n" ++
        "    type M = { [K in keyof T]: T[K] };\n    type K = `a${string}`;\n" ++
        "    type X = { a: number }[\"a\"];\n    type Pair = [number, string];\n" ++
        "    type List = number[];\n    type Dict = { [key: string]: number };\n" ++
        "    const f = ((o: { a: number }) => o.a);\n" ++
        "    return f({ a: 1 } as A) ? value : null;\n}\n";

    try testing.expect_anchors(no_dynamic_alloc, .typescript, quiet, &.{.{ 10, 14 }});
}

test "arrow catch and assignment destructuring patterns are quiet while defaults report" {
    const quiet = "function work(items, o) {\n" ++
        "    items.forEach(({ name, value }) => void name);\n" ++
        "    items.forEach(([c, v1]) => void c);\n" ++
        "    const run = async ({ path }) => {\n        return path;\n    };\n" ++
        "    try {\n        run(o);\n    } catch ({ message }) {\n        void message;\n    }\n" ++
        "    let a = 0;\n    ({ a } = o);\n    return a;\n}\n";

    const defaulted = "function work(o) {\n    const { a = [] } = o;\n    return a;\n}\n";

    try testing.expect_quiet(no_dynamic_alloc, .javascript, quiet);
    try testing.expect_anchors(no_dynamic_alloc, .javascript, defaulted, &.{.{ 2, 17 }});
}

test "blocks after dotted case labels and labeled blocks are quiet" {
    const quiet = "function work(kind) {\n    switch (kind) {\n" ++
        "        case ViewEventType.ViewZonesChanged: {\n            return 1;\n        }\n" ++
        "    }\n    outer: {\n        break outer;\n    }\n    return 0;\n}\n";

    try testing.expect_quiet(no_dynamic_alloc, .javascript, quiet);
}

test "fieldless and tagged templates are quiet while interpolated templates report" {
    const quiet = "function work(x) {\n    const a = `Orders`;\n    const b = tag`a`;\n" ++
        "    const c = tag`a${x}`;\n    return a || b || c;\n}\n";

    const concat = "function work(s) {\n    return s + `x`;\n}\n";
    const interpolated = "function work(x) {\n    return `Orders: ${x}`;\n}\n";

    try testing.expect_quiet(no_dynamic_alloc, .javascript, quiet);
    try testing.expect_anchors(no_dynamic_alloc, .javascript, concat, &.{.{ 2, 14 }});
    try testing.expect_anchors(no_dynamic_alloc, .javascript, interpolated, &.{.{ 2, 12 }});
}

test "member access or call on a string literal after plus is not string concatenation" {
    const quiet = "function work(comment, n, r, y) {\n" ++
        "    const a = comment.range[0] + \"/*\".length;\n" ++
        "    const b = n + '<script'.length;\n    const c = n + \"abc\".indexOf(y);\n" ++
        "    const d = n + \"abc\".charCodeAt(0);\n    const e = n + \"abc\".localeCompare(y);\n" ++
        "    const f = \"/*\".length + n;\n    n += \"/*\".length;\n" ++
        "    return a + b + c + d + e + f + n + \"abc\".search(r);\n}\n";

    const loud = "function work(n) {\n    const a = 'a' + 'b'.length;\n" ++
        "    const b = n + 'b';\n    return a + b;\n}\n";

    try testing.expect_quiet(no_dynamic_alloc, .javascript, quiet);
    try testing.expect_anchors(no_dynamic_alloc, .javascript, loud, &.{ .{ 2, 19 }, .{ 3, 17 } });
}

test "generic constructors and bare new without parens report" {
    const source = "function work() {\n    const a = new Map<string, number>();\n" ++
        "    const b = new Map<string, Map<string, number>>();\n" ++
        "    const c = new Set<string>();\n    const d = new Array<number>(4);\n" ++
        "    const e = getTag(new Map);\n    const f = Array.from<number>(items);\n" ++
        "    return a || b || c || d || e || f;\n}\n";

    try expect_count(.typescript, source, 6);
}

test "object literals after ternary logical unary and spread tokens report" {
    const source = "async function* work(c, x, k, f) {\n    const a = c ? {} : [];\n" ++
        "    const b = x ? f() : {};\n    const d = x ? [] : {};\n" ++
        "    const e = x ? (1) : {};\n    const g = c || {};\n" ++
        "    const h = c && { a: 1 };\n    const i = c ?? {};\n    const j = !{};\n" ++
        "    const l = typeof {};\n    const m = await { a: 1 };\n" ++
        "    const n = k in {};\n    yield { a: 1 };\n    if (c) throw { a: 1 };\n" ++
        "    return [a, b, d, e, g, h, i, j, l, m, n, ...{}];\n}\n";

    try expect_count(.javascript, source, 17);
}

test "literals and constructors in parameter defaults and template holes report" {
    const source = "function work(c = {}, m = new Map<string, number>()) {\n" ++
        "    return c || m;\n}\n\n" ++
        "const arrow = (c = []) => c;\n\n" ++
        "class ErrorBag {\n    addIssues = (subs: string[] = []) => subs;\n}\n\n" ++
        "function format(a: string[]) {\n    return `${[...a].join(\",\")}`;\n}\n";

    try testing.expect_anchors(no_dynamic_alloc, .typescript, source, &.{
        .{ 1, 27 },
        .{ 12, 15 },
        .{ 1, 19 },
        .{ 5, 20 },
        .{ 8, 35 },
        .{ 12, 15 },
        .{ 12, 12 },
    });
}

test "javascript allocation builders and growth methods report with container arity" {
    const loud = "function work(a, m, s, o, x) {\n    a.unshift(1);\n    a.splice(0, 0, 1);\n" ++
        "    m.set(1, 2);\n    s.add(1);\n    const j = a.join(\",\");\n" ++
        "    const j0 = a.join();\n    const sp = j.split(\",\");\n" ++
        "    const k = Object.keys(o);\n    const v = Object.values(o);\n" ++
        "    const e = Object.entries(o);\n    const fe = Object.fromEntries(e);\n" ++
        "    const sc = structuredClone(o);\n    const js = JSON.stringify(o);\n" ++
        "    const st = String(x);\n    const fl = a.flat();\n    const fm = a.flatMap(f);\n" ++
        "    const ts = a.toSorted();\n    const tr = a.toReversed();\n" ++
        "    const tsp = a.toSpliced(0, 1);\n    const w = a.with(0, 1);\n" ++
        "    const ba = Buffer.alloc(8);\n    const bf = Buffer.from(j);\n" ++
        "    const dt = new Date();\n    const er = new Error(j);\n" ++
        "    const re = new RegExp(j);\n    const ur = new URL(j);\n" ++
        "    const pr = new Promise(f);\n" ++
        "    return j0 || sp || k || v || fe || sc || js || st || fl || fm || ts || tr || " ++
        "tsp || w || ba || bf || dt || er || re || ur || pr;\n}\n";

    const quiet = "function work(math, signal, a, u) {\n    math.add(1, 2);\n" ++
        "    signal.set(1);\n    a.unshift();\n    a.with(1);\n    const t = Date.now();\n" ++
        "    const ok = URL.canParse(u);\n    return t || ok;\n}\n";

    try expect_count(.javascript, loud, 27);
    try testing.expect_quiet(no_dynamic_alloc, .javascript, quiet);
}

test "javascript class constructors and instance fields follow construction phase" {
    const startup_only = "class Pool {\n    items = [];\n    static cache = new Map();\n" ++
        "    static {\n        const scratch = [];\n        void scratch;\n    }\n" ++
        "    constructor() {\n        this.other = {};\n        this.load();\n    }\n" ++
        "    load() {\n        this.map = new Map();\n    }\n}\n\n" ++
        "const pool = new Pool();\n" ++
        "function init() {\n    return new Pool();\n}\n";

    const run_constructed = "class Pool {\n    items = [];\n    static cache = new Map();\n" ++
        "    static {\n        const scratch = [];\n        void scratch;\n    }\n" ++
        "    constructor() {\n        this.other = {};\n    }\n}\n\n" ++
        "function work() {\n    return new Pool();\n}\n";

    const field_only_closure = "class Row {\n    items = [];\n}\n\n" ++
        "const make = () => new Row();\n";

    const subclass_run = "class Base {\n    items = [];\n    constructor() {\n" ++
        "        this.other = {};\n    }\n}\n\nclass Sub extends Base {}\n\n" ++
        "function work() {\n    return new Sub();\n}\n";

    try testing.expect_quiet(no_dynamic_alloc, .javascript, startup_only);
    try expect_count(.javascript, run_constructed, 2);
    try expect_count(.javascript, field_only_closure, 1);
    try expect_count(.javascript, subclass_run, 2);
}

test "nested class instance fields stay quiet until constructed while closures inside report" {
    const nested_quiet = "export function make() {\n    return class A {\n" ++
        "        items = [];\n        constructor() {\n            this.more = [];\n" ++
        "        }\n    };\n}\n";

    const nested_closure = "export function make() {\n    return class A {\n" ++
        "        cb = () => [];\n    };\n}\n";

    const nested_constructed = "export function make() {\n    class A {\n" ++
        "        items = [];\n    }\n    return new A();\n}\n";

    try testing.expect_quiet(no_dynamic_alloc, .javascript, nested_quiet);
    try expect_count(.javascript, nested_closure, 1);
    try expect_count(.javascript, nested_constructed, 1);
}

test "outer string concatenation plus and plus-equal report when operand concatenates" {
    const source = "export function join(a, b) {\n    return a + \"x\" + b;\n}\n" ++
        "export function append(s, b) {\n    s += \"a\" + b;\n    return s;\n}\n";

    try testing.expect_anchors(no_dynamic_alloc, .javascript, source, &.{
        .{ 2, 14 },
        .{ 2, 20 },
        .{ 5, 14 },
        .{ 5, 7 },
    });
}

test "javascript variable aliases of listed allocating functions report" {
    const source = "var u8 = Uint8Array;\nvar objectCreate = Object.create;\n" ++
        "var O = Object;\nexport function bytes(n) {\n    return new u8(n);\n}\n" ++
        "export function blank() {\n    return objectCreate(null) || O.create(null);\n}\n";

    try expect_count(.javascript, source, 3);
}

test "javascript member-assigned functions take their own name rather than the member name" {
    const source = "window.init = function () {\n    return [1];\n};\n" ++
        "exports.main = function commonjsMain(args) {\n    return [args];\n};\n" ++
        "const named = { init: function () { return [2]; } };\n" ++
        "const init = () => [3];\n";

    try testing.expect_anchors(no_dynamic_alloc, .javascript, source, &.{
        .{ 2, 12 },
        .{ 5, 12 },
    });
}

test "javascript string transforms report with string arity" {
    const loud = "function work(name) {\n" ++
        "    const a = name.repeat(3);\n" ++
        "    const b = name.padStart(4, \"0\");\n" ++
        "    const c = name.padEnd(4);\n" ++
        "    const d = name.toUpperCase();\n" ++
        "    const e = name.toLowerCase();\n" ++
        "    const f = name.replace(\"a\", \"b\");\n" ++
        "    const g = name.replaceAll(\"a\", \"b\");\n" ++
        "    const h = name.trim();\n" ++
        "    const i = name.trimStart();\n" ++
        "    const j = name.trimEnd();\n" ++
        "    const k = name.substring(0, 2);\n" ++
        "    const l = name.substr(1);\n" ++
        "    return a || b || c || d || e || f || g || h || i || j || k || l;\n}\n";

    const quiet = "function work(location, url, s) {\n" ++
        "    location.replace(url);\n" ++
        "    s.trim(1);\n" ++
        "    s.toUpperCase(1);\n" ++
        "    s.repeat();\n" ++
        "    s.substring();\n" ++
        "}\n";

    try expect_count(.javascript, loud, 12);
    try testing.expect_quiet(no_dynamic_alloc, .javascript, quiet);
}
