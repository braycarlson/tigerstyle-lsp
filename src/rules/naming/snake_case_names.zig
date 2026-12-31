const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const languages = @import("../../linter.zig").languages;
const naming = @import("../naming.zig");
const scan = scylla.scan;
const stream = scylla.stream;
const support = @import("../support.zig");
const testing = @import("../testing.zig");
const Context = @import("../context.zig");
const Declaration = Declarations.Declaration;
const Declarations = @import("../declarations.zig");
const Imports = @import("../../linter.zig").Imports;
const Overrides = @import("../overrides.zig");
const Rendered = naming.Rendered;
const Rule = scylla.Rule;
const Sink = scylla.rule.Sink;
const Span = scylla.Span;
const View = scylla.View;
const ZigView = scylla.zig.View;
const words_module = @import("../../linter.zig").words;

pub const rule: Rule = .{
    .citations = &.{
        .{
            .standard = "TigerStyle",
            .text = "\"Use `snake_case` for function, variable, and file names. The underscore " ++
                "is the closest thing we have as programmers to a space, and helps to separate " ++
                "words and encourage descriptive names. We don't use Zig's `CamelCase.zig` " ++
                "style for \"struct\" files to keep the convention simple and consistent.\"",
        },
    },
    .code = "TS032",
    .default_on = false,
    .description = "A function, variable, or file name is snake_case, so casing carries no " ++
        "meaning of its own.",
    .explanation = "",
    .fix_title = "",
    .fixable = .sometimes,
    .group = .stable,
    .name = "snake-case-names",
    .severity = .warning,
    .summary = "Name functions, variables, and files in `snake_case`",
    .url = "",
};

const go_test_prefixes = [_][]const u8{ "Benchmark", "Example", "Fuzz", "Test" };
const message = "the name carries uppercase letters; write it in snake_case";
const message_screaming = "the name carries lowercase letters; write it in SCREAMING_SNAKE_CASE";

const standard_type_argument_zero_functions = [_][]const u8{
    "Child",
    "DeclEnum",
    "Elem",
    "FieldEnum",
    "Tag",
    "alloc",
    "asBytes",
    "bytesAsSlice",
    "bytesAsValue",
    "create",
    "destroy",
    "dupe",
    "dupeSentinel",
    "dupeZ",
    "fieldNames",
    "fields",
    "refAllDecls",
    "refAllDeclsRecursive",
    "stringToEnum",
    "values",
    "zeroInit",
    "zeroes",
};

const type_argument_zero_builtins = [_][]const u8{
    "@FieldType",
    "@alignOf",
    "@as",
    "@bitOffsetOf",
    "@bitSizeOf",
    "@hasDecl",
    "@hasField",
    "@offsetOf",
    "@sizeOf",
    "@typeInfo",
    "@typeName",
    "@unionInit",
};

const unwrap_depth_max: u32 = 16;
const vector_builtin = "@Vector";

const zig_type_builtins = [_][]const u8{
    "@Enum",
    "@ErrorSet",
    "@FieldType",
    "@Float",
    "@Fn",
    "@Int",
    "@Opaque",
    "@Pointer",
    "@Struct",
    "@This",
    "@Tuple",
    "@" ++ "Type",
    "@TypeOf",
    "@Union",
    "@Vector",
};

pub fn run(context: *const Context, sink: *Sink) void {
    file_name_check(context, sink);

    var header_mirror: ?bool = null;
    var names = naming.names_of(context);

    for (0..names.count_max()) |_| {
        const declaration = names.next() orelse break;

        assert(declaration.token < context.tokens.len);

        if (declaration.kind == .type) {
            if (!naming.is_rust_constant_parameter(declaration.node)) continue;
        }

        if (naming.stub_dictates(context, &declaration)) continue;
        if (Overrides.dictates(context, &declaration)) continue;

        name_check(&names, sink, &declaration, &header_mirror);
    }
}

fn name_check(
    names: *naming.Names,
    sink: *Sink,
    declaration: *const Declaration,
    header_mirror: *?bool,
) void {
    const context = names.context;

    assert(declaration.token < context.tokens.len);

    const token = context.tokens[declaration.token];
    const name = naming.name_of(context, token);
    const trimmed = naming.trimmed_underscores(name);
    if (trimmed.len == 0) return;

    if (is_rust_constant_item(context, declaration)) {
        rust_constant_check(names, sink, declaration, &.{ .name = name, .trimmed = trimmed });

        return;
    }

    if (screaming_exempt(context, declaration, trimmed)) return;
    if (naming.framework_dictates(context, declaration)) return;
    if (naming.parses_enum_names(context, declaration)) return;
    if (title_case_exempt(context, declaration, trimmed)) return;

    const exported = context.grammar.capital_marks_export;

    if (exported) {
        if (names_a_go_test(trimmed)) return;
    }

    const capitals: u32 = if (exported) capitals_of(trimmed) else 0;
    if (!holds_an_upper_case_letter(trimmed[capitals..])) return;
    if (naming.zig_header_exempt(context, declaration, name, header_mirror)) return;
    if (naming.aliases_a_foreign_name(context, declaration, name)) return;

    const rendered = snake_case_of(name, capitals) orelse {
        sink.report(token.span(), message);

        return;
    };

    if (naming.rename_fixed(names, sink, declaration, &.{
        .rendered = rendered.slice(),
        .title = "Rename to snake_case",
    })) {
        sink.report_fixed(token.span(), message);
    } else {
        sink.report(token.span(), message);
    }
}

fn is_rust_constant_item(context: *const Context, declaration: *const Declaration) bool {
    assert(declaration.token < context.tokens.len);
    assert(declaration.node.index() < context.front.node_count());

    if (context.front.language != .rust) return false;
    if (declaration.field) return false;
    if (declaration.parameter) return false;

    return switch (declaration.node.rust.kind()) {
        .const_param, .impl_item_const, .item_const, .item_static, .trait_item_const => true,
        else => false,
    };
}

fn rust_constant_check(
    names: *naming.Names,
    sink: *Sink,
    declaration: *const Declaration,
    options: *const struct { name: []const u8, trimmed: []const u8 },
) void {
    const context = names.context;

    assert(context.front.language == .rust);
    assert(options.trimmed.len > 0);

    if (!holds_a_lower_case_letter(options.trimmed)) return;
    if (naming.aliases_a_foreign_name(context, declaration, options.name)) return;

    const token = context.tokens[declaration.token];

    const rendered = screaming_snake_case_of(options.name) orelse {
        sink.report(token.span(), message_screaming);

        return;
    };

    if (naming.rename_fixed(names, sink, declaration, &.{
        .rendered = rendered.slice(),
        .title = "Rename to SCREAMING_SNAKE_CASE",
    })) {
        sink.report_fixed(token.span(), message_screaming);
    } else {
        sink.report(token.span(), message_screaming);
    }
}

fn screaming_exempt(
    context: *const Context,
    declaration: *const Declaration,
    trimmed: []const u8,
) bool {
    assert(declaration.token < context.tokens.len);
    assert(trimmed.len > 0);

    if (context.front.language == .zig) return false;

    if (context.front.language == .python) {
        if (declaration.kind == .function) return false;
    }

    return naming.is_screaming(trimmed);
}

fn title_case_exempt(
    context: *const Context,
    declaration: *const Declaration,
    trimmed: []const u8,
) bool {
    assert(declaration.token < context.tokens.len);
    assert(trimmed.len > 0);

    if (!context.conventions.title_case_names_types) return false;

    return switch (context.front.language) {
        .python => naming.names_a_type_declaration(context, declaration, trimmed) or
            naming.python_aliases_a_class(context, declaration),
        .zig => naming.names_a_type_declaration(context, declaration, trimmed) or
            naming.is_zig_error_member(context, declaration) or
            zig_holds_a_type(context, declaration, trimmed),
        else => naming.is_title_case(trimmed),
    };
}

fn zig_holds_a_type(
    context: *const Context,
    declaration: *const Declaration,
    trimmed: []const u8,
) bool {
    assert(context.front.language == .zig);
    assert(declaration.token < context.tokens.len);
    assert(trimmed.len > 0);

    if (!naming.is_title_case(trimmed)) return false;
    if (declaration.kind == .function) return false;
    if (declaration.field) return false;
    if (declaration.parameter) return zig_parameter_holds_type(context, declaration);

    if (declaration.node.zig.kind() == .var_decl) {
        const held = declaration.node.zig.as_declaration() orelse return false;
        if (held.type_of() != null) return false;
        if (held.is_mutable()) return false;
        return zig_binding_used_as_type(context, declaration);
    }

    return zig_capture_holds_type(context, declaration);
}

fn zig_parameter_holds_type(context: *const Context, declaration: *const Declaration) bool {
    assert(declaration.parameter);
    assert(declaration.token < context.tokens.len);

    const colon = context.significant_after(declaration.token) orelse return false;
    if (!context.tokens[colon].is_punctuation(.colon)) return false;

    const after = context.significant_after(colon) orelse return false;
    if (!std.mem.eql(u8, context.text(context.tokens[after]), "anytype")) return false;
    return zig_binding_used_as_type(context, declaration);
}

fn zig_capture_holds_type(context: *const Context, declaration: *const Declaration) bool {
    assert(context.front.language == .zig);
    assert(declaration.token < context.tokens.len);

    const node = declaration.node.zig;

    switch (node.kind()) {
        .@"if", .@"while" => {
            if (zig_if_capture_holds_type(context, declaration, node)) return true;
        },
        .@"for" => {
            if (zig_for_capture_holds_type(context, declaration, node)) return true;
        },
        else => {},
    }

    return zig_binding_used_as_type(context, declaration);
}

fn zig_if_capture_holds_type(
    context: *const Context,
    declaration: *const Declaration,
    node: ZigView,
) bool {
    assert(declaration.token < context.tokens.len);
    assert(node.kind() == .@"if" or node.kind() == .@"while");

    if (node.token_first(.else_keyword)) |else_position| {
        if (context.tokens[declaration.token].offset > context.front_token(else_position).offset) {
            return false;
        }
    }

    const raw_condition = node.child_first() orelse return false;
    const condition = naming.zig_unwrap_expression(raw_condition);

    return switch (condition.kind()) {
        .identifier_node => naming.zig_identifier_declared_as_type(context, condition),
        .field_access => field: {
            if (naming.zig_field_access_is_type_information_type(context, condition)) {
                break :field true;
            }

            const last = condition.positions_of(.identifier).last() orelse break :field false;
            const name = naming.zig_unquote_identifier(context.front_text(last));
            break :field zig_file_has_optional_type_field(context, name);
        },
        .call => naming.zig_call_returns_type(context, condition),
        else => false,
    };
}

fn zig_file_has_optional_type_field(context: *const Context, field_name: []const u8) bool {
    assert(context.front.language == .zig);
    assert(field_name.len > 0);

    var declarations = context.nodes().nodes_of(&.{
        .category = .declaration,
        .name = field_name,
        .spelling = .unquoted,
    });

    for (0..context.front.node_count()) |_| {
        const node = declarations.next() orelse break;
        if (node.zig.kind() != .container_field) continue;
        if (!node.zig.holds(.colon)) continue;

        const field = node.zig.as_field() orelse continue;
        const token = field.name_token() orelse continue;
        const unquoted = naming.zig_unquote_identifier(context.front_text(token));
        if (!std.mem.eql(u8, unquoted, field_name)) continue;

        const spelled = field.type_of() orelse continue;
        if (naming.zig_text_is_type_annotation(spelled.text(context.source))) return true;
    }

    return false;
}

fn zig_for_capture_holds_type(
    context: *const Context,
    declaration: *const Declaration,
    node: ZigView,
) bool {
    assert(declaration.token < context.tokens.len);
    assert(node.kind() == .@"for");

    const capture_index = zig_for_capture_index(context, declaration, node) orelse return false;
    const input = naming.zig_for_input_at(node, capture_index) orelse return false;

    return zig_iterable_yields_types(context, input);
}

fn zig_for_capture_index(
    context: *const Context,
    declaration: *const Declaration,
    node: ZigView,
) ?u32 {
    assert(declaration.token < context.tokens.len);
    assert(node.kind() == .@"for");

    const target = context.tokens[declaration.token].offset;
    var positions = node.positions();
    var inside = false;
    var index: u32 = 0;

    for (0..positions.remaining) |_| {
        const position = positions.next() orelse break;
        const kind = node.token_kind(position);

        if (kind == .pipe) {
            if (inside) return null;

            inside = true;

            continue;
        }

        if (!inside) continue;
        if (kind == .comma) index += 1;

        if (kind == .identifier) {
            if (context.front_token(position).offset == target) {
                assert(index < context.tokens.len);

                return index;
            }
        }
    }

    return null;
}

fn zig_iterable_yields_types(context: *const Context, initial: ZigView) bool {
    assert(initial.span().end() <= context.source.len);
    assert(context.front.language == .zig);

    const input = naming.zig_unwrap_expression(initial);
    if (naming.zig_iterable_literal_or_field(context, input)) return true;

    switch (input.kind()) {
        .array_init_dot, .struct_init_dot => {
            var elements = input.children();
            var count: u32 = 0;

            for (0..elements.remaining) |_| {
                const element = elements.next() orelse break;
                if (!naming.zig_expression_is_type(context, element, "T")) return false;

                count += 1;
            }

            return count > 0;
        },
        else => {},
    }

    return naming.zig_identifier_declared_as_type_list(context, input);
}

fn zig_binding_used_as_type(context: *const Context, declaration: *const Declaration) bool {
    assert(context.front.language == .zig);
    assert(declaration.token < context.tokens.len);

    const offset = context.tokens[declaration.token].offset;
    const binding = zig_binding_of(context, offset) orelse return false;
    const bindings = context.front.bindings();
    var references = bindings.references_of(binding);

    for (0..bindings.reference_count()) |_| {
        const reference = references.next() orelse break;
        if (reference.node >= context.front.node_count()) continue;

        const node = context.view(reference.node).zig;
        if (zig_reference_is_type_position(context, node)) return true;
    }

    return false;
}

fn zig_binding_of(context: *const Context, offset: u32) ?u32 {
    assert(offset < context.source.len);
    assert(context.front.language == .zig);

    const bindings = context.front.bindings();
    var declared = context.names().bindings_at(offset);

    for (0..bindings.count()) |_| {
        const index = declared.next() orelse return null;

        if (bindings.at(index).name.offset == offset) {
            assert(index < bindings.count());

            return index;
        }
    }

    return null;
}

fn zig_reference_is_type_position(context: *const Context, initial: ZigView) bool {
    assert(initial.span().end() <= context.source.len);
    assert(context.front.language == .zig);

    var current = initial;

    for (0..unwrap_depth_max) |_| {
        const parent = current.parent() orelse return false;

        if (parent.kind() == .grouped_expression) {
            current = parent;

            continue;
        }

        if (parent.kind() == .field_access) {
            const base = parent.child_first() orelse return false;
            if (base.index() != current.index()) return false;
            if (zig_field_access_calls_init(context, parent)) return true;

            const last = parent.positions_of(.identifier).last() orelse return false;
            if (!naming.is_title_case(naming.zig_unquote_identifier(context.front_text(last)))) {
                return false;
            }

            current = parent;

            continue;
        }

        return zig_parent_is_type_position(context, &.{ .child = current, .parent = parent });
    }

    return false;
}

fn zig_field_access_calls_init(context: *const Context, access: ZigView) bool {
    assert(access.kind() == .field_access);
    assert(access.span().end() <= context.source.len);

    const last = access.positions_of(.identifier).last() orelse return false;
    if (!std.mem.eql(u8, context.front_text(last), "init")) return false;

    const call = access.parent() orelse return false;
    if (call.kind() != .call) return false;

    const callee = call.child_first() orelse return false;

    return callee.index() == access.index();
}

