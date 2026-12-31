const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const languages = @import("../../linter.zig").languages;
const no_dynamic_alloc = @import("no_dynamic_alloc.zig");
const scan = scylla.scan;
const testing = @import("../testing.zig");
const Binding = scylla.Front.Bindings.Binding;
const CallsFunction = scylla.Calls.Function;
const Context = @import("../context.zig");
const FailureSpans = @import("failure_spans.zig");
const GoKind = scylla.go.Kind;
const Language = scylla.Language;
const PythonKind = scylla.python.Kind;
const PythonView = scylla.python.View;
const RustKind = scylla.rust.Kind;
const Span = scylla.Span;
const Token = scylla.Token;
const View = scylla.View;

const PythonRaiseBinding = struct {
    bound_index: u32,
    function: View,
    raise_view: View,
    statement: PythonView,
};

const alias_chain_max: u32 = 4;
const ancestor_depth_max: u32 = 1_024;
const callee_spelling_max: u32 = 256;
const go_buffer_grow_method = "Grow";

const go_growing_buffer_types = [_][]const u8{
    "bytes.Buffer",
    "bytes.NewBuffer",
    "bytes.NewBufferString",
    "strings.Builder",
};

const go_panic_name = "panic";
const horizontal_space = " \t";
const join_method = "join";
const operand_scan_max: u32 = 16;
const python_hexadecimal_method = "hex";

const python_no_argument_string_methods = [_][]const u8{
    "capitalize",
    "casefold",
    "lower",
    "swapcase",
    "title",
    "upper",
};

const python_one_argument_string_methods = [_][]const u8{
    "format_map",
    "partition",
    "removeprefix",
    "removesuffix",
    "rpartition",
    "translate",
    "zfill",
};

const python_one_or_two_argument_string_methods = [_][]const u8{
    "center",
    "ljust",
    "rjust",
};

const python_replace_method = "replace";

const python_string_return_functions = [_][]const u8{
    "builtins.bytearray",
    "builtins.bytes",
    "builtins.str",
    "bytearray",
    "bytes",
    "str",
};

const python_string_return_methods = [_][]const u8{
    "capitalize",
    "casefold",
    "center",
    "decode",
    "encode",
    "expandtabs",
    "format",
    "format_map",
    "hex",
    "join",
    "ljust",
    "lower",
    "lstrip",
    "removeprefix",
    "removesuffix",
    "replace",
    "rjust",
    "rstrip",
    "strip",
    "swapcase",
    "title",
    "translate",
    "upper",
    "zfill",
};

const python_string_type_names = [_][]const u8{
    "builtins.bytearray",
    "builtins.bytes",
    "builtins.str",
    "bytearray",
    "bytes",
    "str",
};

const python_zero_or_one_argument_string_methods = [_][]const u8{
    "lstrip",
    "rstrip",
    "strip",
};

const reference_depth_max: u32 = 4;
const rust_ascii_case_methods = [_][]const u8{ "to_ascii_lowercase", "to_ascii_uppercase" };

const rust_text_returning_methods = [_][]const u8{
    "as_str",
    "replace",
    "replacen",
    "to_ascii_lowercase",
    "to_ascii_uppercase",
    "to_lowercase",
    "to_string",
    "to_string_lossy",
    "to_uppercase",
    "trim",
    "trim_end",
    "trim_end_matches",
    "trim_matches",
    "trim_start",
    "trim_start_matches",
};

const rust_format_macro = "format";
const rust_replace_argument_count: u32 = 2;
const rust_text_types = [_][]const u8{ "String", "str" };
const self_word = "self";
const type_path_depth_max: u32 = 16;
const type_path_separator = "::";
const zig_allocator_field_name = "allocator";
const zig_allocator_types = [_][]const u8{ "Allocator", "mem.Allocator", "std.mem.Allocator" };

const zig_heap_allocator_globals = [_][]const u8{
    "c_allocator",
    "page_allocator",
    "raw_c_allocator",
    "smp_allocator",
    "wasm_allocator",
};

const zig_heap_namespace = "std.heap";

pub fn go_slice_conversion_start(context: *const Context, named: u32) ?u32 {
    assert(context.front.language == .go);
    assert(named < context.tokens.len);

    const close = context.significant_before(named) orelse return null;
    if (!context.tokens[close].is_punctuation(.bracket_close)) return null;

    const open = context.significant_before(close) orelse return null;
    if (!context.tokens[open].is_punctuation(.bracket_open)) return null;

    return context.tokens[open].offset;
}

pub fn go_allocates_method(context: *const Context, call: View, leaf: []const u8) bool {
    assert(context.front.language == .go);
    assert(call.category() == .call);
    assert(leaf.len > 0);

    if (std.mem.eql(u8, leaf, go_buffer_grow_method)) return true;
    return go_receiver_is_growing_buffer(context, call);
}

fn go_receiver_is_growing_buffer(context: *const Context, call: View) bool {
    assert(context.front.language == .go);
    assert(call.category() == .call);

    const held = call.as_call() orelse return false;
    const receiver = held.receiver() orelse return false;
    const span = receiver.span();
    const start = context.lexer_index_from(span.offset);
    const end = context.lexer_index_from(span.end());
    if (start >= end) return false;

    const first = significant_within(context, .{ .end = end, .start = start }) orelse return false;
    const last = significant_before_within(context, .{ .end = end, .start = start }) orelse {
        return false;
    };

    const tokens = context.tokens;
    if (tokens[last].kind != .identifier) return false;

    if (first == last) {
        const bound = binding_of_token(context, tokens[first]) orelse return false;
        return go_binding_is_growing_buffer(context, bound);
    }

    const dot = significant_before_within(context, .{ .end = last, .start = first }) orelse {
        return false;
    };

    if (!tokens[dot].is_punctuation(.dot)) return false;
    return go_field_is_growing_buffer(context, context.text(tokens[last]));
}

fn go_binding_is_growing_buffer(context: *const Context, bound: Binding) bool {
    assert(context.front.language == .go);
    assert(bound.name.end() <= context.source.len);

    if (bound.node >= context.front.node_count()) return false;

    const declaration = context.view(bound.node).declaring_of();

    if (declaration.type_of()) |typed| {
        if (text_mentions_go_growing_buffer(typed.text(context.source))) return true;
    }

    if (declaration.as_field()) |field| {
        if (field.type_of()) |typed| {
            if (text_mentions_go_growing_buffer(typed.text(context.source))) return true;
        }
    }

    const value = binding_value_of(context, bound) orelse return false;
    return text_mentions_go_growing_buffer(value.text(context.source));
}