fn zig_parent_is_type_position(
    context: *const Context,
    options: *const struct { child: ZigView, parent: ZigView },
) bool {
    assert(options.parent.span().end() <= context.source.len);
    assert(options.child.index() > options.parent.index());

    const parent = options.parent;
    const child = options.child;

    return switch (parent.kind()) {
        .anyframe_type, .error_union, .merge_error_sets, .optional_type => true,
        .array_type, .ptr_type => last: {
            const element = parent.children().last() orelse break :last false;
            break :last element.index() == child.index();
        },
        .var_decl => declaration: {
            const held = parent.as_declaration() orelse break :declaration false;
            const typed = held.type_of() orelse break :declaration false;
            break :declaration typed.index() == child.index();
        },
        .container_decl, .tagged_union => container: {
            const open = parent.token_first(.paren_open) orelse break :container false;
            const close = parent.token_first(.paren_close) orelse break :container false;
            if (child.token_start() <= open) break :container false;
            break :container child.token_end() <= close;
        },
        .container_field => field: {
            if (!parent.holds(.colon)) {
                if (parent.holds(.equal)) break :field false;
            }

            const held = parent.as_field() orelse break :field false;
            const typed = held.type_of() orelse break :field false;
            break :field typed.index() == child.index();
        },
        .fn_proto => prototype: {
            if (parent.token_first(.paren_close)) |close| {
                if (child.token_end() <= close) break :prototype true;
            }

            const returns = parent.children().last() orelse break :prototype false;
            break :prototype returns.index() == child.index();
        },
        .array_init, .struct_init => init: {
            const header = parent.child_first() orelse break :init false;
            break :init header.index() == child.index();
        },
        .builtin_call => zig_builtin_argument_is_type(context, &.{
            .call = parent,
            .child = child,
        }),
        .bang_equal_node, .equal_equal_node => zig_comparison_is_type(context, &.{
            .child = child,
            .parent = parent,
        }),
        .call => zig_call_argument_is_type_parameter(context, &.{
            .call = parent,
            .child = child,
        }),
        .@"return" => returned: {
            const function = context.view(parent.index()).ancestor_of(.function) orelse {
                break :returned false;
            };

            break :returned naming.zig_function_returns_optional_type(context, function);
        },
        else => false,
    };
}

fn zig_builtin_argument_is_type(
    context: *const Context,
    options: *const struct { call: ZigView, child: ZigView },
) bool {
    assert(options.call.kind() == .builtin_call);
    assert(options.child.index() > options.call.index());

    const builtin = options.call.token_first(.builtin) orelse return false;
    const name = context.front_text(builtin);
    var arguments = options.call.children();

    if (scan.word_in(&type_argument_zero_builtins, name)) {
        const first = arguments.next() orelse return false;
        return first.index() == options.child.index();
    }

    if (std.mem.eql(u8, name, vector_builtin)) {
        _ = arguments.next() orelse return false;

        const second = arguments.next() orelse return false;
        return second.index() == options.child.index();
    }

    return false;
}

fn zig_comparison_is_type(
    context: *const Context,
    options: *const struct { child: ZigView, parent: ZigView },
) bool {
    assert(options.parent.kind() == .equal_equal_node or
        options.parent.kind() == .bang_equal_node);
    assert(options.child.index() > options.parent.index());

    var children = options.parent.children();
    const left = children.next() orelse return false;
    const right = children.next() orelse return false;
    const other = if (left.index() == options.child.index()) right else left;

    return zig_is_explicit_type_operand(context, other);
}

fn zig_is_explicit_type_operand(context: *const Context, initial: ZigView) bool {
    assert(initial.span().end() <= context.source.len);
    assert(context.front.language == .zig);

    const node = naming.zig_unwrap_expression(initial);

    return switch (node.kind()) {
        .anyframe_type,
        .array_type,
        .container_decl,
        .error_set_decl,
        .error_union,
        .fn_proto,
        .merge_error_sets,
        .optional_type,
        .ptr_type,
        .tagged_union,
        => true,
        .identifier_node => identifier: {
            const text = node.text(context.source);
            if (support.is_primitive_type(context, text)) break :identifier true;
            break :identifier naming.zig_identifier_declared_as_type(context, node);
        },
        .builtin_call => builtin: {
            const name = node.token_first(.builtin) orelse break :builtin false;
            break :builtin scan.word_in(&zig_type_builtins, context.front_text(name));
        },
        else => false,
    };
}

fn zig_call_argument_is_type_parameter(
    context: *const Context,
    options: *const struct { call: ZigView, child: ZigView },
) bool {
    assert(options.call.kind() == .call);
    assert(options.child.index() > options.call.index());

    const argument_index = zig_call_argument_index(&.{
        .call = options.call,
        .child = options.child,
    }) orelse return false;

    const held = options.call.as_call() orelse return false;
    const callee = held.callee() orelse return false;

    if (callee.kind() == .identifier_node) {
        if (naming.zig_resolved_binding(context, callee.span())) |bound| {
            const binding = context.front.bindings().at(bound);

            if (binding.class == .function) {
                if (binding.node < context.front.node_count()) {
                    const function = context.view(binding.node).zig;
                    return zig_function_parameter_is_type(context, function, argument_index);
                }
            }
        }
    }

    if (argument_index != 0) return false;

    const named = held.name_token() orelse return false;
    const text = context.front_text(named);
    if (scan.word_in(&standard_type_argument_zero_functions, text)) return true;
    return naming.is_title_case(text);
}

fn zig_call_argument_index(options: *const struct { call: ZigView, child: ZigView }) ?u32 {
    assert(options.call.kind() == .call);
    assert(options.child.index() > options.call.index());

    const held = options.call.as_call() orelse return null;
    var arguments = held.arguments();
    var index: u32 = 0;

    for (0..arguments.remaining) |_| {
        const argument = arguments.next() orelse break;
        if (argument.index() == options.child.index()) return index;

        index += 1;
    }

    return null;
}

fn zig_function_parameter_is_type(context: *const Context, function: ZigView, target: u32) bool {
    assert(context.front.language == .zig);
    assert(function.span().end() <= context.source.len);
    assert(target <= context.tokens.len);

    const held = function.as_function() orelse return false;
    const prototype = held.prototype() orelse return false;
    const open_front = prototype.token_first(.paren_open) orelse return false;
    const open = context.lexer_index_at(context.front_token(open_front).offset) orelse return false;
    const close = context.pairs.partner_of(open) orelse return false;

    const range = zig_parameter_token_range(
        context,
        .{ .close = close, .open = open },
        target,
    ) orelse return false;

    var colon: ?u32 = null;
    var depth: u32 = 0;

    for (range.start..range.end) |position| {
        const index: u32 = @intCast(position);
        const token = context.tokens[index];

        if (token.opens_a_group_or_block()) {
            depth += 1;

            continue;
        }

        if (token.closes_a_group_or_block()) {
            depth -|= 1;

            continue;
        }

        if (depth > 0) continue;
        if (!token.is_punctuation(.colon)) continue;

        colon = index;

        break;
    }

    const type_start = if (colon) |at| at + 1 else range.start;
    if (type_start >= range.end) return false;
    return zig_tokens_spell_type(context, .{ .end = range.end, .start = type_start });
}

fn zig_tokens_spell_type(context: *const Context, range: Context.TokenRange) bool {
    assert(range.start <= range.end);
    assert(range.end <= context.tokens.len);

    var cursor = stream.significant_next(
        context.tokens,
        .{ .from = range.start, .until = range.end },
    ) orelse return false;

    if (std.mem.eql(u8, context.text(context.tokens[cursor]), "comptime")) {
        cursor = stream.significant_next(
            context.tokens,
            .{ .from = cursor + 1, .until = range.end },
        ) orelse return false;
    }

    const text = context.text(context.tokens[cursor]);

    if (std.mem.eql(u8, text, "type")) {
        return stream.significant_next(
            context.tokens,
            .{ .from = cursor + 1, .until = range.end },
        ) == null;
    }

    if (!std.mem.eql(u8, text, "?")) return false;

    const second = stream.significant_next(
        context.tokens,
        .{ .from = cursor + 1, .until = range.end },
    ) orelse return false;

    if (!std.mem.eql(u8, context.text(context.tokens[second]), "type")) return false;

    return stream.significant_next(
        context.tokens,
        .{ .from = second + 1, .until = range.end },
    ) == null;
}

fn zig_parameter_token_range(
    context: *const Context,
    bounds: struct { close: u32, open: u32 },
    target: u32,
) ?Context.TokenRange {
    assert(bounds.open < bounds.close);
    assert(bounds.close < context.tokens.len);
    assert(target <= context.tokens.len);

    var depth: u32 = 0;
    var current: u32 = 0;
    var start = bounds.open + 1;

    for (bounds.open + 1..bounds.close) |position| {
        const index: u32 = @intCast(position);
        const token = context.tokens[index];

        if (token.opens_a_group_or_block()) {
            depth += 1;

            continue;
        }

        if (token.closes_a_group_or_block()) {
            depth -|= 1;

            continue;
        }

        if (depth > 0) continue;
        if (!token.is_punctuation(.comma)) continue;
        if (current == target) return .{ .end = index, .start = start };

        current += 1;
        start = index + 1;
    }

    if (current != target) return null;
    if (start >= bounds.close) return null;
    return .{ .end = bounds.close, .start = start };
}

fn capitals_of(trimmed: []const u8) u32 {
    assert(trimmed.len > 0);

    if (!std.ascii.isUpper(trimmed[0])) return 0;

    var words = words_module.word_parts(trimmed);
    const first = words.next().?;
    const capitals = naming.acronym_length(first) orelse 1;

    assert(capitals >= 1);
    assert(capitals <= first.len);

    return capitals;
}

fn names_a_go_test(trimmed: []const u8) bool {
    assert(trimmed.len > 0);

    for (go_test_prefixes) |prefix| {
        if (std.mem.startsWith(u8, trimmed, prefix)) return true;
    }

    return false;
}

fn holds_a_lower_case_letter(text: []const u8) bool {
    assert(text.len <= std.math.maxInt(u32));

    var offset: u32 = 0;

    for (0..text.len) |_| {
        if (offset >= text.len) break;

        if (scylla.unicode.decode(text, offset)) |scalar| {
            if (naming.is_unicode_lower(scalar.value)) return true;

            offset += scalar.width;
        } else {
            offset += 1;
        }
    }

    return false;
}

fn holds_an_upper_case_letter(text: []const u8) bool {
    assert(text.len <= std.math.maxInt(u32));

    var offset: u32 = 0;

    for (0..text.len) |_| {
        if (offset >= text.len) break;

        if (scylla.unicode.decode(text, offset)) |scalar| {
            if (naming.is_unicode_upper(scalar.value)) return true;

            offset += scalar.width;
        } else {
            offset += 1;
        }
    }

    return false;
}

fn file_name_check(context: *const Context, sink: *Sink) void {
    const file = scylla.path.file_name(context.path);

    assert(file.len <= context.path.len);

    if (!file_name_offends(file)) return;

    sink.report_formatted(
        Span.empty,
        "the file name {s} carries uppercase letters or hyphens; name the file in snake_case",
        .{scan.utf8_or(&.{ .bytes = file, .fallback = "the file" })},
    );
}

fn file_name_offends(file: []const u8) bool {
    assert(std.mem.findScalar(u8, file, '/') == null);

    const stem_end = std.mem.findScalar(u8, file, '.') orelse file.len;
    const stem = file[0..stem_end];

    assert(stem.len <= file.len);
    assert(std.mem.findScalar(u8, stem, '.') == null);

    if (stem.len == 0) return false;
    if (naming.is_screaming(stem)) return false;
    if (holds_an_upper_case_letter(stem)) return true;
    return std.mem.findScalar(u8, stem, '-') != null;
}

fn screaming_snake_case_of(name: []const u8) ?Rendered {
    assert(name.len > 0);

    if (name.len > naming.name_bytes_max) return null;

    for (name) |byte| {
        if (byte >= 0x80) return null;
    }

    const trimmed = naming.trimmed_underscores(name);
    const leading: u32 = @intCast(std.mem.findNone(u8, name, "_") orelse name.len);
    const trailing: u32 = @intCast(name.len - trimmed.len - leading);
    var rendered: Rendered = .empty;

    for (0..leading) |_| rendered.append('_');

    var words = words_module.word_parts(trimmed);

    for (0..trimmed.len) |_| {
        const word = words.next() orelse break;

        if (rendered.length > leading) rendered.append('_');

        for (word) |byte| rendered.append(std.ascii.toUpper(byte));
    }

    for (0..trailing) |_| rendered.append('_');

    assert(rendered.length >= leading + trailing);
    assert(rendered.length <= naming.rendered_bytes_max);

    return rendered;
}

fn snake_case_of(name: []const u8, capitals: u32) ?Rendered {
    assert(capitals <= name.len);

    if (name.len > naming.name_bytes_max) return null;

    for (name) |byte| {
        if (byte >= 0x80) return null;
    }

    const trimmed = naming.trimmed_underscores(name);
    const leading: u32 = @intCast(std.mem.findNone(u8, name, "_") orelse name.len);
    const trailing: u32 = @intCast(name.len - trimmed.len - leading);
    var rendered: Rendered = .empty;

    for (0..leading) |_| rendered.append('_');

    var words = words_module.word_parts(trimmed);

    for (0..trimmed.len) |_| {
        const word = words.next() orelse break;

        word_write(&rendered, word, .{ .capitals = capitals, .leading = leading });
    }

    for (0..trailing) |_| rendered.append('_');

    assert(rendered.length >= leading + trailing);
    assert(rendered.length <= naming.rendered_bytes_max);

    return rendered;
}

fn word_write(
    rendered: *Rendered,
    word: []const u8,
    options: struct { capitals: u32, leading: u32 },
) void {
    assert(word.len > 0);
    assert(rendered.length >= options.leading);

    if (rendered.length > options.leading) rendered.append('_');

    for (word) |byte| {
        const opens = rendered.length < options.leading + options.capitals;

        rendered.append(if (opens) std.ascii.toUpper(byte) else std.ascii.toLower(byte));
    }

    assert(rendered.length > options.leading);
}

fn expect_count(language: scylla.Language, source: []const u8, expected: u32) !void {
    assert(languages.linted_set.contains(language));
    assert(source.len > 0);
    assert(expected <= testing.limits.diagnostic_count_max);

    var findings = try testing.analyze(@This(), language, source);
    defer findings.deinit();

    if (findings.count() != expected) findings.print();

    try std.testing.expectEqual(expected, findings.count());
}

test "a name a python stub declares is the runtime's spelling" {
    try testing.expect_stub_names(@This(), testing.stub_source, &.{"tagOrId"});

    var module = try testing.analyze(@This(), .python, testing.stub_source);
    defer module.deinit();

    if (module.count() != 5) module.print();

    try std.testing.expectEqual(@as(u32, 5), module.count());
}

test "a self named composite literal is not an alias" {
    const source = "package main\n\ntype heightSpec struct {\n\tindex int\n}\n\n" ++
        "func parse(index int) heightSpec {\n\theightSpec := heightSpec{index: index}\n" ++
        "\treturn heightSpec\n}\n";

    try expect_count(.go, source, 1);
}

test "a tuple pattern constructor declares nothing" {
    const source = "fn run(first: Option<u32>, second: Option<u32>) {\n" ++
        "    let (Some(held), Some(other)) = (first, second) else {\n        return;\n    };\n}\n";

    try testing.expect_quiet(@This(), .rust, source);
}

test "a go declaration group still declares its names" {
    try expect_count(.go, "package main\n\nvar (\n\tmaxRetries = 3\n\tminDelay = 1\n)\n", 2);
}

test "a raw pointer prefix declares nothing" {
    const source = "fn read(slice: &[u8]) -> &Held {\n" ++
        "    unsafe { &*(slice as *const [u8] as *const Held) }\n}\n";

    try testing.expect_quiet(@This(), .rust, source);
}

test "a mutable raw pointer prefix declares nothing" {
    const source = "fn write(slice: *mut Held) {\n    let held = slice as *mut Held;\n}\n";

    try testing.expect_quiet(@This(), .rust, source);
}

test "a constant declaration is still a declaration" {
    try expect_count(.rust, "const MaxRetries: u32 = 3;\n", 1);
}

test "a camel case name renames to snake case" {
    try testing.expect_fixed(
        @This(),
        .rust,
        &.{ .expected = "fn read_sector() {\n}\n", .source = "fn readSector() {\n}\n" },
        .unsafe,
    );
}

test "a rename keeps the leading underscore" {
    try testing.expect_fixed(
        @This(),
        .python,
        &.{ .expected = "def f():\n    _foo_bar = 1\n", .source = "def f():\n    _fooBar = 1\n" },
        .unsafe,
    );
}

test "a run of capitals splits before the next word" {
    const rendered = snake_case_of("HTTPSClient", 0) orelse return error.TestExpectedRename;

    try std.testing.expectEqualStrings("https_client", rendered.slice());
}