fn go_field_is_growing_buffer(context: *const Context, name: []const u8) bool {
    assert(context.front.language == .go);
    assert(name.len > 0);

    var declarations = context.views(.declaration);
    var found = false;

    for (0..declarations.remaining) |_| {
        const view = declarations.next() orelse break;
        if (view != .go) continue;
        if (view.ancestor_of(.@"struct") == null) continue;

        const field = view.go.as_field() orelse continue;
        if (!go_field_has_name(context, field, name)) continue;

        const typed = field.type_of() orelse return false;
        if (!text_mentions_go_growing_buffer(typed.text(context.source))) return false;

        found = true;
    }

    return found;
}

fn go_field_has_name(context: *const Context, field: scylla.go.Field, name: []const u8) bool {
    assert(context.front.language == .go);
    assert(name.len > 0);

    var names = field.names();

    for (0..names.remaining) |_| {
        const held = names.next() orelse break;
        if (std.mem.eql(u8, scan.trim_ascii(held.text(context.source)), name)) return true;
    }

    return false;
}

fn text_mentions_go_growing_buffer(text: []const u8) bool {
    assert(text.len <= std.math.maxInt(u32));

    if (text.len == 0) return false;

    for (go_growing_buffer_types) |buffer_type| {
        assert(buffer_type.len > 0);

        if (mentions_word(&.{ .text = text, .word = buffer_type })) return true;
    }

    return false;
}

pub fn rust_allocates_method(
    context: *const Context,
    call: View,
    options: *const struct { argument_count: ?u32, has_argument: bool, leaf: []const u8 },
) bool {
    assert(context.front.language == .rust);
    assert(call.category() == .call);
    assert(options.leaf.len > 0);

    if (std.mem.eql(u8, options.leaf, "replace")) {
        const count = options.argument_count orelse return false;
        return count == rust_replace_argument_count and rust_replaces_text(context, call);
    }

    if (std.mem.eql(u8, options.leaf, "replacen")) {
        const count = options.argument_count orelse return false;
        return count == 3;
    }

    const converts_case = std.mem.eql(u8, options.leaf, "to_lowercase") or
        std.mem.eql(u8, options.leaf, "to_uppercase");

    if (converts_case) {
        if ((options.argument_count orelse 0) != 0) return false;
        return !rust_receiver_is_char(context, call);
    }

    if (scan.word_listed(&rust_ascii_case_methods, options.leaf)) {
        if ((options.argument_count orelse 0) != 0) return false;
        return rust_receiver_is_text(context, call);
    }

    if (std.mem.eql(u8, options.leaf, join_method)) return options.has_argument;
    return true;
}

fn rust_receiver_is_text(context: *const Context, call: View) bool {
    assert(context.front.language == .rust);
    assert(call.category() == .call);

    const held = call.as_call() orelse return false;
    const receiver = held.receiver() orelse return false;
    const first = context.lexer_index_from(receiver.span().offset);
    if (first >= context.tokens.len) return false;

    if (context.tokens[first].end() == receiver.span().end()) {
        if (context.tokens[first].exact_kind(RustKind)) |exact| {
            switch (exact) {
                .byte_string_literal, .string_literal => return true,
                else => {},
            }
        }
    }

    if (receiver.as_call()) |inner| {
        const leaf = inner.name_text(context.source) orelse return false;
        return scan.word_listed(&rust_text_returning_methods, leaf);
    }

    var type_names: [scylla.Calls.method_targets_max][]const u8 = undefined;

    const resolved = context.tables.receiver_types_of(
        &.{ .node = call, .receiver = receiver },
        &type_names,
    );

    for (resolved) |name| {
        if (scan.word_listed(&rust_text_types, name)) return true;
    }

    const declaration = context.declaration_of(receiver.span().offset) orelse return false;
    const annotation = declaration.type_of() orelse return false;

    return scan.word_listed(&rust_text_types, type_name(annotation.text(context.source)));
}

fn rust_replaces_text(context: *const Context, call: View) bool {
    assert(context.front.language == .rust);
    assert(call.category() == .call);

    if (rust_receiver_is_text(context, call)) return true;

    const parent = call.parent() orelse return false;

    switch (parent.category()) {
        .assignment, .declaration => return true,
        else => {},
    }

    const held = call.as_call() orelse return false;
    var arguments = held.arguments();

    for (0..rust_replace_argument_count) |_| {
        const argument = arguments.next() orelse return false;
        if (rust_opens_with_text(context, argument)) return true;
    }

    return false;
}

fn rust_opens_with_text(context: *const Context, argument: View) bool {
    assert(context.front.language == .rust);
    assert(argument == .rust);

    const tokens = context.tokens;
    var first = context.lexer_index_from(argument.span().offset);
    if (first + 1 >= tokens.len) return false;
    if (std.mem.eql(u8, context.text(tokens[first]), "&")) first += 1;

    const exact = tokens[first].exact_kind(RustKind) orelse return false;

    return switch (exact) {
        .char_literal, .string_literal => true,
        else => std.mem.eql(u8, context.text(tokens[first]), rust_format_macro),
    };
}

fn rust_receiver_is_char(context: *const Context, call: View) bool {
    assert(context.front.language == .rust);
    assert(call.category() == .call);

    const held = call.as_call() orelse return false;
    const receiver = held.receiver() orelse return false;
    const text = scan.trim_ascii(receiver.text(context.source));
    if (text.len == 0) return false;

    const first = context.lexer_index_from(receiver.span().offset);
    if (first < context.tokens.len) {
        if (context.tokens[first].exact_kind(RustKind) == .char_literal) return true;
    }

    const declaration = context.declaration_of(receiver.span().offset) orelse return false;
    const annotation = declaration.type_of() orelse return false;
    return std.mem.eql(u8, type_name(annotation.text(context.source)), "char");
}

pub fn python_allocates_string_method(call: View, leaf: []const u8, has_argument: bool) bool {
    assert(call == .python);
    assert(call.category() == .call);
    assert(leaf.len > 0);

    if (scan.word_listed(&python_no_argument_string_methods, leaf)) return !has_argument;
    if (scan.word_listed(&python_one_argument_string_methods, leaf)) {
        return python_has_positional_range(call, .{ .count_max = 1, .count_min = 1 });
    }

    if (scan.word_listed(&python_zero_or_one_argument_string_methods, leaf)) {
        return python_has_positional_range(call, .{ .count_max = 1, .count_min = 0 });
    }

    if (scan.word_listed(&python_one_or_two_argument_string_methods, leaf)) {
        return python_has_positional_range(call, .{ .count_max = 2, .count_min = 1 });
    }

    if (std.mem.eql(u8, leaf, python_hexadecimal_method)) {
        return python_has_positional_range(call, .{ .count_max = 2, .count_min = 0 });
    }

    if (std.mem.eql(u8, leaf, python_replace_method)) {
        return python_has_positional_range(call, .{ .count_max = 3, .count_min = 2 });
    }

    return true;
}