test "a name past the bound carries no rename" {
    const name: [naming.name_bytes_max + 1]u8 = @splat('A');

    try std.testing.expectEqual(null, snake_case_of(&name, 0));
}

test "a destructuring pattern declares no name" {
    try testing.expect_quiet(@This(), .rust, "fn f() {\n    let Input { input } = load();\n}\n");
}

test "a zig title case binding is a type" {
    const source = "const Self" ++ " = @This();\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "a go export peels its first character" {
    try expect_count(.go, "package main\n\nfunc ReadSector() {\n}\n", 1);
    try testing.expect_quiet(@This(), .go, "package main\n\nfunc Read_sector() {\n}\n");
}

fn expect_rendered(options: *const struct { expected: []const u8, name: []const u8 }) !void {
    assert(options.name.len > 0);
    assert(options.expected.len > 0);

    const rendered = snake_case_of(
        options.name,
        capitals_of(options.name),
    ) orelse return error.TestExpectedRename;

    try std.testing.expectEqualStrings(options.expected, rendered.slice());
}

test "a go export keeps its capital in the rename" {
    const source = "package main\n\nfunc ReadSector() {\n}\n";

    try expect_rendered(&.{ .expected = "Read_sector", .name = "ReadSector" });
    try testing.expect_fixed(@This(), .go, &.{ .expected = source, .source = source }, .unsafe);
    try testing.expect_quiet(@This(), .go, "package main\n\nfunc Read_sector() {\n}\n");
}

test "a go export keeps its leading acronym in capitals" {
    const source = "package main\n\ntype State struct {\n\tTLSUnique []byte\n}\n";
    const renamed = "package main\n\ntype State struct {\n\tTLS_unique []byte\n}\n";

    try expect_rendered(&.{ .expected = "TLS_unique", .name = "TLSUnique" });
    try testing.expect_fixed(@This(), .go, &.{ .expected = source, .source = source }, .unsafe);
    try testing.expect_quiet(@This(), .go, renamed);
    try testing.expect_quiet(@import("acronym_case.zig"), .go, renamed);
}

test "a go export keeps a versioned acronym whole" {
    const renamed = "package main\n\nfunc IPv4_address() {\n}\n";

    try expect_rendered(&.{ .expected = "IPv4_address", .name = "IPv4Address" });
    try testing.expect_quiet(@This(), .go, renamed);
    try testing.expect_quiet(@import("acronym_case.zig"), .go, renamed);
    try testing.expect_quiet(@This(), .go, "package main\n\nfunc IPv4() {\n}\n");
}

test "a rename reaches every use or is not offered" {
    const local = "fn f() {\n    let readSector = 1;\n    use(readSector);\n}\n";
    const renamed = "fn f() {\n    let read_sector = 1;\n    use(read_sector);\n}\n";
    const go_local = "package main\n\nfunc work() {\n\treadSector := 1\n\tuse(readSector)\n}\n";

    const taken = "fn f() {\n    let readSector = 1;\n    let read_sector = 2;\n" ++
        "    use(readSector, read_sector);\n}\n";

    try testing.expect_fixed(@This(), .rust, &.{ .expected = renamed, .source = local }, .unsafe);

    try testing.expect_fixed(
        @This(),
        .go,
        &.{
            .expected = "package main\n\nfunc work() {\n\tread_sector := 1\n" ++
                "\tuse(read_sector)\n}\n",
            .source = go_local,
        },
        .unsafe,
    );

    try testing.expect_fixed(@This(), .rust, &.{ .expected = taken, .source = taken }, .unsafe);
}

fn expect_renamed_everywhere(
    language: scylla.Language,
    options: *const struct { name: []const u8, rendered: []const u8, source: []const u8 },
) !void {
    assert(languages.linted_set.contains(language));
    assert(options.name.len > 0);
    assert(options.rendered.len > 0);

    const gpa = std.testing.allocator;

    const expected = try std.mem.replaceOwned(
        u8,
        gpa,
        options.source,
        options.name,
        options.rendered,
    );

    defer gpa.free(expected);

    try std.testing.expect(std.mem.count(u8, options.source, options.name) > 1);
    try std.testing.expectEqual(0, std.mem.count(u8, expected, options.name));

    try testing.expect_fixed(
        @This(),
        language,
        &.{ .expected = expected, .source = options.source },
        .unsafe,
    );
}

test "a rename reaches a use above the declaration" {
    const above = "pub fn eql(a: u32, b: u32) bool {\n    return eqlNoLock(a, b);\n}\n\n" ++
        "fn eqlNoLock(a: u32, b: u32) bool {\n    return a == b;\n}\n";

    const interleaved = "fn first() u32 {\n    return readSector();\n}\n\n" ++
        "fn readSector() u32 {\n    return 1;\n}\n\n" ++
        "pub fn last() u32 {\n    return readSector() + first();\n}\n";

    try expect_renamed_everywhere(.zig, &.{
        .name = "eqlNoLock",
        .rendered = "eql_no_lock",
        .source = above,
    });

    try expect_renamed_everywhere(.zig, &.{
        .name = "readSector",
        .rendered = "read_sector",
        .source = interleaved,
    });
}

test "a rename reaches the test that names the declaration" {
    const source = "fn detectShell() u32 {\n    return 1;\n}\n\n" ++
        "test detectShell {\n    _ = detectShell();\n}\n";

    try expect_renamed_everywhere(.zig, &.{
        .name = "detectShell",
        .rendered = "detect_shell",
        .source = source,
    });
}

test "a test name two declarations share carries no rename" {
    const source = "fn readSector() u32 {\n    return 1;\n}\n\n" ++
        "const Disk = struct {\n    fn readSector() u32 {\n        return 2;\n    }\n\n" ++
        "    test readSector {\n        _ = readSector();\n    }\n};\n";

    try expect_count(.zig, source, 2);
    try testing.expect_fixed(@This(), .zig, &.{ .expected = source, .source = source }, .unsafe);
}

test "a member of a tagged union carries no rename" {
    const source = "pub const Key = union(enum) {\n    one: u32,\n\n" ++
        "    fn eqlNoLock(a: Key, b: Key) bool {\n        return a.one == b.one;\n    }\n};\n\n" ++
        "pub fn compare(a: Key, b: Key) bool {\n    return a.eqlNoLock(b);\n}\n";

    try expect_count(.zig, source, 1);
    try testing.expect_fixed(@This(), .zig, &.{ .expected = source, .source = source }, .unsafe);
}

test "a digit run closes a word in the rename" {
    const versioned = "fn parseIPv4Address() {\n}\n";
    const encoded = "fn base64Encode() {\n}\n";

    try testing.expect_fixed(
        @This(),
        .rust,
        &.{ .expected = "fn parse_ipv4_address() {\n}\n", .source = versioned },
        .unsafe,
    );

    try testing.expect_fixed(
        @This(),
        .rust,
        &.{ .expected = "fn base64_encode() {\n}\n", .source = encoded },
        .unsafe,
    );
}

test "a camel case function is reported" {
    try expect_count(.rust, "fn readSector() {\n}\n", 1);
}

test "a screaming constant is quiet" {
    try testing.expect_quiet(@This(), .rust, "const SECTOR_BYTES_MAX: u32 = 4096;\n");
}

test "a snake case function is quiet" {
    try testing.expect_quiet(@This(), .rust, "fn read_sector() {\n}\n");
}

test "a javascript member is a name" {
    const source = "class A {\n    methodName() {}\n    get valueName() { return 1; }\n" ++
        "    static staticName = 1;\n    fieldName = 2;\n}\n" ++
        "const held = { keyName: 1, methodShort() {} };\n";

    try expect_count(.javascript, source, 6);
}

test "TIGER-1903 a quoted script member is quiet in each place a bare one reports" {
    const object = [_][2][]const u8{
        .{ "", ": 1" },
        .{ "", "() {}" },
        .{ "async ", "() {}" },
        .{ "*", "() {}" },
        .{ "get ", "() { return 1; }" },
        .{ "set ", "(value) {}" },
    };

    const class = [_][2][]const u8{
        .{ "", " = 1;" },
        .{ "", "() {}" },
        .{ "static ", " = 1;" },
        .{ "static ", "() {}" },
        .{ "async ", "() {}" },
        .{ "get ", "() { return 1; }" },
        .{ "set ", "(value) {}" },
    };

    inline for (object) |member| {
        try expect_quoted_quiet(&.{
            .after = member[1] ++ " };\n",
            .before = "const held = { " ++ member[0],
        });
    }

    inline for (class) |member| {
        try expect_quoted_quiet(&.{
            .after = member[1] ++ " }\n",
            .before = "class Held { " ++ member[0],
        });
    }
}

fn expect_quoted_quiet(
    comptime options: *const struct { after: []const u8, before: []const u8 },
) !void {
    comptime assert(options.after.len > 0);
    comptime assert(options.before.len > 0);

    const quoted = [_][]const u8{
        options.before ++ "\"lineCount\"" ++ options.after,
        options.before ++ "'lineCount'" ++ options.after,
        options.before ++ "[\"lineCount\"]" ++ options.after,
    };

    for ([_]scylla.Language{ .javascript, .typescript }) |language| {
        try expect_count(language, options.before ++ "lineCount" ++ options.after, 1);

        for (quoted) |source| try testing.expect_quiet(@This(), language, source);
    }
}

test "TIGER-1903 a quoted typescript member is quiet and its bare twin reports" {
    const bare = "abstract class Held {\n    loadRows(count: number): void;\n" ++
        "    loadRows(count: string): void;\n    loadRows(count: unknown): void {}\n" ++
        "    readonly pageSize: number = 1;\n    declare rowCount: number;\n" ++
        "    abstract lineCount: number;\n    abstract readRow(): void;\n}\n\n" ++
        "enum Status {\n    notFound = 404,\n}\n";

    const quoted = "abstract class Held {\n    \"loadRows\"(count: number): void;\n" ++
        "    \"loadRows\"(count: string): void;\n    \"loadRows\"(count: unknown): void {}\n" ++
        "    readonly \"pageSize\": number = 1;\n    declare \"rowCount\": number;\n" ++
        "    abstract \"lineCount\": number;\n    abstract \"readRow\"(): void;\n}\n\n" ++
        "enum Status {\n    \"notFound\" = 404,\n}\n";

    try expect_count(.typescript, bare, 6);
    try testing.expect_quiet(@This(), .typescript, quoted);
}

test "a hook a test framework calls by its spelling is dictated" {
    const python = "class Visitor:\n    def setUp(self):\n        self.ready = True\n\n" ++
        "    def setUpTestData(cls):\n        cls.ready = True\n\n" ++
        "    def visit_ImportFrom(self, node):\n        self.node = node\n\n" ++
        "    def assertChildNodes(self, node):\n        self.node = node\n";

    const javascript = "QUnit.module(\"admin\", {\n    beforeEach() {\n" ++
        "        setup();\n    },\n    afterBuild() {\n        setup();\n    },\n});\n";

    try expect_count(.python, python, 1);
    try expect_count(.javascript, javascript, 1);
}

test "a python attribute is a name" {
    const source = "class Held:\n    def __init__(self, value):\n        self.attrName = value\n";

    try expect_count(.python, source, 1);
}

test "a field is a variable name" {
    try expect_count(.go, "package main\n\ntype Held struct {\n\tMaxSize int\n}\n", 1);
}

test "a file name is snake case unless it screams" {
    try std.testing.expect(file_name_offends("VsrState.zig"));
    try std.testing.expect(file_name_offends("camelCase.py"));
    try std.testing.expect(file_name_offends("my-module.js"));
    try std.testing.expect(!file_name_offends("vsr_state.zig"));
    try std.testing.expect(!file_name_offends("__init__.py"));
    try std.testing.expect(!file_name_offends("TS032.fire.rs"));
    try std.testing.expect(!file_name_offends(""));
}

fn expect_unfixed(language: scylla.Language, source: []const u8, expected: u32) !void {
    assert(languages.linted_set.contains(language));
    assert(source.len > 0);
    assert(expected > 0);

    try expect_count(language, source, expected);

    try testing.expect_fixed(
        @This(),
        language,
        &.{ .expected = source, .source = source },
        .unsafe,
    );
}

test "a zig quoted identifier is judged by the name inside the quotes" {
    const title = "const @\"Self\" = u32;\n";
    const value = "const @\"HttpId\": u32 = 0;\n";
    const camel = "const @\"fooBar\": u32 = 0;\n\nfn read() u32 {\n    return @\"fooBar\";\n}\n";

    try testing.expect_quiet(@This(), .zig, title);
    try expect_unfixed(.zig, value, 1);
    try expect_unfixed(.zig, camel, 1);
}

test "a capture whose unbraced body assigns is still a name" {
    const branch = "fn branch(opt: ?u32, out: *u32) void {\n" ++
        "    if (opt) |someVal| out.* = someVal;\n}\n";

    const loop = "fn loop(total: *usize) void {\n    for (0..3) |someVal| total.* = someVal;\n}\n";

    const otherwise = "fn otherwise(opt: anyerror!u32, out: *u32) void {\n" ++
        "    if (opt) |value| {\n        out.* = value;\n" ++
        "    } else |otherVal| out.* = @intFromError(otherVal);\n}\n";

    try testing.expect_anchors(@This(), .zig, branch, &.{.{ 2, 15 }});
    try testing.expect_anchors(@This(), .zig, loop, &.{.{ 2, 17 }});
    try testing.expect_anchors(@This(), .zig, otherwise, &.{.{ 4, 13 }});
}

test "an extern declaration keeps the name the linker binds" {
    const zig = "extern fn sqrtMaxF(x: f64) f64;\n" ++
        "pub extern \"c\" fn readSector(value: u32) u32;\n" ++
        "extern \"c\" threadlocal var errNo: c_int;\n" ++
        "extern fn write(byteCount: usize) usize;\n";

    const rust = "extern \"C\" {\n    fn readSector(byteCount: u32) -> u32;\n}\n";
    const exported = "export fn readSector() void {}\n";

    try testing.expect_anchors(@This(), .zig, zig, &.{.{ 4, 17 }});
    try testing.expect_anchors(@This(), .rust, rust, &.{.{ 2, 19 }});
    try expect_unfixed(.zig, exported, 1);
}

test "a parameter of a function type renames at its name alone" {
    const zig = "const Handler = *const fn (byteCount: usize) void;\n\n" ++
        "const Table = struct {\n    handler: *const fn (eventCount: u32) void,\n};\n\n" ++
        "extern fn register(callback: *const fn (userData: ?*anyopaque) " ++
        "callconv(.c) void) void;\n";

    const zig_renamed = "const Handler = *const fn (byte_count: usize) void;\n\n" ++
        "const Table = struct {\n    handler: *const fn (event_count: u32) void,\n};\n\n" ++
        "extern fn register(callback: *const fn (user_data: ?*anyopaque) " ++
        "callconv(.c) void) void;\n";

    const bare = "pub type Callback = fn(eventCount: u32) -> u32;\n\n" ++
        "pub struct Table {\n    pub handler: fn(lineCount: u32) -> u32,\n}\n";

    const bare_renamed = "pub type Callback = fn(event_count: u32) -> u32;\n\n" ++
        "pub struct Table {\n    pub handler: fn(line_count: u32) -> u32,\n}\n";

    const quoted = "const Handler = *const fn (@\"fooBar\": u32) void;\n";

    try testing.expect_anchors(@This(), .zig, zig, &.{ .{ 1, 28 }, .{ 4, 25 }, .{ 7, 41 } });
    try testing.expect_fixed(@This(), .zig, &.{ .expected = zig_renamed, .source = zig }, .unsafe);
    try testing.expect_anchors(@This(), .rust, bare, &.{ .{ 1, 24 }, .{ 4, 21 } });

    try testing.expect_fixed(
        @This(),
        .rust,
        &.{ .expected = bare_renamed, .source = bare },
        .unsafe,
    );

    try expect_unfixed(.zig, quoted, 1);
}