fn python_has_positional_range(
    call: View,
    options: struct { count_max: u32, count_min: u32 },
) bool {
    assert(call == .python);
    assert(options.count_min <= options.count_max);
    assert(options.count_max <= 4);

    const py_call = call.python.as_call() orelse return false;
    var keywords = py_call.keywords();
    if (keywords.next() != null) return false;

    var arguments = py_call.arguments();
    var count: u32 = 0;

    for (0..options.count_max + 1) |_| {
        const argument = arguments.next() orelse break;
        if (argument.kind() == .starred) return false;

        count += 1;
    }

    return count >= options.count_min and count <= options.count_max;
}

pub fn zig_member_is_allocator(
    context: *const Context,
    options: struct { first: u32, last: u32 },
) bool {
    assert(options.first < options.last);
    assert(options.last < context.tokens.len);

    const tokens = context.tokens;
    if (tokens[options.last].kind != .identifier) return false;

    const dot = significant_before_within(context, .{
        .end = options.last,
        .start = options.first,
    }) orelse return false;

    if (!tokens[dot].is_punctuation(.dot)) return false;
    if (!zig_tokens_form_member_chain(tokens[options.first..dot])) return false;

    const name = context.text(tokens[options.last]);

    if (scan.word_listed(&zig_heap_allocator_globals, name)) {
        const prefix_end = significant_before_within(context, .{
            .end = dot,
            .start = options.first,
        }) orelse return false;

        const prefix = token_span(tokens, .{ .first = options.first, .last = prefix_end });
        if (zig_span_resolves_to_std_heap(context, prefix)) return true;
    }

    return zig_field_is_allocator(context, name, tokens[options.first].offset);
}

fn zig_tokens_form_member_chain(tokens: []const Token) bool {
    assert(tokens.len <= std.math.maxInt(u32));

    var saw_identifier = false;

    for (tokens) |token| {
        if (!Token.is_significant(token.kind)) continue;

        if (token.kind == .identifier) {
            saw_identifier = true;

            continue;
        }

        if (token.is_punctuation(.dot)) continue;
        if (token.is_punctuation(.star)) continue;
        return false;
    }

    return saw_identifier;
}

fn zig_span_resolves_to_std_heap(context: *const Context, initial: Span) bool {
    assert(initial.end() <= context.source.len);
    assert(context.front.language == .zig);

    var span = initial;

    for (0..alias_chain_max) |_| {
        var buffer: [callee_spelling_max]u8 = undefined;
        const text = spelled_unwrapped(context, span, &buffer);
        if (std.mem.eql(u8, text, zig_heap_namespace)) return true;

        const tokens = context.tokens_in(span);
        const first = significant_within_slice(tokens) orelse return false;
        const last = significant_before_slice(tokens) orelse return false;
        if (first != last) return false;
        if (tokens[first].kind != .identifier) return false;

        const bound = binding_of_token(context, tokens[first]) orelse return false;
        if (bound.class != .constant) return false;

        const value = binding_value_of(context, bound) orelse return false;

        if (value.span().offset == span.offset) {
            if (value.span().end() == span.end()) return false;
        }

        span = value.span();
    }

    return false;
}

fn zig_field_is_allocator(context: *const Context, name: []const u8, offset: u32) bool {
    assert(name.len > 0);
    assert(offset < context.source.len);

    const enclosing = context.view_at(.@"struct", offset) orelse
        zig_enclosing_struct_at(context, offset);

    if (enclosing) |held| {
        if (zig_struct_field_allocator(context, held, name)) |is_allocate| return is_allocate;
    }

    const types = context.field_types(name);

    if (types.has_a_field) return types.all_allocators;
    return std.mem.eql(u8, name, zig_allocator_field_name);
}

fn zig_enclosing_struct_at(context: *const Context, offset: u32) ?View {
    assert(offset < context.source.len);
    assert(context.front.language == .zig);

    const function = context.function_at(offset) orelse return null;
    return function.ancestor_of(.@"struct");
}

fn zig_struct_field_allocator(context: *const Context, container: View, name: []const u8) ?bool {
    assert(container.category() == .@"struct");
    assert(name.len > 0);

    var children = context.nodes().nodes_of(&.{
        .category = .declaration,
        .name = name,
        .place = .{ .parent = container.index() },
    });

    for (0..context.front.node_count()) |_| {
        const child = children.next() orelse break;
        const field = child.as_field() orelse continue;
        const typed = field.type_of() orelse return false;

        return zig_is_allocator_type(context, typed);
    }

    return null;
}

pub fn zig_is_allocator_type(context: *const Context, typed: View) bool {
    assert(context.front.language == .zig);
    assert(typed.span().end() <= context.source.len);

    const spelled = scan.trim_ascii(typed.text(context.source));

    return scan.word_listed(&zig_allocator_types, spelled);
}

pub fn repeats_a_string(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);
    assert(context.source.len <= std.math.maxInt(u32));

    if (context.front.language != .python) return false;

    const exact = context.tokens[index].exact_kind(PythonKind) orelse return false;
    const is_mul = exact == .star;

    if (!is_mul) {
        if (exact != .star_equal) return false;
    }

    const before = operand_before(context, index) orelse return false;
    const after = operand_after(context, index) orelse return false;
    if (!context.tokens[before].ends_a_value()) return false;

    if (python_token_is_string_binding(context, before)) return true;

    if (spells_a_string_operand(context, context.tokens[before])) {
        return context.tokens[after].kind != .number;
    }

    if (!is_mul) return false;
    if (python_token_is_string_binding(context, after)) return true;

    if (spells_a_string_operand(context, context.tokens[after])) {
        return context.tokens[before].kind != .number;
    }

    return false;
}

fn python_token_is_string_binding(context: *const Context, index: u32) bool {
    assert(context.front.language == .python);
    assert(index < context.tokens.len);

    const token = context.tokens[index];
    if (token.kind != .identifier) return false;

    if (context.significant_before(index)) |previous| {
        if (context.tokens[previous].is_punctuation(.dot)) return false;
    }

    const bound = binding_of_token(context, token) orelse return false;

    if (bound.node < context.front.node_count()) {
        const declaration = context.view(bound.node).declaring_of();

        if (declaration.type_of()) |typed| {
            const name = scan.trim_ascii(typed.text(context.source));
            if (scan.word_listed(&python_string_type_names, name)) return true;
        }
    }

    const is_variable = bound.class == .local or bound.class == .constant;

    if (is_variable) {
        const value = binding_value_of(context, bound) orelse return false;
        if (value != .python) return false;
        return python_expression_is_string(context, value.python);
    }

    if (bound.class == .parameter) return python_parameter_called_with_string(context, bound);
    return false;
}

fn python_expression_is_string(context: *const Context, raw: PythonView) bool {
    assert(context.front.language == .python);
    assert(raw.index() < raw.node_count());

    const expression = raw.unwrap_parenthesized();

    if (expression.kind() == .joined_str) return true;

    if (expression.as_constant()) |constant| {
        const class = constant.literal_class();
        return class == .text or class == .bytes;
    }

    if (expression.kind() != .call) return false;

    const call = expression.as_call() orelse return false;
    const callee = call.callee() orelse return false;
    const text = scan.trim_ascii(callee.text(context.source));
    if (scan.word_listed(&python_string_return_functions, text)) return true;

    if (callee.kind() != .attribute) return false;

    const leaf = python_dotted_leaf(context, callee) orelse return false;
    return scan.word_listed(&python_string_return_methods, leaf);
}

fn python_parameter_called_with_string(context: *const Context, bound: Binding) bool {
    assert(context.front.language == .python);
    assert(bound.class == .parameter);

    const function_view = context.function_at(bound.name.offset) orelse return false;
    if (function_view != .python) return false;

    const function = function_view.python.as_function() orelse return false;
    const target_row = row_of(context, function_view.index()) orelse return false;
    const slot = python_parameter_slot(context, function, bound.name.offset) orelse return false;
    const parameter_name = context.span_text(bound.name);
    const called_name = context.span_text(context.tables.functions()[target_row].name);
    if (called_name.len == 0) return false;

    const edges = context.tables.edges.const_slice();
    var called = context.listed(&.{ .name = called_name, .role = .call_edge });
    var saw_string = false;

    for (0..called.remaining()) |_| {
        const edge = edges[called.next() orelse break];
        if (edge.target != target_row) continue;

        const call_view = context.view_at(.call, edge.call.offset) orelse continue;
        if (call_view != .python) continue;

        const py_call = call_view.python.as_call() orelse continue;

        const argument = python_call_argument_for(context, py_call, &.{
            .name = parameter_name,
            .slot = slot,
        }) orelse continue;

        if (python_argument_is_number_or_none(argument)) return false;
        if (python_expression_is_string(context, argument)) saw_string = true;
    }

    return saw_string;
}

fn python_parameter_slot(
    context: *const Context,
    function: scylla.python.FunctionDef,
    name_offset: u32,
) ?u32 {
    assert(context.front.language == .python);
    assert(name_offset < context.source.len);

    var parameters = function.parameters();
    var slot: u32 = 0;

    for (0..parameters.remaining) |position| {
        const parameter = parameters.next() orelse break;
        const class = function.parameter_class(&parameter);
        if (class == .positional_rest) break;
        if (class == .keyword_rest) break;

        const name_position = parameter.name_token() orelse continue;
        const token = parameter.view.token_at(name_position);

        if (position == 0) {
            const text = token.text(context.source);

            const names_the_receiver = std.mem.eql(u8, text, self_word) or
                std.mem.eql(u8, text, "cls");

            if (names_the_receiver) {
                if (token.offset == name_offset) return null;

                continue;
            }
        }

        if (token.offset == name_offset) return slot;

        slot += 1;
    }

    return null;
}

fn python_call_argument_for(
    context: *const Context,
    call: scylla.python.Call,
    target: *const struct { name: []const u8, slot: u32 },
) ?PythonView {
    assert(context.front.language == .python);
    assert(target.name.len > 0);

    var keywords = call.keywords();

    for (0..keywords.remaining) |_| {
        const keyword = keywords.next() orelse break;
        const name_position = keyword.name_token() orelse continue;
        if (!std.mem.eql(u8, context.front_text(name_position), target.name)) continue;

        return keyword.value();
    }

    var arguments = call.arguments();

    for (0..target.slot + 1) |position| {
        const argument = arguments.next() orelse return null;
        if (argument.kind() == .starred) return null;
        if (position == target.slot) return argument;
    }

    return null;
}

fn go_panic_spans_build(context: *const Context, failures: *FailureSpans) void {
    assert(context.front.language == .go);
    assert(failures.count == 0);

    var calls = context.views(.call);

    for (0..calls.remaining) |_| {
        const view = calls.next() orelse break;
        if (!go_is_panic_call(context, view)) continue;

        const span = view.span();
        if (span.length > 0) failures.push(span);
    }
}

fn go_is_panic_call(context: *const Context, call: View) bool {
    assert(context.front.language == .go);
    assert(call.category() == .call);

    const held = call.as_call() orelse return false;
    if (held.receiver() != null) return false;

    const callee = held.callee() orelse return false;
    const span = callee.span();
    if (!std.mem.eql(u8, context.span_text(span), go_panic_name)) return false;

    const bindings = context.front.bindings();
    const reference = bindings.reference_bound_named(span) orelse return true;

    return switch (bindings.reference_at(reference).resolution) {
        .bound => false,
        .builtin, .external, .maybe, .unresolved => true,
    };
}

pub fn failure_spans_build(context: *const Context, failures: *FailureSpans) void {
    assert(context.source.len <= std.math.maxInt(u32));
    assert(failures.count == 0);

    switch (context.front.language) {
        .go => go_panic_spans_build(context, failures),
        .python => python_failure_spans_build(context, failures),
        else => {},
    }
}

fn python_failure_spans_build(context: *const Context, failures: *FailureSpans) void {
    assert(context.front.language == .python);
    assert(failures.count == 0);

    for (context.front.nodes_of(.expression)) |position| {
        const view = context.view(position);

        const span = switch (view.python.kind()) {
            .assert => if (view.python.child_at(1)) |message| message.span() else continue,
            .raise => raise: {
                if (python_raise_message_span(context, view)) |message| {
                    if (message.length > 0) failures.push(message);
                }

                break :raise view.span();
            },
            else => continue,
        };

        if (span.length > 0) failures.push(span);
    }
}

fn python_raise_message_span(context: *const Context, raise_view: View) ?Span {
    assert(raise_view == .python);
    assert(raise_view.python.kind() == .raise);

    const parent = raise_view.parent() orelse return null;
    if (parent != .python) return null;
    if (parent.python.kind() != .block) return null;

    const previous = raise_view.sibling_previous() orelse return null;
    const statement = previous.python;
    const is_assign = statement.kind() == .assign or statement.kind() == .ann_assign;
    if (!is_assign) return null;

    const assign = statement.as_assign() orelse return null;
    var targets = assign.targets();
    const target = targets.next() orelse return null;
    if (targets.next() != null) return null;
    if (target.kind() != .name_node) return null;

    const target_token = target.token_first(.identifier) orelse return null;
    const name = context.front_text(target_token);
    if (name.len == 0) return null;

    const function = raise_view.enclosing_function() orelse return null;
    const bound_index = python_raise_reads_binding(context, raise_view, name) orelse return null;
    const bindings = context.front.bindings();
    const bound = bindings.at(bound_index);
    if (bindings.scope_at(bound.scope).node != function.index()) return null;

    const escapes = python_binding_escapes_raise(context, &.{
        .bound_index = bound_index,
        .function = function,
        .raise_view = raise_view,
        .statement = statement,
    });

    if (escapes) return null;

    const value = assign.value() orelse return null;
    return value.span();
}