test "a parameter of a typescript signature renames at its name alone" {
    const source = "type Callback = (eventCount: number) => number;\n\n" ++
        "interface Store {\n    load(keyName: number): number;\n" ++
        "    (lineCount: number): number;\n    new (itemCount: number): Store;\n}\n\n" ++
        "declare function measure(byteCount: number, ...restValues: number[]): number;\n\n" ++
        "abstract class Base {\n    abstract read(pageCount?: number): number;\n}\n\n" ++
        "type Builder = new (nodeCount: number) => Base;\n\n" ++
        "type Handler = (this: Store, slot_count: number) => void;\n";

    const renamed = "type Callback = (event_count: number) => number;\n\n" ++
        "interface Store {\n    load(key_name: number): number;\n" ++
        "    (line_count: number): number;\n    new (item_count: number): Store;\n}\n\n" ++
        "declare function measure(byte_count: number, ...rest_values: number[]): number;\n\n" ++
        "abstract class Base {\n    abstract read(page_count?: number): number;\n}\n\n" ++
        "type Builder = new (node_count: number) => Base;\n\n" ++
        "type Handler = (this: Store, slot_count: number) => void;\n";

    try testing.expect_anchors(@This(), .typescript, source, &.{
        .{ 1, 18 },
        .{ 4, 10 },
        .{ 5, 6 },
        .{ 6, 10 },
        .{ 9, 26 },
        .{ 9, 48 },
        .{ 12, 19 },
        .{ 15, 21 },
    });

    try testing.expect_fixed(
        @This(),
        .typescript,
        &.{ .expected = renamed, .source = source },
        .unsafe,
    );
}

test "a typescript signature that spells a parameter again carries no rename" {
    const source = "type Guard = (fooValue: unknown) => fooValue is string;\n\n" ++
        "type Check = (fooValue: unknown) => asserts fooValue is string;\n\n" ++
        "type Query = (fooValue: number, other: typeof fooValue) => void;\n\n" ++
        "type Pair = (fooBar: number, foo_bar: number) => void;\n";

    try testing.expect_anchors(@This(), .typescript, source, &.{
        .{ 1, 15 },
        .{ 3, 15 },
        .{ 5, 15 },
        .{ 7, 14 },
    });

    try expect_unfixed(.typescript, source, 4);
}

test "a shorthand property or pattern renames to the long form" {
    const source = "interface Options {\n    eventCount: number;\n    pageSize?: number;\n}\n\n" ++
        "export function made(lineCount: number): { lineCount: number } {\n" ++
        "    return { lineCount };\n}\n\n" ++
        "export function picked({ eventCount, pageSize = 10 }: Options): number {\n" ++
        "    return eventCount + pageSize;\n}\n\n" ++
        "export function counted(options: Options) {\n" ++
        "    const { eventCount: itemCount } = options;\n    let { pageSize } = options;\n" ++
        "    ({ pageSize } = options);\n    return { itemCount, pageSize };\n}\n";

    const renamed = "interface Options {\n    eventCount: number;\n    pageSize?: number;\n}\n\n" ++
        "export function made(line_count: number): { lineCount: number } {\n" ++
        "    return { lineCount: line_count };\n}\n\n" ++
        "export function picked({ eventCount: event_count, pageSize: page_size = 10 }: " ++
        "Options): number {\n    return event_count + page_size;\n}\n\n" ++
        "export function counted(options: Options) {\n" ++
        "    const { eventCount: item_count } = options;\n" ++
        "    let { pageSize: page_size } = options;\n    ({ pageSize: page_size } = options);\n" ++
        "    return { itemCount: item_count, pageSize: page_size };\n}\n";

    const script = "export function made(lineCount) {\n    return { lineCount };\n}\n\n" ++
        "export function picked({ eventCount, pageSize = 10 }) {\n" ++
        "    return eventCount + pageSize;\n}\n";

    const script_renamed = "export function made(line_count) {\n" ++
        "    return { lineCount: line_count };\n}\n\n" ++
        "export function picked({ eventCount: event_count, pageSize: page_size = 10 }) {\n" ++
        "    return event_count + page_size;\n}\n";

    try testing.expect_anchors(@This(), .typescript, source, &.{
        .{ 6, 22 },
        .{ 10, 26 },
        .{ 10, 38 },
        .{ 15, 25 },
        .{ 16, 11 },
    });

    try testing.expect_fixed(
        @This(),
        .typescript,
        &.{ .expected = renamed, .source = source },
        .unsafe,
    );

    try testing.expect_fixed(
        @This(),
        .javascript,
        &.{ .expected = script_renamed, .source = script },
        .unsafe,
    );
}

test "a rust struct field shorthand renames to the long form" {
    const shorthand = "pub struct Options {\n    pub lineCount: u32,\n    pub pageSize: u32,\n" ++
        "}\n\npub fn made(lineCount: u32) -> Options {\n    let pageSize = lineCount + 1;\n" ++
        "    Options { #[cfg(all())] lineCount, pageSize }\n}\n\n" ++
        "pub fn picked(options: Options) -> u32 {\n" ++
        "    let Options { lineCount, mut pageSize } = options;\n    pageSize += 1;\n" ++
        "    lineCount + pageSize\n}\n\npub fn matched(options: &mut Options) -> u32 {\n" ++
        "    match *options {\n        Options { ref mut lineCount, .. } => {\n" ++
        "            *lineCount += 1;\n            *lineCount\n        }\n    }\n}\n";

    const renamed = "pub struct Options {\n    pub lineCount: u32,\n    pub pageSize: u32,\n}\n" ++
        "\npub fn made(line_count: u32) -> Options {\n    let page_size = line_count + 1;\n" ++
        "    Options { #[cfg(all())] lineCount: line_count, pageSize: page_size }\n}\n\n" ++
        "pub fn picked(options: Options) -> u32 {\n" ++
        "    let Options { lineCount: line_count, pageSize: mut page_size } = options;\n" ++
        "    page_size += 1;\n    line_count + page_size\n}\n\n" ++
        "pub fn matched(options: &mut Options) -> u32 {\n    match *options {\n" ++
        "        Options { lineCount: ref mut line_count, .. } => {\n" ++
        "            *line_count += 1;\n            *line_count\n        }\n    }\n}\n";

    try testing.expect_fixed(
        @This(),
        .rust,
        &.{ .expected = renamed, .source = shorthand },
        .unsafe,
    );
}

test "a rust name a macro spells carries no rename" {
    const invoked = "pub fn printed(lineCount: u32) -> String {\n" ++
        "    format!(\"{}\", lineCount)\n}\n\npub fn captured(pageSize: u32) -> String {\n" ++
        "    format!(\"{pageSize:>4}\")\n}\n\n" ++
        "pub fn padded(itemCount: usize) -> String {\n    format!(\"{:>itemCount$}\", 1)\n}\n\n" ++
        "pub fn named(nodeCount: u32) -> String {\n    format!(\"{}\", nodeCount)\n}\n\n" ++
        "pub fn elsewhere(nodeCount: u32) -> u32 {\n    nodeCount + 1\n}\n";

    const invoked_renamed = "pub fn printed(lineCount: u32) -> String {\n" ++
        "    format!(\"{}\", lineCount)\n}\n\npub fn captured(pageSize: u32) -> String {\n" ++
        "    format!(\"{pageSize:>4}\")\n}\n\npub fn padded(itemCount: usize) -> String {\n" ++
        "    format!(\"{:>itemCount$}\", 1)\n}\n\npub fn named(nodeCount: u32) -> String {\n" ++
        "    format!(\"{}\", nodeCount)\n}\n\npub fn elsewhere(node_count: u32) -> u32 {\n" ++
        "    node_count + 1\n}\n";

    try expect_count(.rust, invoked, 5);

    try testing.expect_fixed(
        @This(),
        .rust,
        &.{ .expected = invoked_renamed, .source = invoked },
        .unsafe,
    );
}

test "a name its scope reads by string carries no rename" {
    const scope = "def formatted(flag):\n    lineCount = 1\n    if flag:\n" ++
        "        return \"{lineCount}\".format(**locals())\n    return str(lineCount)\n\n\n" ++
        "def substituted():\n    pageSize = 2\n    return \"%(pageSize)s\" % vars()\n\n\n" ++
        "def evaluated():\n    itemCount = 3\n    return eval(\"itemCount + 1\")\n\n\n" ++
        "def unrelated(args, model):\n    nodeCount = len(vars(args))\n    model.eval()\n" ++
        "    return nodeCount\n";

    const scope_renamed = "def formatted(flag):\n    lineCount = 1\n    if flag:\n" ++
        "        return \"{lineCount}\".format(**locals())\n    return str(lineCount)\n\n\n" ++
        "def substituted():\n    pageSize = 2\n    return \"%(pageSize)s\" % vars()\n\n\n" ++
        "def evaluated():\n    itemCount = 3\n    return eval(\"itemCount + 1\")\n\n\n" ++
        "def unrelated(args, model):\n    node_count = len(vars(args))\n    model.eval()\n" ++
        "    return node_count\n";

    const script = "export function evaluated(lineCount) {\n" ++
        "    return eval(\"lineCount + 1\");\n}\n\n" ++
        "export function unrelated(pageSize, model) {\n    model.eval();\n    return pageSize;\n" ++
        "}\n";

    const script_renamed = "export function evaluated(lineCount) {\n" ++
        "    return eval(\"lineCount + 1\");\n}\n\n" ++
        "export function unrelated(page_size, model) {\n    model.eval();\n" ++
        "    return page_size;\n}\n";

    try expect_count(.python, scope, 4);
    try expect_count(.javascript, script, 2);

    try testing.expect_fixed(
        @This(),
        .python,
        &.{ .expected = scope_renamed, .source = scope },
        .unsafe,
    );

    try testing.expect_fixed(
        @This(),
        .javascript,
        &.{ .expected = script_renamed, .source = script },
        .unsafe,
    );
}

test "a go literal key renames where it reads the binding and withholds where it may be a field" {
    const keyed = "package p\n\nimport \"net/url\"\n\ntype labels map[string]int\n\n" ++
        "type options struct {\n\tlineCount int\n\tpageSize  int\n}\n\n" ++
        "func made(lineCount int, pageSize int) options {\n" ++
        "\t_ = map[int]int{lineCount: pageSize}\n" ++
        "\treturn options{lineCount: lineCount, pageSize: pageSize}\n}\n\n" ++
        "func queried(paramName string) url.Values {\n\t_ = labels{paramName: 1}\n" ++
        "\treturn url.Values{paramName: {\"v\"}}\n}\n\n" ++
        "func unknown(itemCount int) settings {\n\treturn settings{itemCount: itemCount}\n}\n";

    const keyed_renamed = "package p\n\nimport \"net/url\"\n\ntype labels map[string]int\n\n" ++
        "type options struct {\n\tlineCount int\n\tpageSize  int\n}\n\n" ++
        "func made(line_count int, page_size int) options {\n" ++
        "\t_ = map[int]int{line_count: page_size}\n" ++
        "\treturn options{lineCount: line_count, pageSize: page_size}\n}\n\n" ++
        "func queried(param_name string) url.Values {\n\t_ = labels{param_name: 1}\n" ++
        "\treturn url.Values{param_name: {\"v\"}}\n}\n\n" ++
        "func unknown(itemCount int) settings {\n\treturn settings{itemCount: itemCount}\n}\n";

    try expect_count(.go, keyed, 6);

    try testing.expect_fixed(
        @This(),
        .go,
        &.{ .expected = keyed_renamed, .source = keyed },
        .unsafe,
    );
}

test "an odin literal element renames and a key that may name a field withholds" {
    const literal = "#+feature dynamic-literals\npackage p\n\nLabels :: map[string]int\n\n" ++
        "Point :: struct {\n\tx: int,\n\ty: int,\n}\n\nmade :: proc() -> int {\n" ++
        "\tlineCount := 1\n\tpageKey := \"a\"\n" ++
        "\tpair := [2]int{lineCount, lineCount}\n" ++
        "\tpoint := Point{lineCount, lineCount}\n" ++
        "\tlabels := Labels{pageKey = lineCount}\n\tdefer delete(labels)\n" ++
        "\treturn pair[0] + point.x + labels[pageKey]\n}\n\n" ++
        "unknown :: proc() -> Settings {\n\titemCount := 1\n" ++
        "\treturn Settings{itemCount = itemCount}\n}\n\nOptions :: struct {\n" ++
        "\tpageSize: int,\n}\n\nconfigured :: proc() -> Options {\n\tpageSize := 1\n" ++
        "\treturn Options{pageSize = pageSize}\n}\n";

    const literal_renamed = "#+feature dynamic-literals\npackage p\n\n" ++
        "Labels :: map[string]int\n\n" ++
        "Point :: struct {\n\tx: int,\n\ty: int,\n}\n\nmade :: proc() -> int {\n" ++
        "\tline_count := 1\n\tpage_key := \"a\"\n" ++
        "\tpair := [2]int{line_count, line_count}\n" ++
        "\tpoint := Point{line_count, line_count}\n" ++
        "\tlabels := Labels{page_key = line_count}\n\tdefer delete(labels)\n" ++
        "\treturn pair[0] + point.x + labels[page_key]\n}\n\n" ++
        "unknown :: proc() -> Settings {\n\titemCount := 1\n" ++
        "\treturn Settings{itemCount = itemCount}\n}\n\nOptions :: struct {\n" ++
        "\tpageSize: int,\n}\n\nconfigured :: proc() -> Options {\n\tpage_size := 1\n" ++
        "\treturn Options{pageSize = page_size}\n}\n";

    try expect_count(.odin, literal, 5);

    try testing.expect_fixed(
        @This(),
        .odin,
        &.{ .expected = literal_renamed, .source = literal },
        .unsafe,
    );
}

test "a container name spelled behind member access carries no rename" {
    const member = "const Self" ++ " = @This();\n\n" ++
        "fn fooBar(a: u32) u32 {\n    return a;\n}\n\n" ++
        "pub fn run(a: u32) u32 {\n" ++
        "    return Self.fooBar(a) + @This().fooBar(a) + fooBar(a);\n}\n";

    const method = "const Cache = @This();\n\nvalue: u32,\n\n" ++
        "fn appendPrefixedPath(cache: *const Cache) u32 {\n    return cache.value;\n}\n\n" ++
        "pub fn run(cache: *const Cache) u32 {\n    return cache.appendPrefixedPath();\n}\n";

    const reflected = "const Self" ++ " = @This();\n\n" ++
        "fn fooBar() u32 {\n    return 1;\n}\n\n" ++
        "pub fn run() u32 {\n    return @field(Self, \"fooBar\")();\n}\n";

    const rust = "fn readSector() -> u32 {\n    1\n}\n\nmod inner {\n" ++
        "    pub fn run() -> u32 {\n        super::readSector()\n    }\n}\n";

    try expect_unfixed(.zig, member, 1);
    try expect_unfixed(.zig, method, 1);
    try expect_unfixed(.zig, reflected, 1);
    try expect_unfixed(.rust, rust, 1);
}

test "a hook is dictated only where its framework calls it" {
    const model = "from django.db import models\n\nmaxDiff = 5\nlongMessage = True\n\n\n" ++
        "def setUpModule():\n    pass\n\n\nclass Order(models.Model):\n" ++
        "    startTest = models.BooleanField(default=False)\n\n" ++
        "    def setUp(self):\n        pass\n\n    def addSuccess(self, test):\n        pass\n\n" ++
        "    def runTest(self):\n        pass\n\n" ++
        "    def visit_ImportFrom(self, node):\n        pass\n\n" ++
        "    def visit_orderItem(self, node):\n        pass\n";

    const framework = "import ast\nimport unittest\n\n\ndef setUpModule():\n    pass\n\n\n" ++
        "class Base(unittest.TestCase):\n    maxDiff = None\n\n" ++
        "    def setUp(self):\n        pass\n\n\nclass Derived(Base):\n" ++
        "    def tearDown(self):\n        pass\n\n\nclass Result(unittest.TextTestResult):\n" ++
        "    def addSuccess(self, test):\n        pass\n\n\nclass Finder(ast.NodeVisitor):\n" ++
        "    def visit_ImportFrom(self, node):\n        pass\n\n" ++
        "    def helperName(self):\n        pass\n";

    const defining = "class TestResult(object):\n    def startTest(self, test):\n" ++
        "        pass\n\n\nclass Helper(object):\n    def startTest(self, test):\n        pass\n";

    try expect_count(.python, model, 9);
    try testing.expect_anchors(@This(), .python, framework, &.{.{ 30, 9 }});
    try testing.expect_anchors(@This(), .python, defining, &.{.{ 7, 9 }});
}

test "a python store under nonlocal or global reports its name once at the declaration" {
    const enclosed = "def outer():\n    sharedName = 1\n\n    def inner():\n" ++
        "        nonlocal sharedName\n        sharedName += 1\n        return sharedName\n\n" ++
        "    return inner()\n";

    const module = "sharedName = 1\n\n\ndef bump():\n    global sharedName\n    sharedName += 1\n";

    const unbound = "def first():\n    global sharedName\n    sharedName = 1\n\n\n" ++
        "def second():\n    global sharedName\n    sharedName = 2\n";

    try testing.expect_anchors(@This(), .python, enclosed, &.{.{ 2, 5 }});
    try testing.expect_anchors(@This(), .python, module, &.{.{ 1, 1 }});
    try testing.expect_anchors(@This(), .python, unbound, &.{.{ 3, 5 }});
}

test "a python rename that a caller or the output spells is not offered" {
    const keyword = "def do_thing(paramOne, *, kwOnly=1):\n    return paramOne + kwOnly\n\n\n" ++
        "do_thing(paramOne=1, kwOnly=2)\n";

    const outer = "def outer():\n    sharedName = 1\n\n    def inner():\n" ++
        "        nonlocal sharedName\n        return sharedName\n\n    return inner()\n";

    const rebound = "def outer():\n    sharedName = 1\n\n    def inner():\n" ++
        "        nonlocal sharedName\n        sharedName += 1\n        return sharedName\n\n" ++
        "    return inner()\n";

    const documented = "def fstr():\n    someVal = 1\n    return f\"{someVal} {someVal=}\"\n";
    const compared = "def fstr():\n    someVal = 1\n    return f\"{someVal == 1 = !r:>8}\"\n";
    const nested = "def fstr():\n    someVal = 1\n    return f\"{f'{someVal}' = }\"\n";

    try expect_unfixed(.python, keyword, 2);
    try expect_unfixed(.python, outer, 1);

    try testing.expect_fixed(
        @This(),
        .python,
        &.{ .expected = rebound, .source = rebound },
        .unsafe,
    );

    try expect_unfixed(.python, documented, 1);
    try expect_unfixed(.python, compared, 1);
    try expect_unfixed(.python, nested, 1);
}

test "a python name no caller and no output spells still renames" {
    try testing.expect_fixed(
        @This(),
        .python,
        &.{
            .expected = "def do_thing(param_one, /):\n    return param_one\n",
            .source = "def do_thing(paramOne, /):\n    return paramOne\n",
        },
        .unsafe,
    );

    try testing.expect_fixed(
        @This(),
        .python,
        &.{
            .expected = "def do_thing(*rest_args, **kw_args):\n    return rest_args, kw_args\n",
            .source = "def do_thing(*restArgs, **kwArgs):\n    return restArgs, kwArgs\n",
        },
        .unsafe,
    );

    try testing.expect_fixed(
        @This(),
        .python,
        &.{
            .expected = "def fstr():\n    some_val = 1\n" ++
                "    return f\"{some_val!r} {some_val == 1}\"\n",
            .source = "def fstr():\n    someVal = 1\n    return f\"{someVal!r} {someVal == 1}\"\n",
        },
        .unsafe,
    );

    try testing.expect_fixed(
        @This(),
        .python,
        &.{
            .expected = "def fstr():\n    some_val = 4\n    return f\"{3:{some_val}}\"\n",
            .source = "def fstr():\n    someVal = 4\n    return f\"{3:{someVal}}\"\n",
        },
        .unsafe,
    );
}

test "a rename reaches every binding of the variable in its scope" {
    const source = "def decorate(decorated_class, decorator_func):\n" ++
        "    fooBar = decorated_class.__dict__.get('fooBar')\n    if fooBar is None:\n" ++
        "        fooBar = decorator_func\n" ++
        "    else:\n        fooBar = fooBar.__func__\n" ++
        "    fooBar = classmethod(decorator_func(fooBar))\n" ++
        "    decorated_class.fooBar = fooBar\n    return decorated_class\n";

    const renamed = "def decorate(decorated_class, decorator_func):\n" ++
        "    foo_bar = decorated_class.__dict__.get('fooBar')\n    if foo_bar is None:\n" ++
        "        foo_bar = decorator_func\n" ++
        "    else:\n        foo_bar = foo_bar.__func__\n" ++
        "    foo_bar = classmethod(decorator_func(foo_bar))\n" ++
        "    decorated_class.fooBar = foo_bar\n    return decorated_class\n";

    const shadowed = "fn f() -> u32 {\n    let readSector = 1;\n" ++
        "    let readSector = readSector + 1;\n    readSector\n}\n";

    try testing.expect_fixed(
        @This(),
        .python,
        &.{ .expected = renamed, .source = source },
        .unsafe,
    );

    try testing.expect_fixed(
        @This(),
        .rust,
        &.{
            .expected = "fn f() -> u32 {\n    let read_sector = 1;\n" ++
                "    let read_sector = read_sector + 1;\n    read_sector\n}\n",
            .source = shadowed,
        },
        .unsafe,
    );
}

test "a rename is withheld when one binding of the variable keeps its spelling" {
    const keyword = "def bump(fooBar, flag):\n    if flag:\n        fooBar = fooBar + 1\n\n" ++
        "    return fooBar\n";

    try expect_unfixed(.python, keyword, 1);

    try testing.expect_fixed(
        @This(),
        .python,
        &.{
            .expected = "def bump(foo_bar, flag, /):\n    if flag:\n" ++
                "        foo_bar = foo_bar + 1\n\n    return foo_bar\n",
            .source = "def bump(fooBar, flag, /):\n    if flag:\n" ++
                "        fooBar = fooBar + 1\n\n    return fooBar\n",
        },
        .unsafe,
    );
}

test "a python unittest mixin hook is dictated when mixed in or calling super" {
    const mixed = "import unittest\n\n\nclass RequestMixin:\n    def setUp(self):\n" ++
        "        self.ready = True\n\n    def tearDown(self):\n        self.ready = False\n\n\n" ++
        "class CaseTests(RequestMixin, unittest.TestCase):\n    pass\n";

    const super_call = "class RequestMixin:\n    def setUp(self):\n        super().setUp()\n" ++
        "\n    def helperName(self):\n        super().helperName()\n";

    try testing.expect_quiet(@This(), .python, mixed);
    try testing.expect_anchors(@This(), .python, super_call, &.{.{ 5, 9 }});
}

test "python http qt logging sax and unittest base class hooks are dictated" {
    const dictated = "from http.server import BaseHTTPRequestHandler\n" ++
        "import logging\nimport unittest\nfrom xml.sax.handler import ContentHandler\n\n\n" ++
        "class Handler(BaseHTTPRequestHandler):\n    def do_GET(self):\n        pass\n\n\n" ++
        "class Format(logging.Formatter):\n    def formatTime(self, record, datefmt=None):\n" ++
        "        return \"\"\n\n\nclass Reader(ContentHandler):\n" ++
        "    def startElement(self, name, attrs):\n        pass\n\n\n" ++
        "class Panel(QWidget):\n    def closeEvent(self, event):\n        pass\n\n\n" ++
        "class Case(unittest.TestCase):\n    failureException = AssertionError\n\n" ++
        "    def shortDescription(self):\n        return None\n";

    const chosen = "class Plain:\n    def do_GET(self):\n        pass\n\n" ++
        "    def closeEvent(self, event):\n        pass\n\n" ++
        "    def formatTime(self, record):\n        return \"\"\n";

    try testing.expect_quiet(@This(), .python, dictated);
    try expect_count(.python, chosen, 3);
}

test "TIGER-859 a write through global to an imported name reports without a fix" {
    const reset = "from os import sep as maxHttpBuf\nfrom os import path as held\n\n\n" ++
        "def reset():\n    global maxHttpBuf\n    maxHttpBuf = 2\n\n\ndef bump():\n" ++
        "    global held\n    held += 1\n";

    const loop = "from os import sep as maxBuf\n\n\ndef walk(rows):\n    global maxBuf\n" ++
        "    for maxBuf in rows:\n        pass\n\n\ndef outer():\n" ++
        "    from os import sep as minBuf\n\n    def inner():\n" ++
        "        nonlocal minBuf\n        minBuf = 2\n        return minBuf\n\n" ++
        "    return inner\n";

    const bound = "from os import sep as maxBuf\n\nmaxBuf = 1\n\n\ndef reset():\n" ++
        "    global maxBuf\n    maxBuf = 2\n";

    try testing.expect_anchors(@This(), .python, reset, &.{.{ 7, 5 }});
    try expect_unfixed(.python, reset, 1);
    try testing.expect_anchors(@This(), .python, loop, &.{ .{ 6, 9 }, .{ 15, 9 } });
    try testing.expect_anchors(@This(), .python, bound, &.{.{ 3, 1 }});
}

test "TIGER-486 a standard library subclass of a listed base dictates the same names" {
    const source = "from xml.sax.saxutils import XMLFilterBase, XMLGenerator\n" ++
        "from xmlrpc.server import SimpleXMLRPCRequestHandler\n\n\n" ++
        "class Handler(SimpleXMLRPCRequestHandler):\n    def do_GET(self):\n" ++
        "        pass\n\n\nclass Writer(XMLGenerator):\n    def endDocument(self):\n" ++
        "        pass\n\n    def startCDATA(self):\n        pass\n\n\n" ++
        "class Filter(XMLFilterBase):\n    def startElement(self, name, attrs):\n" ++
        "        pass\n";

    try testing.expect_quiet(@This(), .python, source);
}

test "TIGER-868 TIGER-870 TIGER-871 an alias of any class names a type whatever its case" {
    const aliases = "import array\nimport ast as ast3\nimport fractions\n" ++
        "from datetime import date, datetime\nfrom decimal import Decimal\n" ++
        "from typing import TypeAliasType\n\n\nclass Order:\n    pass\n\n\n" ++
        "Max_alias = Order\nMax_decimal = Decimal\nMax_fraction = fractions.Fraction\n" ++
        "Generic_alias = TypeAliasType(\"Generic_alias\", list[int])\n" ++
        "Generic_typed = Generic_alias[int]\nNumbered = enumerate[str]\nZipped = zip\n" ++
        "When = datetime | None\nStamp = date | str\nAstNode = ast3.expr | ast3.stmt\n" ++
        "Row = array.array\n";

    try testing.expect_quiet(@This(), .python, aliases);
}

test "TIGER-859 a deletion of an imported name binds nothing" {
    const source = "from os import sep as maxHttpBuf\n\ndel maxHttpBuf\n";
    const grouped = "import cProfile\nimport ast\n\ndel (ast, cProfile)\n";
    const written = "from os import sep as maxHttpBuf\n\ndel maxHttpBuf\nmaxHttpBuf = 1\n";

    try testing.expect_quiet(@This(), .python, source);
    try testing.expect_quiet(@This(), .python, grouped);
    try testing.expect_anchors(@This(), .python, written, &.{.{ 4, 1 }});
}

test "TIGER-907 a generic class subscripted by a variable names a class" {
    const source = "from pydantic import RootModel\n\n\ndef run(root_type):\n" ++
        "    Model = RootModel[root_type]\n    return Model\n";

    try testing.expect_quiet(@This(), .python, source);
}

test "TIGER-907 a value read by a subscript names no type" {
    const values = "import enum\nimport re\nfrom datetime import datetime\n\n\n" ++
        "class Color(enum.Enum):\n    RED = 1\n\n\nMax_value = 3\n" ++
        "Msg = Color[\"RED\"]\nImg = Images[1:3]\nFirst = Items[0]\n" ++
        "Now = datetime.now()\nFlags = re.A | re.M\nMade = Order()\n";

    try testing.expect_anchors(
        @This(),
        .python,
        values,
        &.{
            .{ 10, 1 },
            .{ 11, 1 },
            .{ 12, 1 },
            .{ 13, 1 },
            .{ 14, 1 },
            .{ 15, 1 },
            .{ 16, 1 },
        },
    );
}

test "zig stdlib dictated names are exempt while locals with the same name report" {
    const dictated = "pub fn wWinMain() void {}\npub const std_options_FilePermissions = 0;\n\n" ++
        "pub const debug = struct {\n    pub fn handleSegfault() void {}\n};\n\n" ++
        "const Order = struct {\n    pub fn jsonStringify(order: Order) void {\n" ++
        "        _ = order;\n    }\n\n    pub fn jsonParse() Order {\n" ++
        "        return .{};\n    }\n\n    pub fn jsonParseFromValue() Order {\n" ++
        "        return .{};\n    }\n};\n";

    const local = "fn run() void {\n    const jsonStringify: u32 = 1;\n    _ = jsonStringify;\n}\n";

    try testing.expect_quiet(@This(), .zig, dictated);
    try expect_count(.zig, local, 1);
}

test "a name mixing uppercase letters and underscores is not title case" {
    const python = "D_loss = 3\nMax_size = 3\nGPU_backend = \"cuda\"\n\n\n" ++
        "class Trainer:\n    def __init__(self, data):\n        self.X_train = data\n";

    const zig = "const Max_size: u32 = 3;\n";

    try expect_count(.python, python, 4);
    try expect_count(.zig, zig, 1);
}

test "zig and python value declarations in title case report while type declarations pass" {
    const zig_reported = "fn GetOrder() u32 {\n    return 1;\n}\n\n" ++
        "fn run(Row: u32) u32 {\n    var Total: u32 = Row;\n    Total += 1;\n" ++
        "    return Total;\n}\n\nconst Box = struct {\n    Width: u32,\n};\n\n" ++
        "const State = enum {\n    Idle,\n};\n";

    const zig_quiet = "const Self" ++ " = @This();\nconst Err = error{ MaxLength };\n\n" ++
        "fn MaxWidthType(comptime T: type) type {\n    return struct { value: T };\n}\n\n" ++
        "const MaxWidth = MaxWidthType(u32);\n";

    const python_reported = "MaxCount = 3\n\n\ndef GetOrder():\n    return MaxCount\n";
    const python_quiet = "from typing import TypeVar\n\nT = TypeVar(\"T\")\n" ++
        "Pair = tuple[int, int]\n";

    try expect_count(.zig, zig_reported, 5);
    try testing.expect_quiet(@This(), .zig, zig_quiet);
    try expect_count(.python, python_reported, 2);
    try testing.expect_quiet(@This(), .python, python_quiet);
}

test "zig screaming names report while rust screaming constants pass" {
    const zig = "const BUF_SIZE: u32 = 4096;\nconst State = enum { BUF_FULL };\n" ++
        "const Box = struct { WIDTH_MAX: u32 };\n\nfn READ_ALL() void {}\n";

    try expect_count(.zig, zig, 4);
    try testing.expect_quiet(@This(), .rust, "const BUF_SIZE: u32 = 4096;\n");
}

test "a zig enum parsed with stringToEnum keeps the wire casing" {
    const source = "const Kind = enum {\n    GET,\n    POST,\n\n" ++
        "    fn parse(text: []const u8) ?Kind {\n" ++
        "        return std.meta.stringToEnum(@This(), text);\n    }\n};\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "zig extern struct and extern union fields keep their header spelling" {
    const quiet = "const Vtbl = extern struct {\n" ++
        "    QueryInterface: *const fn (*anyopaque) callconv(.winapi) i32,\n" ++
        "    wParam: usize,\n    Data1: u32,\n};\n\n" ++
        "const Value = extern union {\n    decVal: u64,\n    FloatVal: f64,\n};\n";

    const parameter_reports = "const Vtbl = extern struct {\n" ++
        "    CopyTo: *const fn (pcbWritten: ?*u64) callconv(.winapi) i32,\n};\n";

    const plain = "const Box = struct {\n    Width: u32,\n    wParam: usize,\n};\n";

    try testing.expect_quiet(@This(), .zig, quiet);
    try testing.expect_anchors(@This(), .zig, parameter_reports, &.{.{ 2, 24 }});
    try expect_count(.zig, plain, 2);
}