fn python_raise_reads_binding(context: *const Context, raise_view: View, name: []const u8) ?u32 {
    assert(raise_view == .python);
    assert(name.len > 0);

    const bindings = context.front.bindings();
    const tokens = context.tokens_in(raise_view.span());

    for (tokens) |token| {
        if (token.kind != .identifier) continue;
        if (!std.mem.eql(u8, context.text(token), name)) continue;

        const index = bindings.reference_bound_named(token.span()) orelse continue;
        const reference = bindings.reference_at(index);
        if (reference.is_store) continue;

        switch (reference.resolution) {
            .bound => |bound_index| return bound_index,
            .builtin, .external, .maybe, .unresolved => continue,
        }
    }

    return null;
}

fn python_binding_escapes_raise(
    context: *const Context,
    options: *const PythonRaiseBinding,
) bool {
    const bindings = context.front.bindings();

    assert(options.bound_index < bindings.count());
    assert(options.raise_view == .python);

    const bound = bindings.at(options.bound_index);
    const in_try = python_inside_try(options.statement, options.function);
    var references = bindings.references_of(options.bound_index);

    for (0..references.remaining) |_| {
        const reference = references.next() orelse break;
        if (reference.is_store) continue;
        if (options.raise_view.span().contains(reference.name.offset)) continue;
        if (reference.scope != bound.scope) return true;

        if (in_try) {
            if (!python_node_inside_raise(context, reference.node, options.function)) return true;
        }
    }

    return false;
}

fn python_inside_try(statement: PythonView, function: View) bool {
    assert(statement.index() < statement.node_count());
    assert(function.index() < statement.node_count());

    var current = statement.parent();

    for (0..ancestor_depth_max) |_| {
        const held = current orelse return false;
        if (held.index() <= function.index()) return false;
        if (held.kind() == .@"try") return true;
        if (held.kind() == .try_star) return true;

        current = held.parent();
    }

    return false;
}

fn python_node_inside_raise(context: *const Context, node: u32, function: View) bool {
    assert(context.front.language == .python);
    assert(node < context.front.node_count());

    var current: ?PythonView = context.view(node).python;

    for (0..ancestor_depth_max) |_| {
        const held = current orelse return false;
        if (held.kind() == .raise) return true;
        if (held.index() <= function.index()) return false;

        current = held.parent();
    }

    return false;
}