test "zig extern builtin and string named declarations keep their symbol spelling" {
    const quiet = "pub const PyObject_Free = @extern(\n" ++
        "    *const fn (?*anyopaque) callconv(.c) void,\n" ++
        "    .{ .name = \"PyObject_Free\" },\n);\n\n" ++
        "pub const _PyArg_Parse_SizeT = @extern(\n" ++
        "    *const fn () callconv(.c) void,\n" ++
        "    .{ .name = \"_PyArg_Parse_SizeT\" },\n);\n\n" ++
        "pub const PyErr_SetExcInfo = declare(\n" ++
        "    *const fn () void,\n    \"PyErr_SetExcInfo\",\n);\n";

    const renamed = "const errFormat = @extern(*const Fn, .{ .name = \"PyErr_Format\" });\n" ++
        "const bufFormat = @extern(*const Fn, .{ .name = prefix ++ \"_Format\" });\n";

    const reported = "const Tag = \"const Tag = u32;\";\nconst myConst = \"other\";\n";

    try testing.expect_quiet(@This(), .zig, quiet);
    try expect_count(.zig, reported, 2);
    try testing.expect_anchors(@This(), .zig, renamed, &.{.{ 1, 7 }});
}

test "zig header mirror constants enum tags and packed flags stay quiet while locals report" {
    const header = "pub const WM_KEYDOWN: u32 = 0x0100;\n" ++
        "pub const Message = enum(u32) {\n    WM_CREATE = 0x0001,\n" ++
        "    WM_DESTROY = 0x0002,\n};\n\n" ++
        "pub const Flags = packed struct(u32) {\n    EXTENDED: u1 = 0,\n    _: u31 = 0,\n};\n\n" ++
        "pub extern \"user32\" fn DefWindowProcW(msg: u32) callconv(.winapi) isize;\n" ++
        "pub extern \"user32\" fn GetMessageTime() callconv(.winapi) i32;\n\n" ++
        "fn runHelper(badParam: u32) u32 {\n    const LOCAL_MAX: u32 = badParam;\n" ++
        "    return LOCAL_MAX;\n}\n";

    const c_enum = "pub const Status = enum(c_int) {\n    OK = 0,\n    ERR_FAIL = 1,\n};\n";

    const ordinary = "const MAX_SIZE: u32 = 10;\nconst DEFAULT_TIMEOUT = 30;\n" ++
        "const Status = enum(u32) {\n    BUF_FULL = 1,\n    Idle = 2,\n};\n" ++
        "const Flags = packed struct(u32) {\n    WIDTH_MAX: u1 = 0,\n    _: u31 = 0,\n};\n";

    try testing.expect_anchors(@This(), .zig, header, &.{ .{ 15, 4 }, .{ 15, 14 }, .{ 16, 11 } });
    try testing.expect_quiet(@This(), .zig, c_enum);
    try expect_count(.zig, ordinary, 5);
}

test "zig optional type annotations pass for fields parameters locals and functions" {
    const quiet = "const Signature = struct {\n    Errors: ?type = null,\n" ++
        "    Self: ?type,\n};\n\n" ++
        "const Handler = *const fn (comptime Held: ?type) ?type;\n\n" ++
        "fn Pick(comptime Held: ?type) ?type {\n    const Result: ?type = Held;\n" ++
        "    return Result;\n}\n";

    const reported = "const Box = struct {\n    Width: ?u32 = null,\n};\n\n" ++
        "fn run(Row: ?u32) ?u32 {\n    const Total: ?u32 = Row;\n    return Total;\n}\n";

    try testing.expect_quiet(@This(), .zig, quiet);
    try expect_count(.zig, reported, 3);
}

test "zig captures holding a type from their header pass while value captures report" {
    const quiet = "fn inspect(comptime Held: ?type, comptime T: type) void {\n" ++
        "    inline for (.{ u8, u16 }) |Kind| {\n        _ = Kind;\n    }\n\n" ++
        "    inline for ([_]type{ u8, u16 }) |Item| {\n        _ = Item;\n    }\n\n" ++
        "    if (Held) |Kind| {\n        _ = Kind;\n    }\n\n" ++
        "    const info = @typeInfo(T).@\"enum\";\n\n" ++
        "    if (info.tag_type) |EnumTag| {\n        _ = EnumTag;\n    }\n\n" ++
        "    const fields = @typeInfo(T).@\"struct\";\n\n" ++
        "    inline for (fields.field_names, fields.field_types) |name, Field| {\n" ++
        "        _ = name;\n        _ = Field;\n    }\n}\n";

    const reported = "fn check(opt: ?u32, res: anyerror!u32) void {\n" ++
        "    inline for (.{ 1, 2 }) |Bad| {\n        _ = Bad;\n    }\n\n" ++
        "    if (opt) |BadVal| {\n        _ = BadVal;\n    }\n\n" ++
        "    if (res) |ok| {\n        _ = ok;\n    } else |BadErr| {\n" ++
        "        _ = BadErr;\n    }\n}\n";

    try testing.expect_quiet(@This(), .zig, quiet);
    try expect_count(.zig, reported, 3);
}

test "zig captures and constants used in type position pass while value uses report" {
    const quiet = "const FD = linux.fd_t;\n\nfn close(fd: FD) void {\n    _ = fd;\n}\n\n" ++
        "fn check(items: anytype) void {\n" ++
        "    if (get_kind()) |Kind| {\n        const zero = @as(Kind, 0);\n" ++
        "        _ = zero;\n    }\n\n" ++
        "    if (get_kind()) |Kind| {\n        _ = @sizeOf(Kind);\n    }\n\n" ++
        "    if (get_kind()) |Kind| {\n        _ = @alignOf(Kind);\n    }\n\n" ++
        "    if (get_kind()) |Kind| {\n        _ = @typeInfo(Kind);\n    }\n\n" ++
        "    if (get_kind()) |Kind| {\n        _ = @typeName(Kind);\n    }\n\n" ++
        "    if (get_kind()) |Kind| {\n        const value: Kind = undefined;\n" ++
        "        _ = value;\n    }\n\n" ++
        "    if (get_kind()) |Kind| {\n        const slice: []const Kind = &.{};\n" ++
        "        _ = slice;\n    }\n\n" ++
        "    if (get_kind()) |Kind| {\n        const opt: ?Kind = null;\n" ++
        "        _ = opt;\n    }\n\n" ++
        "    if (get_kind()) |Kind| {\n        const ptr: *const Kind = undefined;\n" ++
        "        _ = ptr;\n    }\n\n" ++
        "    if (get_kind()) |Kind| {\n        _ = Kind.init();\n    }\n\n" ++
        "    if (get_kind()) |Kind| {\n        _ = Kind{};\n    }\n\n" ++
        "    if (get_kind()) |Kind| {\n        const inner: Kind.Inner = undefined;\n" ++
        "        _ = inner;\n    }\n\n" ++
        "    if (get_kind()) |Kind| {\n        _ = enum(Kind) { a };\n    }\n\n" ++
        "    inline for (items) |Kind| {\n        if (Kind == void) continue;\n    }\n}\n";

    const reported = "const BadValue = 1;\nconst Flags = enum(u32) { a = BadValue };\n\n" ++
        "fn check(info: anytype) void {\n" ++
        "    if (get_val()) |BadVal| {\n        const x = @as(u32, BadVal);\n" ++
        "        _ = x;\n    }\n\n" ++
        "    if (get_val()) |BadLen| {\n        const buf: [BadLen]u8 = undefined;\n" ++
        "        _ = buf;\n    }\n\n" ++
        "    inline for (info.fields) |Field| {\n        const val: Field.type = undefined;\n" ++
        "        _ = val;\n    }\n}\n";

    try testing.expect_quiet(@This(), .zig, quiet);
    try expect_count(.zig, reported, 4);
}

test "zig constants bound to type projections and conditional types pass" {
    const quiet = "fn project(comptime wide: bool, comptime kind: Kind, " ++
        "comptime T: type) void {\n" ++
        "    const Tree = @typeInfo(@TypeOf(node.tree)).pointer.child;\n" ++
        "    const Child = @typeInfo(T).optional.child;\n" ++
        "    const Elem = @typeInfo(T).array.child;\n" ++
        "    const Lane = @typeInfo(T).vector.child;\n" ++
        "    const MaybeRet = @typeInfo(T).@\"fn\".return_type;\n" ++
        "    const Return = @typeInfo(T).@\"fn\".return_type orelse {\n" ++
        "        @compileError(\"missing\");\n    };\n" ++
        "    const Tag = @typeInfo(T).@\"enum\".tag_type;\n" ++
        "    const UnionTag = @typeInfo(T).@\"union\".tag_type;\n" ++
        "    const Payload = @typeInfo(T).error_union.payload;\n" ++
        "    const ErrorSet = @typeInfo(T).error_union.error_set;\n" ++
        "    const Int = if (wide) u64 else u32;\n" ++
        "    const Choice = switch (kind) { .a => u8, .b => u16 };\n" ++
        "    const Platform = if (wide) Fake else Native;\n" ++
        "    _ = .{ Tree, Child, Elem, Lane, MaybeRet, Return, Tag, UnionTag, Payload, " ++
        "ErrorSet, Int, Choice, Platform };\n}\n";

    const reported = "fn values(wide: bool, kind: Kind) void {\n" ++
        "    const BadIf = if (wide) 64 else 32;\n" ++
        "    const BadSwitch = switch (kind) { .a => 1, .b => 2 };\n" ++
        "    const BadChild = node.child;\n" ++
        "    _ = .{ BadIf, BadSwitch, BadChild };\n}\n";

    try testing.expect_quiet(@This(), .zig, quiet);
    try expect_count(.zig, reported, 3);
}

test "python typing names imported under an alias exempt type declarations" {
    const quiet = "from __future__ import annotations\n" ++
        "from collections import namedtuple as _namedtuple\n" ++
        "from enum import Enum as _Enum, Flag as _Flag, IntEnum as _IntEnum\n" ++
        "from enum import IntFlag as _IntFlag, StrEnum as _StrEnum\n" ++
        "from typing import NamedTuple as _NamedTuple, NewType as _NewType\n" ++
        "from typing import ParamSpec as _ParamSpec, TypeAlias as _TypeAlias\n" ++
        "from typing import TypeAliasType as _TypeAliasType, TypeVar as _TypeVar\n" ++
        "from typing import TypeVarTuple as _TypeVarTuple, TypedDict as _TypedDict\n" ++
        "from typing_extensions import TypeAlias as _ExtAlias, TypeVar as _ExtVar\n" ++
        "import collections as c\nimport enum as e\nimport typing as t\n" ++
        "import typing_extensions as te\n\n" ++
        "Row: _TypeAlias = tuple[int, str]\nExtRow: _ExtAlias = tuple[int, str]\n" ++
        "ModRow: t.TypeAlias = tuple[int, str]\nTeRow: te.TypeAlias = tuple[int, str]\n" ++
        "MyType = _TypeVar(\"MyType\")\nExtType = _ExtVar(\"ExtType\")\n" ++
        "ModType = t.TypeVar(\"ModType\")\nPoint = _NamedTuple(\"Point\", [(\"x\", int)])\n" ++
        "Entry = _namedtuple(\"Entry\", [\"name\"])\n" ++
        "ModEntry = c.namedtuple(\"ModEntry\", [\"x\"])\n" ++
        "UserId = _NewType(\"UserId\", int)\nPayload = _TypedDict(\"Payload\", {\"x\": int})\n" ++
        "Color = _Enum(\"Color\", [\"RED\"])\nModColor = e.Enum(\"ModColor\", [\"RED\"])\n" ++
        "Code = _IntEnum(\"Code\", [\"OK\"])\nMode = _StrEnum(\"Mode\", [\"FAST\"])\n" ++
        "Perms = _Flag(\"Perms\", [\"READ\"])\nBits = _IntFlag(\"Bits\", [\"READ\"])\n" ++
        "Params = _ParamSpec(\"Params\")\nShape = _TypeVarTuple(\"Shape\")\n" ++
        "Alias = _TypeAliasType(\"Alias\", int)\n";

    const non_typing = "from myapp import Thing as _TypeAlias, Other as _TypeVar\n" ++
        "from myapp import TypeAlias as _LocalAlias, Enum as _LocalEnum\n" ++
        "from .typing import TypeAlias as _RelAlias\nimport myapp as m\n\n" ++
        "Row: _TypeAlias = \"tuple[int, str]\"\nOtherRow: _LocalAlias = \"tuple[int, str]\"\n" ++
        "RelRow: _RelAlias = \"tuple[int, str]\"\nModRow: m.TypeAlias = \"tuple[int, str]\"\n" ++
        "MyType = _TypeVar(\"MyType\")\nColor = _LocalEnum(\"Color\", [\"RED\"])\n";

    try testing.expect_quiet(@This(), .python, quiet);
    try expect_count(.python, non_typing, 6);
}

test "python class factory calls and imported class aliases pass while value bindings report" {
    const quiet = "import builtins\nimport shop\nimport shop.models\n" ++
        "from django.apps import apps\n" ++
        "from django.contrib.auth import get_user_model\n" ++
        "from django.contrib.auth import get_user_model as fetch_user_model\n" ++
        "from django.forms import formset_factory, inlineformset_factory\n" ++
        "from django.forms import modelform_factory, modelformset_factory\n" ++
        "from shop import Order, models\n" ++
        "from sqlalchemy.orm import declarative_base\n\n" ++
        "User = get_user_model()\n" ++
        "AuthUser = fetch_user_model()\n" ++
        "Account = User\n" ++
        "ShopOrder = apps.get_model(\"shop\", \"Order\")\n" ++
        "LineFormSet = inlineformset_factory(Order, Line)\n" ++
        "OrderFormSet = modelformset_factory(Order)\n" ++
        "OrderForm = modelform_factory(Order)\n" ++
        "SimpleFormSet = formset_factory(OrderForm)\n" ++
        "Base = declarative_base()\n" ++
        "AutoBase = automap_base()\n" ++
        "DynamicModel = create_model(\"DynamicModel\")\n" ++
        "DataRow = make_dataclass(\"DataRow\", [\"name\"])\n" ++
        "Held = type(\"Held\", (), {})\n" ++
        "Built = builtins.type(\"Built\", (), {})\n" ++
        "RuntimeClass = type(value)\n" ++
        "Adapter = shop.Order\n" ++
        "DeepAdapter = shop.models.Order\n" ++
        "ModelAdapter = models.Order\n" ++
        "DirectAdapter = Order\n\n\n" ++
        "class Outer:\n    class Inner:\n        pass\n\n\n" ++
        "Nested = Outer.Inner\n\n\n" ++
        "def forwards(apps_arg, schema_editor):\n" ++
        "    MigratedOrder = apps_arg.get_model(\"shop\", \"Order\")\n" ++
        "    return MigratedOrder\n";

    const reported = "import shop\n\n" ++
        "D_loss = 3\n" ++
        "User_Model = get_user_model()\n" ++
        "userModel = get_user_model()\n" ++
        "Instance = shop.Order()\n" ++
        "Lower = shop.order\n" ++
        "Const = shop.MAX_SIZE\n" ++
        "Acronym = shop.HTTP\n" ++
        "EmptyType = type()\n" ++
        "BadMethod = obj.type(\"Bad\", (), {})\n" ++
        "MaxCount = 3\n" ++
        "OtherCount = MaxCount\n\n\n" ++
        "def read(row):\n" ++
        "    Total = row.MaxCount\n" ++
        "    return Total\n";

    try testing.expect_quiet(@This(), .python, quiet);
    try expect_count(.python, reported, 12);
}

fn analyze_python_at_path(
    options: *const struct { path: []const u8, source: []const u8 },
    imports: *Imports,
) !u32 {
    assert(options.source.len > 0);
    assert(options.path.len > 0);

    var fixture: testing.Fixture = undefined;

    try fixture.init(.python, options.source);
    defer fixture.deinit();

    fixture.context.imports = imports;
    fixture.context.path = options.path;

    var diagnostics: scylla.Diagnostics = try .init(std.testing.allocator, .{
        .related_count_max = testing.limits.diagnostic_count_max,
        .row_count_max = testing.limits.diagnostic_count_max,
        .text_bytes_max = testing.limits.diagnostic_bytes_max,
    });

    defer diagnostics.deinit(std.testing.allocator);

    var sink = Sink.init(&.{
        .applicability = null,
        .code = rule.code,
        .diagnostics = &diagnostics,
        .file = scylla.FileID.of(0),
        .fixable = true,
        .fixes = &fixture.harness.fixes,
        .lines = &fixture.harness.lines,
        .rule_index = 0,
        .severity = rule.severity,
        .suppressions = &fixture.harness.suppressions,
    });

    run(&fixture.context, &sink);

    return diagnostics.count();
}

test "django test hooks follow imported base classes on disk" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{ .iterate = false });
    defer temporary.cleanup();

    try temporary.dir.createDirPath(io, "tests");

    try temporary.dir.writeFile(io, .{
        .data = "from django.test import SimpleTestCase, TestCase\n\n\n" ++
            "class WidgetTest(SimpleTestCase):\n    pass\n\n\n" ++
            "class IntegrationTests(TestCase):\n    pass\n\n\n" ++
            "class PlainBase(object):\n    pass\n\n\n" ++
            "Suite = TestCase\nMore: type = Suite  # both names hold it\nPlain = PlainBase\n",
        .sub_path = "tests/base.py",
    });

    const test_path = try std.Io.Dir.path.join(gpa, &.{
        std.testing.TmpDir.parent_dir_path,
        &temporary.sub_path,
        "tests",
        "test_widget.py",
    });

    defer gpa.free(test_path);

    var imports: Imports = undefined;

    try imports.init(gpa, io, &Imports.test_capacity);
    defer imports.deinit(gpa);

    const imported_quiet = "from .base import IntegrationTests, WidgetTest\n\n\n" ++
        "class ImportedBase(WidgetTest):\n    def setUp(self):\n        pass\n\n\n" ++
        "class Two(IntegrationTests):\n    def setUpTestData(cls):\n        pass\n";

    const imported_plain = "from .base import PlainBase\n\n\n" ++
        "class PlainChild(PlainBase):\n    def setUp(self):\n        pass\n";

    const imported_alias = "from .base import More, Suite\n\n\n" ++
        "class First(Suite):\n    def setUp(self):\n        pass\n\n\n" ++
        "class Second(More):\n    def setUp(self):\n        pass\n";

    const imported_plain_alias = "from .base import Plain\n\n\n" ++
        "class PlainChild(Plain):\n    def setUp(self):\n        pass\n";

    try std.testing.expectEqual(
        @as(u32, 0),
        try analyze_python_at_path(&.{ .path = test_path, .source = imported_quiet }, &imports),
    );

    try std.testing.expectEqual(
        @as(u32, 1),
        try analyze_python_at_path(&.{ .path = test_path, .source = imported_plain }, &imports),
    );

    try std.testing.expectEqual(
        @as(u32, 0),
        try analyze_python_at_path(&.{ .path = test_path, .source = imported_alias }, &imports),
    );

    const plain_alias = try analyze_python_at_path(
        &.{ .path = test_path, .source = imported_plain_alias },
        &imports,
    );

    try std.testing.expectEqual(@as(u32, 1), plain_alias);
}

test "python deferred and quoted annotations withhold the rename fix" {
    const future = "from __future__ import annotations\n\n\ndef build(factory):\n" ++
        "    class Node:\n        parent: Helper\n    Helper, Other = factory()\n" ++
        "    return Node.__annotations__\n";

    const quoted = "def build(factory):\n    class Node:\n        parent: \"Helper\"\n" ++
        "    Helper, Other = factory()\n    return Node.__annotations__\n";

    const future_fixed = "from __future__ import annotations\n\n\ndef build(factory):\n" ++
        "    class Node:\n        parent: Helper\n    Helper, other = factory()\n" ++
        "    return Node.__annotations__\n";

    const quoted_fixed = "def build(factory):\n    class Node:\n        parent: \"Helper\"\n" ++
        "    Helper, other = factory()\n    return Node.__annotations__\n";

    const future_single = "from __future__ import annotations\n\n\ndef build(factory):\n" ++
        "    class Node:\n        parent: Helper\n    Helper = factory()\n" ++
        "    return Node.__annotations__\n";

    const quoted_single = "def build(factory):\n    class Node:\n        parent: \"Helper\"\n" ++
        "    Helper = factory()\n    return Node.__annotations__\n";

    const unrelated_source = "from __future__ import annotations\n\n\ndef build(x: int):\n" ++
        "    fooBar = x + 1\n    return fooBar\n";

    const unrelated_fixed = "from __future__ import annotations\n\n\ndef build(x: int):\n" ++
        "    foo_bar = x + 1\n    return foo_bar\n";

    try expect_unfixed(.python, future_single, 1);
    try expect_unfixed(.python, quoted_single, 1);

    try testing.expect_fixed(
        @This(),
        .python,
        &.{ .expected = future_fixed, .source = future },
        .unsafe,
    );

    try testing.expect_fixed(
        @This(),
        .python,
        &.{ .expected = quoted_fixed, .source = quoted },
        .unsafe,
    );

    try testing.expect_fixed(
        @This(),
        .python,
        &.{ .expected = unrelated_fixed, .source = unrelated_source },
        .unsafe,
    );
}

test "TIGER-1885 a python annotation that spells a name withholds its rename fix" {
    const spelled = [_][]const u8{
        "    held: \"list[badName\" = items\n",
        "    held: \"list[badName\"\n",
        "    held.size: \"list[badName\" = items\n",
        "    held[0]: \"list[badName\" = items\n",
        "    held: \"\"\"list[\n    badName\"\"\" = items\n",
        "    class Held:\n        size: \"list[badName\"\n",
        "    def inner(held: \"list[badName\"):\n        return held\n",
        "    def inner() -> \"list[badName\":\n        return items\n",
    };

    inline for (spelled) |statement| {
        try expect_unfixed(
            .python,
            "def run(items):\n    badName = make(items)\n" ++
                statement ++ "    return badName\n",
            1,
        );
    }

    try expect_unfixed(
        .python,
        "def run(items):\n    badName: \"list[badName\" = items\n" ++
            "    return badName\n",
        1,
    );

    const outside = "\n\ndef read(items):\n    held: \"list[badName\" = items\n    return held\n";
    const longer = "    held: \"list[badNames\" = items\n    return badName, held\n";

    try testing.expect_fixed(
        @This(),
        .python,
        &.{
            .expected = "def run(items):\n    bad_name = make(items)\n    return bad_name\n" ++
                outside,
            .source = "def run(items):\n    badName = make(items)\n    return badName\n" ++ outside,
        },
        .unsafe,
    );

    try testing.expect_fixed(
        @This(),
        .python,
        &.{
            .expected = "def run(items):\n    bad_name = make(items)\n" ++
                "    held: \"list[badNames\" = items\n    return bad_name, held\n",
            .source = "def run(items):\n    badName = make(items)\n" ++ longer,
        },
        .unsafe,
    );
}

test "python import before assignment class self assignment except clause and class sibling" {
    const import_first = "def run():\n    from os import sep as maxHttpBuf\n" ++
        "    maxHttpBuf = 2\n    return maxHttpBuf\n";

    const module_import = "try:\n    from ujson import loads as JsonLoads\n" ++
        "except ImportError:\n    JsonLoads = None\n";

    const class_attribute = "def HttpGet():\n    return 1\n\n\nclass Holder:\n" ++
        "    HttpGet = HttpGet\n    getValue = getValue\n";

    const except_source = "def run(work):\n    try:\n        work()\n" ++
        "    except ValueError as errorUrl:\n        return errorUrl\n" ++
        "    except* ValueError as groupUrl:\n        return groupUrl\n";

    const except_fixed = "def run(work):\n    try:\n        work()\n" ++
        "    except ValueError as error_url:\n        return error_url\n" ++
        "    except* ValueError as group_url:\n        return group_url\n";

    const class_sibling = "def build(factory):\n    Node = factory()\n    class Node:\n" ++
        "        pass\n    return Node.__name__\n";

    const def_sibling = "def build(factory):\n    Step = factory()\n    def Step():\n" ++
        "        return 1\n    return Step.__name__\n";

    try expect_unfixed(.python, import_first, 1);
    try expect_count(.python, module_import, 1);
    try expect_count(.python, class_attribute, 3);

    try testing.expect_fixed(
        @This(),
        .python,
        &.{ .expected = except_fixed, .source = except_source },
        .unsafe,
    );

    try expect_unfixed(.python, class_sibling, 1);
    try expect_unfixed(.python, def_sibling, 1);
}

test "python self attributes type parameters type aliases generic aliases and annotations" {
    const quiet = "from collections import defaultdict, namedtuple\n" ++
        "from typing import Any, ClassVar, Optional, TypeAlias, TypeVar\n" ++
        "from uuid import UUID\nfrom .process import ProcessPoolExecutor as pe\n" ++
        "from sqlalchemy.util import immutabledict\nfrom mypyc import _DataflowGenAndKill\n" ++
        "from shop import Order\n\n\n" ++
        "class _Private:\n    pass\n\n\n" ++
        "class Local:\n    pass\n\n\n" ++
        "AliasType: TypeAlias = \"int | str\"\n" ++
        "Error = ValueError\nErr = Exception\nPublic = _Private\n" ++
        "AliasOfAlias = AliasType\nExecutor = pe\n" ++
        "Deps = defaultdict[str, int]\nMethods = classmethod[Any]\nUid = UUID | str\n" ++
        "Immutable = immutabledict[str, Any]\nGenAndKill = _DataflowGenAndKill[None]\n" ++
        "D_loss = TypeVar(\"D_loss\")\nT_co = TypeVar(\"T_co\", covariant=True)\n" ++
        "Max_alias: TypeAlias = int\nMax_size = int\n" ++
        "Typed: type[Local] = create_model(\"Typed\")\n" ++
        "TypedLocal: type[Local] = Local\nTypedPlain: Any = Local\n" ++
        "TypedAlias: type[Order] = params.File\n\n\n" ++
        "class Box:\n    Kind: ClassVar[type[Any]] = Local\n" ++
        "    Conn: type[Local] | None = Local\n\n" ++
        "    def bind(self, util):\n        self.installLazy = util.installLazy\n" ++
        "        self.Kind = type(3)\n        self.Alias = Order\n" ++
        "        self.Point = namedtuple(\"Point\", \"x y\")\n" ++
        "        self.Listed = list[int]\n        self.T = TypeVar(\"T\")\n\n" ++
        "    @classmethod\n    def load(cls, util):\n        cls.loadJson = util.loadJson\n\n\n" ++
        "def build(\n    Model: type[Local],\n    Other: type,\n    Third: \"type[int]\",\n" ++
        "    Response: type[Local] | None,\n    Opt: Optional[type[Local]],\n):\n" ++
        "    if (httpClient := obj.httpClient) is not None:\n        return httpClient\n" ++
        "    return (Model, Other, Third, Response, Opt)\n";

    const reported = "def bad(Model: Local, Other: type[Local] | str):\n" ++
        "    return (Model, Other)\n";

    try testing.expect_quiet(@This(), .python, quiet);
    try expect_count(.python, reported, 2);
}

test "zig extern struct does not make the whole file a header mirror" {
    const source = "pub const MAX_BUF: u32 = 8;\n\n" ++
        "const Thing = extern struct {\n    cbSize: u32,\n};\n\n" ++
        "test \"layout\" {\n    const T10 = extern struct { content: [10]u8 };\n" ++
        "    _ = T10;\n}\n";

    try testing.expect_anchors(@This(), .zig, source, &.{.{ 1, 11 }});
}

test "python non-ascii uppercase letters report without broken ascii renames" {
    const reported = "def check():\n    Ärger = 1\n    wertÄnderung = 2\n" ++
        "    größeWert = 3\n    WERT_ä = 4\n" ++
        "    return (Ärger, wertÄnderung, größeWert, WERT_ä)\n";

    const quiet = "def check():\n    größe = 1\n    über = 2\n    ÄRGER = 3\n" ++
        "    return (größe, über, ÄRGER)\n";

    try expect_unfixed(.python, reported, 4);
    try testing.expect_quiet(@This(), .python, quiet);
    try std.testing.expect(file_name_offends("Ärger.py"));
    try std.testing.expect(!file_name_offends("über.py"));
}

test "TIGER-1458 rust const and static items follow screaming snake case" {
    const source = "const maxCount: u32 = 2;\nstatic FooBar: u32 = 3;\n" ++
        "const min_delay: u32 = 4;\nconst OK_LIMIT: u32 = 5;\n\n" ++
        "fn read() -> u32 {\n    maxCount + FooBar + min_delay + OK_LIMIT\n}\n";

    const expected = "const MAX_COUNT: u32 = 2;\nstatic FOO_BAR: u32 = 3;\n" ++
        "const MIN_DELAY: u32 = 4;\nconst OK_LIMIT: u32 = 5;\n\n" ++
        "fn read() -> u32 {\n    MAX_COUNT + FOO_BAR + MIN_DELAY + OK_LIMIT\n}\n";

    const lower_const = "const foo_bar: u32 = 4;\n\nfn read() -> u32 {\n    foo_bar\n}\n";
    const upper_const = "const FOO_BAR: u32 = 4;\n\nfn read() -> u32 {\n    FOO_BAR\n}\n";
    const pub_static = "pub static FooBar: u32 = 3;\n";

    try expect_count(.rust, source, 3);
    try testing.expect_fixed(
        @This(),
        .rust,
        &.{ .expected = expected, .source = source },
        .unsafe,
    );
    try testing.expect_fixed(
        @This(),
        .rust,
        &.{ .expected = upper_const, .source = lower_const },
        .unsafe,
    );
    try testing.expect_quiet(@This(), .rust, upper_const);
    try expect_unfixed(.rust, pub_static, 1);
}

test "TIGER-1468 go stdlib interface methods are dictated while free functions report" {
    const methods = "package p\n\nimport \"net/http\"\n\ntype Point struct{}\n" ++
        "type Handler struct{}\n\n" ++
        "func (p Point) MarshalJSON() ([]byte, error) { return nil, nil }\n" ++
        "func (p *Point) UnmarshalJSON(data []byte) error { return nil }\n" ++
        "func (p Point) MarshalText() ([]byte, error) { return nil, nil }\n" ++
        "func (p Point) GoString() string { return \"\" }\n" ++
        "func (h *Handler) ServeHTTP(w http.ResponseWriter, r *http.Request) {}\n" ++
        "func (p Point) ReadAt(buf []byte, off int64) (int, error) { return 0, nil }\n" ++
        "func (p Point) IsDir() bool { return false }\n";

    const free_functions = "package p\n\nfunc MarshalJSON() {}\n\nfunc ServeHTTP() {}\n";

    try testing.expect_quiet(@This(), .go, methods);
    try expect_count(.go, free_functions, 2);
}

test "TIGER-1655 a go method reports unless a standard interface fixes its signature" {
    const source =
        \\package p
        \\
        \\import (
        \\    "log/slog"
        \\    "net/http"
        \\    "net/url"
        \\    "strings"
        \\)
        \\
        \\type held struct{}
        \\
        \\func (a held) ReadFile(volume string, path string) int { return 0 }
        \\func (a held) SetCookies(at *url.URL, cookies []*http.Cookie) {}
        \\func (a held) WithAttrs(attrs []slog.Attr) slog.Handler { return nil }
        \\func (a held) WriteTo(to *strings.Builder, off bool) int { return 0 }
        \\func (a held) XORKeyStream(dst, src []byte) {}
        \\
        \\type reader interface {
        \\    ReadFile(name string) ([]byte, error)
        \\    ReadFiles(name string) ([]byte, error)
        \\}
        \\
        \\type table struct {
        \\    ReadFile func(name string) ([]byte, error)
        \\}
        \\
    ;

    try testing.expect_anchors(@This(), .go, source, &.{
        .{ 12, 15 },
        .{ 15, 15 },
        .{ 20, 5 },
        .{ 24, 5 },
    });
}

test "TIGER-1531 go type switch guard rename updates every case clause" {
    const source = "package p\n\nfunc run(item_total int) int {\n" ++
        "\tswitch typedValue := any(item_total).(type) {\n" ++
        "\tcase int:\n\t\tother := typedValue\n\t\titem_total += other\n" ++
        "\tcase int32:\n\t\titem_total += int(typedValue)\n\t}\n\treturn item_total\n}\n";

    const expected = "package p\n\nfunc run(item_total int) int {\n" ++
        "\tswitch typed_value := any(item_total).(type) {\n" ++
        "\tcase int:\n\t\tother := typed_value\n\t\titem_total += other\n" ++
        "\tcase int32:\n\t\titem_total += int(typed_value)\n\t}\n\treturn item_total\n}\n";

    const collided = "package p\n\nfunc run(value any) int {\n" ++
        "\tswitch typedValue := value.(type) {\n" ++
        "\tcase int:\n\t\ttyped_value := 1\n\t\treturn typedValue + typed_value\n\t}\n" ++
        "\treturn 0\n}\n";

    try testing.expect_anchors(@This(), .go, source, &.{.{ 4, 9 }});

    try testing.expect_fixed(
        @This(),
        .go,
        &.{ .expected = expected, .source = source },
        .unsafe,
    );

    try expect_unfixed(.go, collided, 1);
}