fn binding_of_token(context: *const Context, token: Token) ?Binding {
    assert(token.end() <= context.source.len);
    assert(token.length > 0);

    const bindings = context.front.bindings();
    const reference = bindings.reference_bound_named(token.span()) orelse return null;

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

pub fn mentions_word(options: *const struct { text: []const u8, word: []const u8 }) bool {
    assert(options.text.len > 0);
    assert(options.word.len > 0);
    assert(options.text.len <= std.math.maxInt(u32));

    var start: u32 = 0;

    for (0..options.text.len + 1) |_| {
        const found = std.mem.findPos(u8, options.text, start, options.word) orelse return false;

        if (stands_alone(options.text, .{
            .end = found + options.word.len,
            .start = found,
        })) return true;

        start = @intCast(found + 1);
    }

    return false;
}

fn stands_alone(text: []const u8, span: struct { end: usize, start: usize }) bool {
    assert(span.start < span.end);
    assert(span.end <= text.len);

    if (span.start > 0) {
        if (scan.is_identifier_part(text[span.start - 1])) return false;
    }

    if (span.end < text.len) {
        if (scan.is_identifier_part(text[span.end])) return false;
    }

    return true;
}

fn operand_before(context: *const Context, index: u32) ?u32 {
    assert(index < context.tokens.len);

    var cursor = index;

    for (0..operand_scan_max) |_| {
        if (cursor == 0) return null;

        cursor -= 1;

        if (context.tokens[cursor].kind != .comment) break;
    } else return null;

    assert(cursor < index);

    return cursor;
}

fn operand_after(context: *const Context, index: u32) ?u32 {
    assert(index < context.tokens.len);

    var cursor = index + 1;

    for (0..operand_scan_max) |_| {
        if (cursor >= context.tokens.len) return null;
        if (context.tokens[cursor].kind != .comment) break;

        cursor += 1;
    } else return null;

    assert(cursor > index);
    assert(cursor < context.tokens.len);

    return cursor;
}

fn python_argument_is_number_or_none(argument: PythonView) bool {
    assert(argument.index() < argument.node_count());
    assert(argument.token_start() <= argument.token_end());

    if (argument.as_constant()) |constant| {
        const class = constant.literal_class();
        return class == .number or class == .none or class == .boolean;
    }

    if (argument.kind() != .unary_op) return false;

    const operand = argument.child_first() orelse return false;
    const constant = operand.as_constant() orelse return false;
    return constant.literal_class() == .number;
}

fn python_dotted_leaf(context: *const Context, view: PythonView) ?[]const u8 {
    assert(context.front.language == .python);
    assert(view.index() < context.front.node_count());

    if (view.kind() == .name_node) {
        return view.token_at(view.token_first(.identifier) orelse return null).text(context.source);
    }

    if (view.kind() != .attribute) return null;

    var identifiers = view.positions_of(.identifier);
    var last: ?u32 = null;

    for (0..identifiers.remaining) |_| last = identifiers.next() orelse break;

    return view.token_at(last orelse return null).text(context.source);
}

fn row_of(context: *const Context, node: u32) ?u32 {
    const functions = context.tables.functions();

    assert(node < context.front.node_count());

    const held = context.tables.function_at(node) orelse return null;
    const distance = @intFromPtr(held) - @intFromPtr(functions.ptr);
    const row: u32 = @intCast(@divExact(distance, @sizeOf(CallsFunction)));

    assert(row < functions.len);
    assert(functions[row].node == node);

    return row;
}

fn significant_within(context: *const Context, options: struct { end: u32, start: u32 }) ?u32 {
    assert(options.start <= options.end);
    assert(options.end <= context.tokens.len);

    for (context.tokens[options.start..options.end], options.start..) |token, index| {
        if (!Token.is_significant(token.kind)) continue;

        const found: u32 = @intCast(index);

        assert(found < options.end);

        return found;
    }

    return null;
}

fn significant_before_within(
    context: *const Context,
    options: struct { end: u32, start: u32 },
) ?u32 {
    assert(options.start <= options.end);
    assert(options.end <= context.tokens.len);

    var cursor = options.end;

    for (0..options.end - options.start) |_| {
        cursor -= 1;

        if (Token.is_significant(context.tokens[cursor].kind)) {
            assert(cursor >= options.start);
            assert(cursor < options.end);

            return cursor;
        }
    }

    return null;
}

fn significant_within_slice(tokens: []const Token) ?usize {
    assert(tokens.len <= std.math.maxInt(u32));

    for (tokens, 0..) |token, index| {
        if (Token.is_significant(token.kind)) {
            assert(index < tokens.len);

            return index;
        }
    }

    return null;
}

fn significant_before_slice(tokens: []const Token) ?usize {
    assert(tokens.len <= std.math.maxInt(u32));

    var cursor = tokens.len;

    for (0..tokens.len) |_| {
        cursor -= 1;

        if (Token.is_significant(tokens[cursor].kind)) {
            assert(cursor < tokens.len);

            return cursor;
        }
    }

    return null;
}

fn spelled_unwrapped(
    context: *const Context,
    name: Span,
    buffer: *[callee_spelling_max]u8,
) []const u8 {
    assert(name.end() <= context.source.len);
    assert(name.length > 0);

    const written = context.span_text(name);
    if (std.mem.findAny(u8, written, &std.ascii.whitespace) == null) return written;

    var length: usize = 0;
    var previous: ?Token = null;

    for (context.tokens_in(name)) |token| {
        if (!Token.is_significant(token.kind)) continue;

        const gap = if (previous) |held| context.source[held.end()..token.offset] else "";
        const kept = if (std.mem.findNone(u8, gap, horizontal_space) == null) gap else "";
        const text = context.text(token);
        if (length + kept.len + text.len > buffer.len) return "";

        @memcpy(buffer[length..][0..kept.len], kept);
        @memcpy(buffer[length + kept.len ..][0..text.len], text);

        length += kept.len + text.len;
        previous = token;
    }

    assert(length <= buffer.len);

    return buffer[0..length];
}

fn spells_a_string_operand(context: *const Context, token: Token) bool {
    assert(token.end() <= context.source.len);

    if (token.kind != .string) return false;

    const is_char = switch (context.front.language) {
        .go => token.exact_kind(GoKind) == .rune_literal,
        .rust => token.exact_kind(RustKind) == .char_literal,
        else => false,
    };

    if (is_char) return false;

    const text = context.text(token);

    assert(text.len == token.length);

    for (context.conventions.strings_bytes_prefixes) |prefix| {
        if (std.mem.startsWith(u8, text, prefix)) return false;
    }

    return true;
}

fn token_span(tokens: []const Token, options: struct { first: u32, last: u32 }) Span {
    assert(options.first <= options.last);
    assert(options.last < tokens.len);

    return Span.between(.{
        .start = tokens[options.first].offset,
        .stop = tokens[options.last].end(),
    });
}

fn type_name(spelled: []const u8) []const u8 {
    assert(spelled.len <= std.math.maxInt(u32));

    var text = std.mem.trimStart(u8, spelled, scan.ascii_whitespace);

    for (0..reference_depth_max) |_| {
        if (!std.mem.startsWith(u8, text, "&")) break;

        text = std.mem.trimStart(u8, text[1..], scan.ascii_whitespace);

        if (std.mem.startsWith(u8, text, "'")) {
            text = std.mem.trimStart(u8, text[identifier_end(text, 1)..], scan.ascii_whitespace);
        }

        if (std.mem.startsWith(u8, text, "mut ")) {
            text = std.mem.trimStart(u8, text["mut ".len..], scan.ascii_whitespace);
        }
    }

    for (0..type_path_depth_max) |_| {
        const rest = text[identifier_end(text, 0)..];
        if (!std.mem.startsWith(u8, rest, type_path_separator)) break;

        text = rest[type_path_separator.len..];
    }

    const name = text[0..identifier_end(text, 0)];

    assert(name.len <= spelled.len);

    return name;
}

fn identifier_end(text: []const u8, start: u32) u32 {
    assert(start <= text.len);

    const end = for (text[start..], start..) |byte, index| {
        if (!scan.is_identifier_part(byte)) break index;
    } else text.len;

    assert(end >= start);
    assert(end <= text.len);

    return @intCast(end);
}

fn expect_count(language: Language, source: []const u8, expected: u32) !void {
    assert(languages.linted_set.contains(language));
    assert(source.len > 0);
    assert(expected <= testing.limits.diagnostic_count_max);

    var findings = try testing.analyze(no_dynamic_alloc, language, source);
    defer findings.deinit();

    if (findings.count() != expected) findings.print();

    try std.testing.expectEqual(expected, findings.count());
}

test "a zig labeled switch that continues counts as a loop in main" {
    const source = "const std = @import(\"std\");\n" ++
        "const State = enum { start, done };\n\n" ++
        "pub fn main(gpa: std.mem.Allocator) !void {\n" ++
        "    const before = try gpa.alloc(u8, 4);\n" ++
        "    var state: State = .start;\n" ++
        "    sw: switch (state) {\n" ++
        "        .start => {\n" ++
        "            _ = try gpa.alloc(u8, 1);\n" ++
        "            continue :sw .done;\n" ++
        "        },\n" ++
        "        .done => {},\n" ++
        "    }\n" ++
        "    const after = try gpa.alloc(u8, 10);\n" ++
        "    _ = .{ before, after };\n}\n";

    const straight = "const std = @import(\"std\");\n" ++
        "const State = enum { start, done };\n\n" ++
        "pub fn main(gpa: std.mem.Allocator) !void {\n" ++
        "    const state: State = .start;\n" ++
        "    sw: switch (state) {\n" ++
        "        .start => {\n" ++
        "            _ = try gpa.alloc(u8, 1);\n" ++
        "            break :sw;\n" ++
        "        },\n" ++
        "        .done => {},\n" ++
        "    }\n" ++
        "    const after = try gpa.alloc(u8, 10);\n" ++
        "    _ = after;\n}\n";

    try testing.expect_anchors(no_dynamic_alloc, .zig, source, &.{ .{ 9, 21 }, .{ 14, 23 } });
    try testing.expect_quiet(no_dynamic_alloc, .zig, straight);

    const helper_inlined = "const std = @import(\"std\");\n" ++
        "const State = enum { start, done };\n\n" ++
        "fn step(gpa: std.mem.Allocator) !void {\n" ++
        "    const setup_buf = try gpa.alloc(u8, 4);\n" ++
        "    var state: State = .start;\n" ++
        "    sw: switch (state) {\n" ++
        "        .start => {\n" ++
        "            _ = try gpa.alloc(u8, 1);\n" ++
        "            continue :sw .done;\n" ++
        "        },\n" ++
        "        .done => {},\n" ++
        "    }\n" ++
        "    const tail = try gpa.alloc(u8, 8);\n" ++
        "    _ = .{ setup_buf, tail };\n}\n\n" ++
        "pub fn main(gpa: std.mem.Allocator) !void {\n" ++
        "    try step(gpa);\n" ++
        "    const end_buf = try gpa.alloc(u8, 16);\n" ++
        "    _ = end_buf;\n}\n";

    try testing.expect_anchors(no_dynamic_alloc, .zig, helper_inlined, &.{
        .{ 9, 21 },
        .{ 14, 22 },
        .{ 20, 25 },
    });
}

test "a zig call passed an allocator field or std heap allocator reports" {
    const loud = "const std = @import(\"std\");\n" ++
        "const Allocator = std.mem.Allocator;\n\n" ++
        "const Worker = struct {\n" ++
        "    fba: std.heap.FixedBufferAllocator,\n" ++
        "    gpa: Allocator,\n" ++
        "    count: usize,\n\n" ++
        "    fn run(self: *Worker, server: *Server) !void {\n" ++
        "        const local_gpa = self.gpa;\n" ++
        "        _ = try Other.init(self.gpa);\n" ++
        "        _ = try Other.parse(self.gpa, \"x\");\n" ++
        "        _ = try Other.init(local_gpa);\n" ++
        "        _ = try AstGen.generate(server.allocator, 1);\n" ++
        "        _ = try Other.init(std.heap.page_allocator);\n" ++
        "        _ = try Other.init(self.fba.allocator());\n" ++
        "        _ = try Other.check(self.count);\n" ++
        "    }\n};\n";

    try testing.expect_anchors(no_dynamic_alloc, .zig, loud, &.{
        .{ 11, 17 },
        .{ 12, 17 },
        .{ 13, 17 },
        .{ 14, 17 },
        .{ 15, 17 },
    });
}

test "a zig rawAlloc rawResize and rawRemap call reports while rawFree stays quiet" {
    const source = "const std = @import(\"std\");\n\n" ++
        "fn work(gpa: std.mem.Allocator, old: []u8) ?[*]u8 {\n" ++
        "    const ptr = gpa.rawAlloc(64, .@\"8\", @returnAddress()) orelse return null;\n" ++
        "    if (!gpa.rawResize(old, .@\"1\", 128, @returnAddress())) return null;\n" ++
        "    const moved = gpa.rawRemap(old, .@\"1\", 256, @returnAddress());\n" ++
        "    gpa.rawFree(old, .@\"1\", @returnAddress());\n" ++
        "    return moved orelse ptr;\n}\n";

    try testing.expect_anchors(no_dynamic_alloc, .zig, source, &.{
        .{ 4, 17 },
        .{ 5, 10 },
        .{ 6, 19 },
    });
}

test "go address-of slice array and map composite literals report" {
    const loud = "package p\n\nfunc work() {\n" ++
        "\tu := &[]int{1}\n" ++
        "\tv := &map[string]int{\"a\": 1}\n" ++
        "\tw := &[2]int{1, 2}\n" ++
        "\tx := &[]*Item{}\n" ++
        "\t_ = u\n\t_ = v\n\t_ = w\n\t_ = x\n}\n";

    const quiet = "package p\n\nfunc work() {\n" ++
        "\ta := [2]int{1, 2}\n" ++
        "\tb := Item{}\n" ++
        "\t_ = a\n\t_ = b\n}\n";

    try testing.expect_anchors(no_dynamic_alloc, .go, loud, &.{
        .{ 4, 13 },
        .{ 5, 22 },
        .{ 6, 14 },
        .{ 7, 15 },
    });

    try testing.expect_quiet(no_dynamic_alloc, .go, quiet);
}

test "go byte and rune slice conversions and growing buffer methods report" {
    const loud = "package p\n\nimport (\n\t\"bytes\"\n\t\"strings\"\n)\n\n" ++
        "type Renderer struct {\n\tqueued strings.Builder\n}\n\n" ++
        "func run(s string, b []byte, r *Renderer, param *strings.Builder) {\n" ++
        "\tbb := []byte(s)\n" ++
        "\trr := []rune(s)\n" ++
        "\tvar sb strings.Builder\n" ++
        "\tsb.Grow(10)\n" ++
        "\tsb.WriteString(s)\n" ++
        "\tsb.WriteByte('a')\n" ++
        "\tb2 := strings.Builder{}\n" ++
        "\tb2.WriteString(s)\n" ++
        "\tparam.WriteString(s)\n" ++
        "\tvar buf bytes.Buffer\n" ++
        "\tbuf.WriteString(s)\n" ++
        "\tbuf.Write(b)\n" ++
        "\tr.queued.WriteString(s)\n" ++
        "\t_ = bb\n\t_ = rr\n}\n";

    const quiet = "package p\n\nimport \"os\"\n\n" ++
        "func run(f *os.File, b []byte, s string, x int) {\n" ++
        "\t_ = byte(x)\n" ++
        "\t_ = rune(x)\n" ++
        "\t_, _ = f.Write(b)\n" ++
        "\t_, _ = f.WriteString(s)\n}\n";

    try expect_count(.go, loud, 10);
    try testing.expect_quiet(no_dynamic_alloc, .go, quiet);
}

test "python assert messages and go panic arguments are exempt" {
    const source_python = "def work(meth, method, items, a, b):\n" ++
        "    assert meth is not None, f\"Unimplemented {method}\"\n" ++
        "    assert a in [b, meth], \"bad: %s\" % method\n";

    const go_source = "package p\n\nimport \"fmt\"\n\nfunc work(n int) {\n" ++
        "\tif n < 0 {\n\t\tpanic(fmt.Sprintf(\"n must be positive: %d\", n))\n\t}\n" ++
        "\t_ = fmt.Sprintf(\"ok: %d\", n)\n}\n";

    try testing.expect_anchors(no_dynamic_alloc, .python, source_python, &.{.{ 3, 17 }});
    try testing.expect_anchors(no_dynamic_alloc, .go, go_source, &.{.{ 9, 6 }});
}

test "rust container growth methods constructors and string transforms report" {
    const loud = "fn work(items: &[u8], text: &str, ch: char, opt: &mut Option<u32>) {\n" ++
        "    let mut v = Vec::new();\n" ++
        "    v.extend_from_slice(items);\n" ++
        "    v.reserve_exact(4);\n" ++
        "    let mut q = VecDeque::new();\n" ++
        "    q.push_back(1);\n" ++
        "    q.push_front(2);\n" ++
        "    let mut s = String::new();\n" ++
        "    s.insert_str(0, text);\n" ++
        "    let a = HashSet::from([1, 2]);\n" ++
        "    let b = BTreeSet::from([1, 2]);\n" ++
        "    let c = VecDeque::from(v);\n" ++
        "    let d = BinaryHeap::from(items.to_vec());\n" ++
        "    let e: Vec<u8> = Vec::from_iter([1, 2]);\n" ++
        "    let f: HashSet<u8> = HashSet::from_iter([1, 2]);\n" ++
        "    let g = text.to_lowercase();\n" ++
        "    let h = text.to_uppercase();\n" ++
        "    let i = text.replace(\"a\", \"b\");\n" ++
        "    let _ = opt.replace(3);\n" ++
        "    let _ = ch.to_lowercase();\n" ++
        "    let _ = (q, s, a, b, c, d, e, f, g, h, i);\n}\n";

    try expect_count(.rust, loud, 15);
}

test "odin allocating core procedures and builtins report" {
    const source = "package p\n\nimport \"core:fmt\"\nimport \"core:slice\"\n" ++
        "import \"core:strings\"\n\n" ++
        "work :: proc(parts: []string, s: string) {\n" ++
        "    _ = fmt.aprint(s)\n" ++
        "    _ = fmt.aprintln(s)\n" ++
        "    _ = fmt.tprint(s)\n" ++
        "    _ = fmt.tprintln(s)\n" ++
        "    _ = fmt.caprintf(\"%s\", s)\n" ++
        "    _ = strings.join(parts, \",\")\n" ++
        "    _ = strings.split(s, \",\")\n" ++
        "    _ = strings.repeat(s, 3)\n" ++
        "    _ = strings.clone_to_cstring(s)\n" ++
        "    b: strings.Builder\n" ++
        "    strings.builder_init(&b)\n" ++
        "    _ = slice.clone(parts)\n" ++
        "    xs: [dynamic]int\n" ++
        "    append_elems(&xs, 1, 2)\n" ++
        "    inject_at(&xs, 0, 3)\n" ++
        "    m: map[int]int\n" ++
        "    map_insert(&m, 1, 2)\n}\n";

    try expect_count(.odin, source, 14);
}

test "a helper called only at module or package level is initialization" {
    const py_quiet = "def build_table(n):\n    return [i * 2 for i in range(n)]\n\n\n" ++
        "TABLE = build_table(10)\n";

    const py_loud = "def build_table(n):\n    return [i * 2 for i in range(n)]\n\n\n" ++
        "TABLE = build_table(10)\n\n\ndef work():\n    return build_table(5)\n";

    const go_quiet = "package p\n\nvar table = buildTable(10)\n\n" ++
        "func buildTable(n int) []int {\n\treturn make([]int, n)\n}\n";

    const js_quiet = "function buildTable(n) {\n    return new Array(n);\n}\n\n" ++
        "const TABLE = buildTable(10);\n";

    const js_instance_field = "function buildTable(n) {\n    return new Array(n);\n}\n\n" ++
        "class Pool {\n    items = buildTable(10);\n}\n";

    const py_two_levels = "def leaf(n):\n    return [i for i in range(n)]\n\n\n" ++
        "def build_table(n):\n    return leaf(n)\n\n\n" ++
        "TABLE = build_table(10)\n";

    const js_callback_escape = "function buildTable(n) {\n    return new Array(n);\n}\n\n" ++
        "const TABLE = buildTable(10);\n" ++
        "bus.on(buildTable);\n";

    try testing.expect_quiet(no_dynamic_alloc, .python, py_quiet);
    try expect_count(.python, py_loud, 1);
    try expect_count(.python, py_two_levels, 1);
    try testing.expect_quiet(no_dynamic_alloc, .go, go_quiet);
    try testing.expect_quiet(no_dynamic_alloc, .javascript, js_quiet);
    try expect_count(.javascript, js_instance_field, 1);
    try expect_count(.javascript, js_callback_escape, 1);
}

test "python and go string transforms report while numeric multiplication stays quiet" {
    const source_python = "def handle(name: str, data: bytes, count: int, dt):\n" ++
        "    a = name.upper()\n" ++
        "    b = name.replace(\"a\", \"b\")\n" ++
        "    c = name.strip()\n" ++
        "    d = name.encode()\n" ++
        "    e = data.decode()\n" ++
        "    f = name.split(\",\")\n" ++
        "    g = name * 3\n" ++
        "    h = count * 3\n" ++
        "    i = dt.replace(year=2026)\n" ++
        "    return a, b, c, d, e, f, g, h, i\n";

    const py_inferred = "def handle(name, count):\n" ++
        "    a = name * 3\n" ++
        "    b = count * 3\n" ++
        "    return a, b\n\n\n" ++
        "def main():\n" ++
        "    for _ in range(3):\n" ++
        "        handle(\"abc\", 2)\n";

    const go_source = "package p\n\nimport (\n\t\"errors\"\n\t\"fmt\"\n\t\"strings\"\n)\n\n" ++
        "func handle(s string) {\n" ++
        "\t_ = strings.ToUpper(s)\n" ++
        "\t_ = strings.ReplaceAll(s, \"a\", \"b\")\n" ++
        "\t_ = strings.Fields(s)\n" ++
        "\t_ = fmt.Errorf(\"bad: %s\", s)\n" ++
        "\t_ = errors.New(\"bad\")\n" ++
        "\t_ = strings.TrimSpace(s)\n}\n";

    try expect_count(.python, source_python, 7);
    try testing.expect_anchors(no_dynamic_alloc, .python, py_inferred, &.{.{ 2, 14 }});
    try expect_count(.go, go_source, 5);
}

test "a rust replace of two arguments allocates only where the file shows text" {
    const source = "fn work(editor: &SyntaxEditor, old: &Node, new: &Node, text: &str) {\n" ++
        "    editor.replace(old, new);\n" ++
        "    held().replace(old.syntax(), new.syntax());\n" ++
        "    let a = text.replace(old, new);\n" ++
        "    let b = held().replace('a', new);\n" ++
        "    let c = held().replace(old, \"b\");\n" ++
        "    let d = held().replace(old, &format!(\"{new}\"));\n" ++
        "    let e = held().trim().replace(old, new);\n" ++
        "    a = held().replace(old, new);\n" ++
        "    keep(held().replace(\"a\", new));\n" ++
        "    keep((a, b, c, d, e));\n}\n";

    try testing.expect_anchors(no_dynamic_alloc, .rust, source, &.{
        .{ 4, 13 },
        .{ 5, 13 },
        .{ 6, 13 },
        .{ 7, 13 },
        .{ 8, 13 },
        .{ 9, 9 },
        .{ 10, 10 },
        .{ 7, 34 },
    });
}