test "TIGER-1532 rename collapses redundant rust and script field shorthands" {
    const rust_source = "pub struct Options {\n    pub line_count: u32,\n" ++
        "    pub page_size: u32,\n}\n\n" ++
        "pub fn pick(options: Options) -> u32 {\n" ++
        "    let Options { line_count: lineCount, page_size: ref mut pageSize } = options;\n" ++
        "    let rebuilt = Options { line_count: lineCount, page_size: *pageSize };\n" ++
        "    rebuilt.line_count + *pageSize\n}\n";

    const rust_expected = "pub struct Options {\n    pub line_count: u32,\n" ++
        "    pub page_size: u32,\n}\n\n" ++
        "pub fn pick(options: Options) -> u32 {\n" ++
        "    let Options { line_count, ref mut page_size } = options;\n" ++
        "    let rebuilt = Options { line_count, page_size: *page_size };\n" ++
        "    rebuilt.line_count + *page_size\n}\n";

    const rust_subpattern = "pub struct Options {\n    pub line_count: u32,\n}\n\n" ++
        "pub fn pick(options: Options) -> u32 {\n" ++
        "    let Options { line_count: lineCount @ _ } = options;\n" ++
        "    lineCount\n}\n";

    const rust_subpattern_expected = "pub struct Options {\n    pub line_count: u32,\n}\n\n" ++
        "pub fn pick(options: Options) -> u32 {\n" ++
        "    let Options { line_count: line_count @ _ } = options;\n" ++
        "    line_count\n}\n";

    const js_source = "function pick(options) {\n" ++
        "    const { line_count: lineCount, page_size: pageSize = 10 } = options;\n" ++
        "    return { line_count: lineCount, page_size: pageSize };\n}\n";

    const js_expected = "function pick(options) {\n" ++
        "    const { line_count, page_size = 10 } = options;\n" ++
        "    return { line_count, page_size };\n}\n";

    try testing.expect_fixed(
        @This(),
        .rust,
        &.{ .expected = rust_expected, .source = rust_source },
        .unsafe,
    );

    try testing.expect_fixed(
        @This(),
        .rust,
        &.{ .expected = rust_subpattern_expected, .source = rust_subpattern },
        .unsafe,
    );

    try testing.expect_fixed(
        @This(),
        .javascript,
        &.{ .expected = js_expected, .source = js_source },
        .unsafe,
    );

    try testing.expect_fixed(
        @This(),
        .typescript,
        &.{ .expected = js_expected, .source = js_source },
        .unsafe,
    );
}

test "TIGER-1574 zig std meta fields loop projects field type as a type declaration" {
    const quiet = "const std = @import(\"std\");\nconst meta = std.meta;\n\n" ++
        "fn walk(comptime T: type) void {\n" ++
        "    inline for (std.meta.fields(T)) |field| {\n" ++
        "        const Groove = field.type;\n" ++
        "        _ = Groove.config;\n" ++
        "    }\n\n" ++
        "    inline for (meta.fields(T)) |field| {\n" ++
        "        const FT = field.type;\n" ++
        "        _ = FT.config;\n" ++
        "    }\n\n" ++
        "    inline for (0.., std.meta.fields(T)) |_, field| {\n" ++
        "        const Entry = field.type;\n" ++
        "        _ = Entry.config;\n" ++
        "    }\n}\n";

    try testing.expect_quiet(@This(), .zig, quiet);
    try testing.expect_quiet(@import("no_abbreviations.zig"), .zig, quiet);
}

test "TIGER-1708 calls that return a class or declare choices bind a class name" {
    const quiet =
        \\from django.contrib.gis.db import models as gis
        \\from django.db import models
        \\from django.db.models import TextChoices
        \\from django.db.models.manager import BaseManager
        \\
        \\Medal = models.TextChoices("Medal", "GOLD SILVER")
        \\Place = models.IntegerChoices("Place", "FIRST SECOND")
        \\Shade = TextChoices("Shade", "LIGHT DARK")
        \\Zone = gis.TextChoices("Zone", "NORTH SOUTH")
        \\PageManager = BaseManager.from_queryset(PageQuerySet)
        \\
        \\
        \\class PageAdmin(ModelAdmin):
        \\    def change(self, request, obj):
        \\        Form = super().get_form(request, obj=obj)
        \\        Plain = self.get_form(self.request)
        \\        FormSet = self.get_formset(request)
        \\        ChangeList = self.get_changelist(request)
        \\        ChangeForm = self.get_changelist_form(request)
        \\        ChangeFormSet = self.get_changelist_formset(request)
        \\        return Form, Plain, FormSet, ChangeList, ChangeForm, ChangeFormSet
        \\
    ;

    const loud =
        \\from shop.fields import models
        \\
        \\
        \\class PageView(FormView):
        \\    def show(self):
        \\        Form = self.get_form()
        \\        Bound = self.get_form(self.form_class)
        \\        Medal = models.TextChoices("Medal", "GOLD SILVER")
        \\        return Form, Bound, Medal
        \\
    ;

    try testing.expect_quiet(@This(), .python, quiet);
    try testing.expect_anchors(@This(), .python, loud, &.{ .{ 6, 9 }, .{ 7, 9 }, .{ 8, 9 } });
}

test "TIGER-808 a test class whose base is an alias of TestCase keeps its hooks" {
    const quiet =
        \\from unittest import TestCase
        \\
        \\Suite = TestCase
        \\Inner = Suite
        \\
        \\
        \\class First(Suite):
        \\    def setUp(self):
        \\        pass
        \\
        \\
        \\class Second(Inner):
        \\    def tearDown(self):
        \\        pass
        \\
    ;

    const loud =
        \\from shop import Order
        \\
        \\Suite = Order
        \\
        \\
        \\class First(Suite):
        \\    def setUp(self):
        \\        pass
        \\
    ;

    try testing.expect_quiet(@This(), .python, quiet);
    try testing.expect_anchors(@This(), .python, loud, &.{.{ 7, 9 }});
}

test "a name std looks up is dictated only where std looks" {
    const quiet =
        \\pub fn DllMain() void {}
        \\pub fn wWinMain() void {}
        \\
        \\pub const debug = struct {
        \\    pub fn handleSegfault() void {}
        \\    pub fn printLineFromFile() void {}
        \\    pub fn getDebugInfoAllocator() void {}
        \\};
        \\
        \\fn MapType(comptime T: type) type {
        \\    return struct {
        \\        held: T,
        \\
        \\        pub fn jsonStringify() void {}
        \\        pub fn encodeDer() void {}
        \\    };
        \\}
        \\
        \\test "local" {
        \\    const Local = struct {
        \\        pub fn jsonParse() void {}
        \\    };
        \\
        \\    _ = Local;
        \\}
        \\
    ;

    const reported =
        \\pub fn handleSegfault() void {}
        \\
        \\const Other = struct {
        \\    pub fn wWinMain() void {}
        \\    pub const std_options_FilePermissions = 1;
        \\    pub fn handleSegfault() void {}
        \\
        \\    pub const debug = struct {
        \\        pub fn handleSegfault() void {}
        \\    };
        \\};
        \\
        \\fn run() void {
        \\    const jsonParse = 1;
        \\    _ = jsonParse;
        \\}
        \\
    ;

    try testing.expect_quiet(@This(), .zig, quiet);

    try testing.expect_anchors(@This(), .zig, reported, &.{
        .{ 1, 8 },
        .{ 4, 12 },
        .{ 5, 15 },
        .{ 6, 12 },
        .{ 9, 16 },
        .{ 14, 11 },
    });
}

test "an odin name anywhere in a foreign block belongs to the linker" {
    const source =
        \\package probe
        \\
        \\foreign import lib "system:c"
        \\
        \\foreign lib {
        \\    camelCase :: proc(firstArg: i32) -> i32 ---
        \\    fooBar: i32
        \\    @(link_name = "x")
        \\    withAttribute :: proc() ---
        \\    when ODIN_OS == .Windows {
        \\        insideWhen :: proc() ---
        \\    } else when ODIN_OS == .Linux {
        \\        insideElseWhen :: proc() ---
        \\    } else {
        \\        insideElse :: proc() ---
        \\    }
        \\}
        \\
        \\foreign {
        \\    noLibrary :: proc() ---
        \\}
        \\
        \\when ODIN_OS == .Windows {
        \\    outsideForeign :: proc() {}
        \\}
        \\
        \\plainCase :: proc() {
        \\    localCase := 1
        \\    _ = localCase
        \\}
        \\
    ;

    try testing.expect_anchors(@This(), .odin, source, &.{
        .{ 6, 23 },
        .{ 24, 5 },
        .{ 27, 1 },
        .{ 28, 5 },
    });
}

test {
    _ = @import("snake_case_names_rust_test.zig");
}

test "TIGER-1904 the case of the names that a base class declares is quiet" {
    const python =
        \\from typing import override
        \\
        \\
        \\class Canvas(QWidget):
        \\    @override
        \\    def paintEvent(self, paintTool):
        \\        localTool = paintTool
        \\        return localTool
        \\
        \\    def drawNode(self, paintTool):
        \\        return paintTool
        \\
    ;

    const typescript =
        \\class Child extends Base {
        \\    override nodeType = 1;
        \\    nodeName = 2;
        \\
        \\    override visitNode(nodeKind: number): number {
        \\        return nodeKind;
        \\    }
        \\}
        \\
    ;

    try testing.expect_anchors(@This(), .python, python, &.{
        .{ 7, 9 },
        .{ 10, 9 },
        .{ 10, 24 },
    });

    try testing.expect_anchors(@This(), .typescript, typescript, &.{ .{ 5, 24 }, .{ 3, 5 } });
}

test "TIGER-1904 a private python name is renamed at each of its uses" {
    const local =
        \\class A:
        \\    def run(self, items):
        \\        __maxCount = 1
        \\        __maxCount = __maxCount + 1
        \\        return [item for item in items if item > __maxCount]
        \\
    ;

    const renamed =
        \\class A:
        \\    def run(self, items):
        \\        __max_count = 1
        \\        __max_count = __max_count + 1
        \\        return [item for item in items if item > __max_count]
        \\
    ;

    const parameter =
        \\class A:
        \\    def run(self, __maxCount):
        \\        return __maxCount
        \\
    ;

    try testing.expect_mangled_alike(@This(), local, 1);
    try testing.expect_mangled_alike(@This(), parameter, 1);
    try testing.expect_fixed(
        @This(),
        .python,
        &.{ .expected = renamed, .source = local },
        .unsafe,
    );
    try expect_unfixed(.python, parameter, 1);
}

test "TIGER-1904 a private python name written with its class reports without a fix" {
    const read =
        \\class A:
        \\    def run(self):
        \\        __maxCount = 1
        \\        return _A__maxCount
        \\
    ;

    const written =
        \\class A:
        \\    def run(self):
        \\        __maxCount = 1
        \\        _A__maxCount = 2
        \\        return __maxCount
        \\
    ;

    try expect_unfixed(.python, read, 1);
    try expect_unfixed(.python, written, 2);
}

test "TIGER-1904 a private python name is not renamed to a name that its class spells" {
    const bound =
        \\class holder:
        \\    def run(self):
        \\        _holder__max_count = 1
        \\        __maxCount = 2
        \\        return _holder__max_count, __maxCount
        \\
    ;

    const read =
        \\class holder:
        \\    def run(self):
        \\        __maxCount = 2
        \\        return _holder__max_count, __maxCount
        \\
    ;

    try expect_unfixed(.python, bound, 1);
    try expect_unfixed(.python, read, 1);
}

test "TIGER-1904 a private python name takes a name that another class uses" {
    const source =
        \\class Outer:
        \\    def run(self):
        \\        __maxCount = 1
        \\
        \\        class Inner:
        \\            def read(self, __max_count):
        \\                return __max_count
        \\
        \\        return __maxCount, Inner
        \\
    ;

    const expected =
        \\class Outer:
        \\    def run(self):
        \\        __max_count = 1
        \\
        \\        class Inner:
        \\            def read(self, __max_count):
        \\                return __max_count
        \\
        \\        return __max_count, Inner
        \\
    ;

    try testing.expect_fixed(
        @This(),
        .python,
        &.{ .expected = expected, .source = source },
        .unsafe,
    );
}

test "TIGER-1904 a python name with two spellings is renamed at each of its uses" {
    const bound =
        \\def run(items):
        \\    maxCount = 1
        \\    if items:
        \\        ｍaxCount = 2
        \\    return maxCount
        \\
    ;

    const bound_renamed =
        \\def run(items):
        \\    max_count = 1
        \\    if items:
        \\        max_count = 2
        \\    return max_count
        \\
    ;

    const read =
        \\def run():
        \\    maxCount = 1
        \\    return ｍaxCount
        \\
    ;

    const read_renamed =
        \\def run():
        \\    max_count = 1
        \\    return max_count
        \\
    ;

    const taken =
        \\def run():
        \\    maxCount = 1
        \\    ｍax_count = 2
        \\    return maxCount, ｍax_count
        \\
    ;

    try testing.expect_fixed(
        @This(),
        .python,
        &.{ .expected = bound_renamed, .source = bound },
        .unsafe,
    );
    try testing.expect_fixed(
        @This(),
        .python,
        &.{ .expected = read_renamed, .source = read },
        .unsafe,
    );
    try expect_unfixed(.python, taken, 1);
}

test "TIGER-1904 a python name that a comprehension captures reports without a fix" {
    const captured =
        \\def run(see):
        \\    maxCount = 6
        \\
        \\    def inner():
        \\        return [maxCount for maxCount in (see(lambda: maxCount), 8)]
        \\
        \\    return inner()
        \\
    ;

    const generator =
        \\def run(see):
        \\    maxCount = 6
        \\
        \\    def inner():
        \\        return list(first for first in (see(lambda: maxCount), 8))
        \\
        \\    return inner()
        \\
    ;

    const generator_renamed =
        \\def run(see):
        \\    max_count = 6
        \\
        \\    def inner():
        \\        return list(first for first in (see(lambda: max_count), 8))
        \\
        \\    return inner()
        \\
    ;

    try expect_unfixed(.python, captured, 2);

    try testing.expect_fixed(
        @This(),
        .python,
        &.{ .expected = generator_renamed, .source = generator },
        .unsafe,
    );
}

test "TIGER-1904 a comprehension withholds only the fixes of the names that it shadows" {
    const source =
        \\def first(see):
        \\    maxCount = 6
        \\    minCount = 2
        \\
        \\    def inner():
        \\        return [maxCount for maxCount in (see(lambda: maxCount), 8)]
        \\
        \\    return inner(), minCount
        \\
        \\
        \\def second(see):
        \\    maxCount = 6
        \\
        \\    def inner():
        \\        return see(lambda: maxCount)
        \\
        \\    return inner()
        \\
        \\
        \\def third(see):
        \\    maxCount = 6
        \\
        \\    def inner():
        \\        return [maxCount for maxCount in (see(lambda: maxCount), 8)]
        \\
        \\    return inner()
        \\
    ;

    const expected =
        \\def first(see):
        \\    maxCount = 6
        \\    min_count = 2
        \\
        \\    def inner():
        \\        return [maxCount for maxCount in (see(lambda: maxCount), 8)]
        \\
        \\    return inner(), min_count
        \\
        \\
        \\def second(see):
        \\    max_count = 6
        \\
        \\    def inner():
        \\        return see(lambda: max_count)
        \\
        \\    return inner()
        \\
        \\
        \\def third(see):
        \\    maxCount = 6
        \\
        \\    def inner():
        \\        return [maxCount for maxCount in (see(lambda: maxCount), 8)]
        \\
        \\    return inner()
        \\
    ;

    try testing.expect_fixed(
        @This(),
        .python,
        &.{ .expected = expected, .source = source },
        .unsafe,
    );
}

test "TIGER-1904 a private python import that is rebound is named once" {
    const source =
        \\class A:
        \\    def run(self, items):
        \\        import json as __codecName
        \\
        \\        for __codecName in items:
        \\            print(__codecName)
        \\
    ;

    try testing.expect_mangled_alike(@This(), source, 1);
}
