const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const languages = @import("../../linter.zig").languages;
const naming = @import("../naming.zig");
const safety = @import("../safety.zig");
const scan = scylla.scan;
const shape = @import("../shape.zig");
const support = @import("../support.zig");
const testing = @import("../testing.zig");
const Context = @import("../context.zig");
const Declaration = scylla.View.Declaration;
const Rule = scylla.Rule;
const Sink = scylla.rule.Sink;
const TestScope = @import("../test_scope.zig");
const View = scylla.View;

const Container = struct {
    body: View,
    scope: ?*TestScope,
};

const Member = struct {
    label: []const u8,
    rank: Rank,

    const constant: Member = .{ .label = "a constant", .rank = .type };
    const constant_leading: Member = .{ .label = "a constant", .rank = .field };
    const field: Member = .{ .label = "a field", .rank = .field };
    const method: Member = .{ .label = "a method", .rank = .method };
    const test_block: Member = .{ .label = "a test", .rank = .method };
    const type_nested: Member = .{ .label = "a nested type", .rank = .type };
    const variable: Member = .{ .label = "a variable", .rank = .type };
};

const Outranked = std.EnumArray(Rank, ?u32);

const Rank = enum(u32) {
    field,
    type,
    method,
};

pub const rule: Rule = .{
    .citations = &.{
        .{
            .standard = "TigerStyle",
            .text = "\"_Order_ matters for readability (even if it doesn't affect semantics). " ++
                "On the first read, a file is read top-down, so put important things near the " ++
                "top. [...] The same goes for `structs`, the order is fields then types then " ++
                "methods [...].\"",
        },
    },
    .code = "TS044",
    .default_on = false,
    .description = "A type is ordered fields, then nested types, then methods, so its shape " ++
        "reads before its behaviour.",
    .explanation = "",
    .fix_title = "",
    .fixable = .never,
    .group = .stable,
    .name = "member-order",
    .severity = .information,
    .summary = "Order a type's members: fields, then types, then methods",
    .url = "",
};

const accessor_words = [_][]const u8{ "get", "set" };
const alias_step_max: u32 = 16;
const anytype_word = "anytype";
const enum_bases = [_][]const u8{ "Choices", "Enum", "Flag" };
const enum_value_generator = "_generate_next_value_";
const import_builtin = "@import";
const member_scan_max: u32 = 256;
const type_alias_annotation = "TypeAlias";
const type_own_builtin = "@This";
const type_word = "type";

pub fn run(context: *const Context, sink: *Sink) void {
    if (context.conventions.container_words.len == 0) return;

    if (context.conventions.files_are_containers) report_file(context, sink);

    var nodes = context.views(.@"struct");

    for (0..nodes.remaining) |_| {
        const node = nodes.next() orelse break;
        const container = node.as_container() orelse continue;

        assert(node.category() == .@"struct");

        if (!is_container(context, node)) continue;

        const body = container.body();

        assert(body.index() >= node.index());

        report_first_out_of_order(context, sink, .{ .body = body, .scope = null });
    }
}

fn report_file(context: *const Context, sink: *Sink) void {
    assert(context.conventions.files_are_containers);

    const file = context.front.root() orelse return;

    assert(file.category() == .file);

    if (!declares_a_field(file)) return;

    var scope: TestScope = .unbuilt;

    report_first_out_of_order(context, sink, .{ .body = file, .scope = &scope });
}

fn declares_a_field(file: View) bool {
    assert(file.category() == .file);
    assert(file.index() == 0);

    var views = file.children();

    for (0..views.remaining) |_| {
        const view = views.next() orelse return false;
        const field = view.as_field() orelse continue;
        if (field.name_token() != null) return true;
    }

    return false;
}

fn report_first_out_of_order(context: *const Context, sink: *Sink, container: Container) void {
    assert(container.body.span().end() <= context.source.len);

    var views = container.body.children();
    var outranked: Outranked = .initFill(null);
    var highest: ?Member = null;

    for (0..views.remaining) |_| {
        const view = views.next() orelse break;

        assert(view.index() > container.body.index());

        if (stands_outside_the_type(context, container, view)) continue;

        const member = member_of(context, view) orelse continue;

        const first = outranked.get(member.rank) orelse {
            raise(&outranked, member.rank, view.index());

            highest = member;

            continue;
        };

        if (must_follow(context, view, first)) continue;

        const above = highest orelse unreachable;

        assert(@backingInt(above.rank) > @backingInt(member.rank));

        sink.report_formatted(
            view.span(),
            "{s} comes after {s}; a type is ordered fields, then types, then methods",
            .{ member.label, above.label },
        );

        return;
    }
}

fn raise(outranked: *Outranked, rank: Rank, index: u32) void {
    assert(outranked.get(rank) == null);
    assert(outranked.get(.method) == null);
    assert(index > 0);

    for (std.enums.values(Rank)) |lower| {
        if (@backingInt(lower) >= @backingInt(rank)) return;
        if (outranked.get(lower) == null) outranked.set(lower, index);
    }
}

fn must_follow(context: *const Context, view: View, first: u32) bool {
    assert(first < view.index());
    assert(view.span().end() <= context.source.len);

    if (!context.conventions.members_run_in_order) return false;
    if (context.front.flavor == .stub) return false;

    const bindings = context.front.bindings();

    for (context.tokens_in(view.span())) |token| {
        if (token.kind != .identifier) continue;

        const index = shape.binding_of(context, token.span()) orelse continue;
        const binding = bindings.at(index);

        if (binding.node < first) continue;
        if (binding.node >= view.index()) continue;
        if (bindings.scope_at(binding.scope).class == .type) return true;
    }

    return false;
}

fn stands_outside_the_type(context: *const Context, container: Container, view: View) bool {
    assert(view.index() > container.body.index());
    assert(view.span().end() <= context.source.len);

    const scope = container.scope orelse return false;
    if (view.as_field() != null) return false;
    if (belongs_to_the_header(context, view)) return true;
    return scope.only_tests_reach(context, view.span().offset);
}

fn belongs_to_the_header(context: *const Context, view: View) bool {
    assert(view.span().end() <= context.source.len);

    const declaration = view.as_declaration() orelse return false;
    const value = declaration.value() orelse return false;

    assert(value.index() > view.index());

    if (declaration.is_mutable()) return false;
    if (opens_with(context, value, type_own_builtin)) return value.child_first() == null;
    return starts_at_an_import(context, value);
}

fn starts_at_an_import(context: *const Context, value: View) bool {
    assert(value.span().end() <= context.source.len);

    var held = value;

    for (0..alias_step_max) |_| {
        const inner = switch (held) {
            .zig => |inner| inner,
            .go, .javascript, .odin, .python, .rust => return false,
        };

        const next = switch (inner.kind()) {
            .builtin_call => return opens_with(context, held, import_builtin),
            .call, .field_access => held.child_first(),
            else => settled_of(context, held),
        };

        held = next orelse return false;

        assert(held.index() < context.front.node_count());
    }

    return false;
}

fn opens_with(context: *const Context, value: View, word: []const u8) bool {
    assert(value.span().end() <= context.source.len);
    assert(word.len > 0);

    var positions = value.positions();
    const position = positions.next() orelse return false;

    return std.mem.eql(u8, context.front_text(position), word);
}

fn settled_of(context: *const Context, value: View) ?View {
    assert(value.span().end() <= context.source.len);

    if (value.category() == .name) return bound_value_of(context, value);
    if (is_a_group(value)) return value.child_first();

    const inner = switch (value) {
        .zig => |inner| inner,
        .go, .javascript, .odin, .python, .rust => return null,
    };

    var children = value.children();

    _ = children.next() orelse return null;

    const arm = children.next() orelse return null;

    assert(arm.index() > value.index());

    return switch (inner.kind()) {
        .@"if" => arm,
        .@"switch" => arm.children().last(),
        else => null,
    };
}

fn bound_value_of(context: *const Context, name: View) ?View {
    assert(name.category() == .name);

    const index = shape.binding_of(context, name.span()) orelse return null;
    const binding = context.front.bindings().at(index);
    if (binding.node >= context.front.node_count()) return null;

    const bound = context.view(binding.node);

    if (bound == .python) {
        if (bound.python.kind() != .name_node) return null;

        const value = safety.no_recursion_python.binding_assigned_value(bound.python) orelse
            return null;

        return .{ .python = value };
    }

    const declared = if (bound == .javascript) script_declaring_of(bound) else bound;
    const declaration = declared.as_declaration() orelse return null;
    const value = declaration.value() orelse return null;

    assert(value.index() > declared.index());

    return value;
}

fn script_declaring_of(view: View) View {
    assert(view == .javascript);
    assert(view.index() < view.node_count());

    var current = view;

    for (0..alias_step_max) |_| {
        switch (current.javascript.kind()) {
            .identifier_node,
            .nested_identifier,
            .nested_type_identifier,
            .type_identifier,
            => {
                const parent = current.parent() orelse return current;

                assert(parent.index() < current.index());

                current = parent;
            },
            else => return current,
        }
    }

    return current;
}

fn is_a_group(value: View) bool {
    assert(value.index() < value.node_count());

    return switch (value) {
        .javascript => |held| held.kind() == .parenthesized_expression,
        .python => |held| held.kind() == .parenthesized,
        .zig => |held| held.kind() == .grouped_expression,
        .go, .odin, .rust => false,
    };
}

fn is_container(context: *const Context, node: View) bool {
    assert(node.span().end() <= context.source.len);
    assert(context.conventions.container_words.len > 0);

    if (node == .javascript) {
        return switch (node.javascript.kind()) {
            .abstract_class_declaration, .class, .class_declaration => true,
            .interface_declaration => context.front.language == .typescript,
            else => false,
        };
    }

    const body = context.tokens_in(node.span());

    assert(body.len <= context.tokens.len);

    for (body) |token| {
        if (token.kind == .block_start) return false;
        if (!token.is_keyword(.@"struct")) continue;
        return scan.word_listed(context.conventions.container_words, context.text(token));
    }

    return false;
}

fn member_of(context: *const Context, view: View) ?Member {
    assert(view.span().end() <= context.source.len);

    if (is_a_test(view)) return .test_block;

    if (view.category() == .function) {
        if (is_enum_value_generator(context, view)) return null;

        return .method;
    }

    if (shape.is_a_prototype(view)) return .method;
    if (view.as_field()) |field| return field_member_of(context, field);

    const word = declaring_word(context, view);

    if (word.len > 0) {
        if (scan.word_listed(context.conventions.member_field_words, word)) {
            return .constant_leading;
        }

        return type_member_of(context, view);
    }

    return switch (view) {
        .javascript => |held| if (held.kind() == .property_signature) .field else null,
        .python => bound_member_of(context, view),
        .go, .odin, .rust, .zig => null,
    };
}

fn is_a_test(view: View) bool {
    assert(view.index() < view.node_count());

    return switch (view) {
        .zig => |held| held.kind() == .test_decl,
        .go, .javascript, .odin, .python, .rust => false,
    };
}

fn is_enum_value_generator(context: *const Context, view: View) bool {
    assert(view.category() == .function or view.as_declaration() != null);
    assert(view.span().end() <= context.source.len);

    if (view != .python) return false;

    const token = view.name_token() orelse return false;
    if (!std.mem.eql(u8, context.front_text(token), enum_value_generator)) return false;

    const body = view.parent() orelse return false;
    const class = body.parent() orelse return false;
    if (class.category() != .@"struct") return false;
    return naming.derives_from(context, class, &enum_bases);
}

fn field_member_of(context: *const Context, field: View.Field) ?Member {
    assert(field.view.span().end() <= context.source.len);

    const value = field.value() orelse return .field;

    assert(value.index() > field.view.index());

    if (field.view == .zig) return .field;
    if (names_a_function(context, value)) return .method;

    if (field.view == .javascript) {
        if (field.type_of() == null) {
            if (aliases_external_imported(context, value)) return null;
        }
    }

    return .field;
}

fn is_an_accessor(context: *const Context, method: View) bool {
    assert(method.category() == .function);
    assert(method.span().end() <= context.source.len);

    var positions = method.positions();

    for (0..positions.remaining) |_| {
        const position = positions.next() orelse return false;
        if (scan.word_listed(&accessor_words, context.front_text(position))) return true;
    }

    return false;
}

fn declaring_word(context: *const Context, view: View) []const u8 {
    assert(view.span().end() <= context.source.len);

    var positions = view.positions();

    for (0..positions.remaining) |_| {
        const position = positions.next() orelse break;
        const word = context.front_text(position);

        assert(word.len <= view.span().length);

        if (scan.word_listed(context.conventions.member_type_words, word)) return word;
        if (scan.word_listed(context.conventions.member_field_words, word)) return word;
    }

    return "";
}

fn type_member_of(context: *const Context, view: View) ?Member {
    assert(view.span().end() <= context.source.len);

    const declaration = view.as_declaration() orelse return .type_nested;

    assert(view.category() == .declaration);

    if (declaration.is_mutable()) return .variable;

    if (declaration.value()) |value| {
        if (names_a_function(context, value)) return .method;
        if (value.category() == .@"struct") return .type_nested;
    }

    const name = declaration.name_token() orelse return .constant;

    if (shape.names_a_type(context, context.front_text(name))) {
        if (shows_a_value(context, declaration)) return .constant;
        return .type_nested;
    }

    if (declaration.value()) |value| {
        if (declaration.type_of() == null) {
            if (aliases_external_zig(context, value)) return null;
        }
    }

    return .constant;
}

fn aliases_external_zig(context: *const Context, value: View) bool {
    assert(value.span().end() <= context.source.len);
    assert(value.index() < context.front.node_count());

    if (context.front.language != .zig) return false;

    var held = value;

    for (0..alias_step_max) |_| {
        if (is_a_group(held)) {
            held = held.child_first() orelse return false;

            continue;
        }

        if (is_zig_field_access(held)) {
            if (zig_field_access_target(context, held)) |target| {
                held = target;

                continue;
            }

            return zig_field_access_is_external(context, held);
        }

        if (held.category() == .name) {
            if (zig_parameter_type_text(context, held)) |type_text| {
                return std.mem.eql(u8, type_text, anytype_word);
            }

            held = bound_value_of(context, held) orelse return false;

            continue;
        }

        held = settled_of(context, held) orelse return false;
    }

    return false;
}

fn zig_field_access_is_external(context: *const Context, access: View) bool {
    assert(is_zig_field_access(access));
    assert(access.span().end() <= context.source.len);

    var current = access;

    for (0..alias_step_max) |_| {
        if (is_zig_field_access(current)) {
            if (zig_field_access_target(context, current)) |target| {
                current = target;

                continue;
            }

            current = current.child_first() orelse return false;

            continue;
        }

        if (is_a_group(current)) {
            current = current.child_first() orelse return false;

            continue;
        }

        if (current == .zig) {
            switch (current.zig.kind()) {
                .builtin_call => return opens_with(context, current, import_builtin),
                .call => {
                    current = current.child_first() orelse return false;

                    continue;
                },
                else => {},
            }
        }

        if (current.category() == .name) {
            if (zig_parameter_type_text(context, current)) |type_text| {
                if (std.mem.eql(u8, type_text, type_word)) return true;
                if (std.mem.eql(u8, type_text, anytype_word)) return true;
                return false;
            }

            current = bound_value_of(context, current) orelse return false;

            continue;
        }

        current = settled_of(context, current) orelse return false;
    }

    return false;
}

fn zig_parameter_type_text(context: *const Context, name: View) ?[]const u8 {
    assert(name.category() == .name);
    assert(name.span().end() <= context.source.len);

    const index = shape.binding_of(context, name.span()) orelse return null;
    const binding = context.front.bindings().at(index);
    if (binding.class != .parameter) return null;

    const owner = context.function_at(binding.name.offset) orelse return null;
    const function = owner.as_function() orelse return null;
    var parameters = function.parameters();

    for (0..parameters.remaining) |_| {
        const parameter = parameters.next() orelse break;
        const position = parameter.name orelse continue;
        if (context.front_token(position).offset != binding.name.offset) continue;

        const span = parameter.type_span orelse return null;
        return context.span_text(span);
    }

    return null;
}

fn shows_a_value(context: *const Context, declaration: Declaration) bool {
    assert(declaration.view.category() == .declaration);

    if (declaration.type_of()) |annotation| {
        return !std.mem.eql(u8, annotation.text(context.source), type_word);
    }

    var held = declaration.value() orelse return false;

    for (0..alias_step_max) |_| {
        assert(held.span().end() <= context.source.len);

        if (held.category() == .value) return true;

        held = settled_of(context, held) orelse return false;
    }

    return false;
}

fn names_a_function(context: *const Context, value: View) bool {
    assert(value.span().end() <= context.source.len);

    var held = value;

    for (0..alias_step_max) |_| {
        if (shape.is_a_prototype(held)) return true;

        switch (held.category()) {
            .function, .lambda => return true,
            .name => if (binds_a_function(context, held)) return true,
            else => {},
        }

        const next = if (held == .javascript)
            script_step_function(context, held)
        else if (is_zig_field_access(held))
            zig_field_access_target(context, held)
        else
            settled_of(context, held);

        held = next orelse return false;

        assert(held.index() < context.front.node_count());
    }

    return false;
}

fn script_step_function(context: *const Context, value: View) ?View {
    assert(value == .javascript);
    assert(value.span().end() <= context.source.len);

    return switch (value.javascript.kind()) {
        .as_expression,
        .instantiation_expression,
        .non_null_expression,
        .parenthesized_expression,
        .satisfies_expression,
        => value.child_first(),
        .type_assertion => if (value.javascript.child_at(1)) |inner|
            .{ .javascript = inner }
        else
            null,
        .identifier_node => bound_value_of(context, value),
        .member_expression => script_member_target(context, value),
        else => null,
    };
}

fn script_unwrap(value: View) View {
    assert(value == .javascript);
    assert(value.index() < value.node_count());

    var current = value;

    for (0..alias_step_max) |_| {
        const inner: ?View = switch (current.javascript.kind()) {
            .as_expression,
            .instantiation_expression,
            .non_null_expression,
            .parenthesized_expression,
            .satisfies_expression,
            => current.child_first(),
            .type_assertion => if (current.javascript.child_at(1)) |child|
                .{ .javascript = child }
            else
                null,
            else => return current,
        };

        current = inner orelse return current;

        assert(current.index() > value.index());
    }

    return current;
}

fn script_member_target(context: *const Context, access: View) ?View {
    assert(access == .javascript);
    assert(access.javascript.kind() == .member_expression);

    const member = access.javascript.as_member() orelse return null;
    const property = member.property() orelse return null;

    switch (property.kind()) {
        .identifier_node, .private_property_identifier, .property_identifier => {},
        else => return null,
    }

    const member_name = context.span_text(property.span());
    if (member_name.len == 0) return null;

    const raw_object = member.object() orelse return null;
    const object = script_unwrap(.{ .javascript = raw_object });

    if (object.javascript.kind() == .this) {
        const body = script_enclosing_class_body(access) orelse return null;
        return script_class_member_target(context, body, member_name);
    }

    const container = script_resolve_container(context, object) orelse return null;
    return script_container_member_target(context, container, member_name);
}

fn script_enclosing_class_body(view: View) ?View {
    assert(view == .javascript);
    assert(view.index() < view.node_count());

    var ancestors = view.ancestors();

    for (0..ancestors.remaining + 1) |_| {
        const ancestor = ancestors.next() orelse return null;
        if (ancestor.javascript.kind() == .class_body) return ancestor;
    }

    return null;
}

fn script_resolve_container(context: *const Context, node: View) ?View {
    assert(node == .javascript);
    assert(node.span().end() <= context.source.len);

    var segments: [alias_step_max][]const u8 = undefined;
    var segment_count: u32 = 0;
    var base = script_unwrap(node);

    for (0..alias_step_max) |_| {
        if (base.javascript.kind() != .member_expression) break;

        const member = base.javascript.as_member() orelse return null;
        const property = member.property() orelse return null;
        const raw_object = member.object() orelse return null;

        segments[segment_count] = context.span_text(property.span());
        segment_count += 1;
        base = script_unwrap(.{ .javascript = raw_object });
    }

    if (base.javascript.kind() == .member_expression) return null;

    var container = script_named_container(context, base) orelse return null;

    for (0..segment_count) |step| {
        const name = segments[segment_count - 1 - step];
        const next = script_container_member_target(context, container, name) orelse return null;

        container = script_as_container_body(next) orelse return null;
    }

    return container;
}

fn script_named_container(context: *const Context, node: View) ?View {
    assert(node == .javascript);
    assert(node.span().end() <= context.source.len);

    var current = node;

    for (0..alias_step_max) |_| {
        current = script_unwrap(current);

        if (script_as_container_body(current)) |body| return body;
        if (current.javascript.kind() != .identifier_node) return null;

        const index = shape.binding_of(context, current.span()) orelse return null;
        const binding = context.front.bindings().at(index);
        if (binding.node >= context.front.node_count()) return null;

        const declared = script_declaring_of(context.view(binding.node));
        if (script_as_container_body(declared)) |body| return body;

        const declaration = declared.as_declaration() orelse return null;

        current = declaration.value() orelse return null;
    }

    return null;
}

fn script_as_container_body(view: View) ?View {
    assert(view == .javascript);
    assert(view.index() < view.node_count());

    return switch (view.javascript.kind()) {
        .abstract_class_declaration, .class, .class_declaration => body: {
            const held = view.javascript.child_first_of(.class_body) orelse break :body null;

            break :body .{ .javascript = held };
        },
        .internal_module, .module => body: {
            const held = view.javascript.child_first_of(.statement_block) orelse break :body null;

            break :body .{ .javascript = held };
        },
        .class_body, .object, .statement_block => view,
        else => null,
    };
}

fn script_container_member_target(
    context: *const Context,
    container: View,
    name: []const u8,
) ?View {
    assert(container == .javascript);
    assert(name.len > 0);

    return switch (container.javascript.kind()) {
        .class_body => script_class_member_target(context, container, name),
        .statement_block => script_namespace_member_target(context, container, name),
        .object => script_object_member_target(context, container, name),
        else => null,
    };
}

fn script_class_member_target(context: *const Context, body: View, name: []const u8) ?View {
    assert(body == .javascript);
    assert(name.len > 0);

    var children = body.children();

    for (0..@min(children.remaining, member_scan_max)) |_| {
        const child = children.next() orelse return null;

        if (child.category() == .function) {
            const position = child.name_token() orelse continue;
            if (!std.mem.eql(u8, context.front_text(position), name)) continue;
            if (is_an_accessor(context, child)) return null;
            return child;
        }

        if (child.as_field()) |field| {
            const position = field.name_token() orelse continue;
            if (!std.mem.eql(u8, context.front_text(position), name)) continue;
            return field.value();
        }
    }

    return null;
}

fn script_namespace_member_target(context: *const Context, body: View, name: []const u8) ?View {
    assert(body == .javascript);
    assert(name.len > 0);

    var children = body.children();

    for (0..@min(children.remaining, member_scan_max)) |_| {
        const raw_child = children.next() orelse return null;

        const child = if (raw_child.javascript.kind() == .export_statement)
            raw_child.child_first() orelse continue
        else
            raw_child;

        if (child.category() == .function) {
            const position = child.name_token() orelse continue;
            if (std.mem.eql(u8, context.front_text(position), name)) return child;

            continue;
        }

        switch (child.javascript.kind()) {
            .lexical_declaration, .variable_declaration => {
                if (script_declarator_value(context, child, name)) |found| return found;
            },
            .abstract_class_declaration, .class_declaration => {
                if (child.name_token()) |position| {
                    if (std.mem.eql(u8, context.front_text(position), name)) return child;
                }
            },
            .internal_module, .module => {
                if (child.javascript.child_first_of(.identifier_node)) |ident| {
                    if (std.mem.eql(u8, context.span_text(ident.span()), name)) return child;
                }
            },
            else => {},
        }
    }

    return null;
}

fn script_declarator_value(context: *const Context, statement: View, name: []const u8) ?View {
    assert(statement == .javascript);
    assert(name.len > 0);

    var declarators = statement.javascript.children_of(.variable_declarator);

    for (0..@min(declarators.remaining, member_scan_max)) |_| {
        const inner = declarators.next() orelse return null;
        const held: View = .{ .javascript = inner };
        const declaration = held.as_declaration() orelse continue;
        const position = declaration.name_token() orelse continue;
        if (!std.mem.eql(u8, context.front_text(position), name)) continue;
        return declaration.value();
    }

    return null;
}

fn script_object_member_target(context: *const Context, object: View, name: []const u8) ?View {
    assert(object == .javascript);
    assert(name.len > 0);

    var children = object.children();

    for (0..@min(children.remaining, member_scan_max)) |_| {
        const child = children.next() orelse return null;

        if (child.category() == .function) {
            const position = child.name_token() orelse continue;
            if (!std.mem.eql(u8, context.front_text(position), name)) continue;
            if (is_an_accessor(context, child)) return null;
            return child;
        }

        if (child.javascript.kind() == .pair) {
            const key = child.javascript.child_first() orelse continue;
            if (!std.mem.eql(u8, context.span_text(key.span()), name)) continue;

            const value = child.javascript.child_at(1) orelse return null;

            return .{ .javascript = value };
        }
    }

    return null;
}

fn is_zig_field_access(view: View) bool {
    assert(view.index() < view.node_count());

    const found = switch (view) {
        .zig => |held| held.kind() == .field_access,
        .go, .javascript, .odin, .python, .rust => false,
    };

    if (found) assert(view == .zig);

    return found;
}

fn zig_field_access_target(context: *const Context, access: View) ?View {
    assert(is_zig_field_access(access));
    assert(access.span().end() <= context.source.len);

    var fields: [alias_step_max][]const u8 = undefined;
    var field_count: u32 = 0;
    var base = access;

    for (0..alias_step_max) |_| {
        if (is_zig_field_access(base)) {
            const member_position = base.zig.positions_of(.identifier).last() orelse return null;

            fields[field_count] = context.front_text(member_position);
            field_count += 1;
            base = base.child_first() orelse return null;

            continue;
        }

        if (is_a_group(base)) {
            base = base.child_first() orelse return null;

            continue;
        }

        break;
    }

    if (field_count == 0) return null;
    if (is_zig_field_access(base)) return null;

    var container = zig_resolve_container(context, base) orelse return null;

    for (0..field_count) |step| {
        const name = fields[field_count - 1 - step];
        const member = zig_container_member(context, container, name) orelse return null;
        if (step + 1 == field_count) return member;

        container = zig_resolve_container(context, member) orelse return null;
    }

    return null;
}

fn zig_resolve_container(context: *const Context, value: View) ?View {
    assert(value.span().end() <= context.source.len);
    assert(value.index() < context.front.node_count());

    var current = value;

    for (0..alias_step_max) |_| {
        if (current.category() == .@"struct") return current;
        if (current.category() == .file) return current;

        if (current == .zig) {
            if (current.zig.kind() == .builtin_call) {
                if (!opens_with(context, current, type_own_builtin)) return null;

                return zig_enclosing_container(current);
            }
        }

        if (current.category() == .name) {
            current = bound_value_of(context, current) orelse return null;

            continue;
        }

        if (is_a_group(current)) {
            current = current.child_first() orelse return null;

            continue;
        }

        return null;
    }

    return null;
}

fn zig_enclosing_container(view: View) ?View {
    assert(view.index() < view.node_count());

    var ancestors = view.ancestors();

    assert(ancestors.remaining < view.node_count());

    for (0..ancestors.remaining) |_| {
        const ancestor = ancestors.next() orelse return null;
        if (ancestor.category() == .@"struct") return ancestor;
        if (ancestor.category() == .file) return ancestor;
    }

    return null;
}

fn zig_container_member(context: *const Context, container: View, name: []const u8) ?View {
    assert(name.len > 0);
    assert(container.category() == .@"struct" or container.category() == .file);

    var children = container.children();

    for (0..children.remaining) |_| {
        const child = children.next() orelse break;

        if (child.category() == .function) {
            const position = child.name_token() orelse continue;
            if (std.mem.eql(u8, context.front_text(position), name)) return child;

            continue;
        }

        if (shape.is_a_prototype(child)) {
            const position = child.zig.token_first(.identifier) orelse continue;
            if (std.mem.eql(u8, context.front_text(position), name)) return child;

            continue;
        }

        const declaration = child.as_declaration() orelse continue;
        const position = declaration.name_token() orelse continue;
        if (!std.mem.eql(u8, context.front_text(position), name)) continue;
        return declaration.value();
    }

    return null;
}

fn binds_a_function(context: *const Context, name: View) bool {
    assert(name.category() == .name);

    const index = shape.binding_of(context, name.span()) orelse return false;
    const bindings = context.front.bindings();

    assert(index < bindings.count());

    return bindings.at(index).class == .function;
}

fn bound_member_of(context: *const Context, view: View) ?Member {
    assert(view.span().end() <= context.source.len);

    const declaration = view.as_declaration() orelse return null;
    const named = view.name_token() orelse return null;
    const name = context.front_text(named);

    if (names_a_special_method(context, name)) return .method;

    const value = declaration.value() orelse return .field;

    assert(value.index() > view.index());

    if (is_enum_value_generator(context, view)) return null;

    if (declaration.type_of()) |annotation| {
        if (spells_a_type_alias(context, annotation)) return .type_nested;
    }

    if (names_a_function(context, value)) return .method;
    if (wraps_a_method(context, value)) return .method;
    if (declaration.type_of() != null) return .field;
    if (names_a_class_alias(context, name, value)) return .type_nested;
    if (reads_another_class(context, value)) return null;
    if (aliases_external_imported(context, value)) return null;
    return .field;
}

fn aliases_external_imported(context: *const Context, value: View) bool {
    assert(value.span().end() <= context.source.len);
    assert(value.index() < context.front.node_count());

    var held = value;

    for (0..alias_step_max) |_| {
        if (is_a_group(held)) {
            held = held.child_first() orelse return false;

            continue;
        }

        if (held.category() == .name) {
            const index = shape.binding_of(context, held.span()) orelse return false;
            const binding = context.front.bindings().at(index);

            if (binding.class == .import) {
                const trimmed = naming.trimmed_underscores(context.span_text(held.span()));
                return !shape.names_a_type(context, trimmed);
            }

            held = bound_value_of(context, held) orelse return false;

            continue;
        }

        return reads_an_imported_member(context, held);
    }

    return false;
}

fn reads_an_imported_member(context: *const Context, value: View) bool {
    assert(value.span().end() <= context.source.len);
    assert(value.index() < context.front.node_count());

    const tokens = context.tokens_in(value.span());
    if (tokens.len < 3) return false;
    if (tokens.len % 2 == 0) return false;

    for (tokens, 0..) |token, index| {
        if (index % 2 == 0) {
            if (token.kind != .identifier) return false;
        } else {
            if (!token.is_punctuation(.dot)) return false;
        }
    }

    const last = naming.trimmed_underscores(context.text(tokens[tokens.len - 1]));
    if (shape.names_a_type(context, last)) return false;

    const index = shape.binding_of(context, tokens[0].span()) orelse return false;
    return context.front.bindings().at(index).class == .import;
}

fn names_a_class_alias(context: *const Context, name: []const u8, value: View) bool {
    assert(name.len > 0);
    assert(value.span().end() <= context.source.len);

    if (!is_title_case(name)) return false;

    var held = value;

    for (0..alias_step_max) |_| {
        if (!is_a_group(held)) break;

        held = held.child_first() orelse return false;
    }

    if (held.category() == .name) return binds_a_class(context, held);
    return reads_an_imported_or_declared_class(context, held);
}

fn binds_a_class(context: *const Context, name: View) bool {
    assert(name.category() == .name);
    assert(name.span().end() <= context.source.len);

    var held = name;

    for (0..alias_step_max) |_| {
        const index = shape.binding_of(context, held.span()) orelse return false;
        const binding = context.front.bindings().at(index);

        switch (binding.class) {
            .type => return true,
            .import => return is_title_case(context.span_text(held.span())),
            else => {},
        }

        if (binding.node >= context.front.node_count()) return false;

        const declaration = context.view(binding.node).as_declaration() orelse return false;
        const next = declaration.value() orelse return false;
        if (next.category() != .name) return false;

        held = next;
    }

    return false;
}

fn reads_an_imported_or_declared_class(context: *const Context, value: View) bool {
    assert(value.span().end() <= context.source.len);
    assert(value.index() < context.front.node_count());

    const tokens = context.tokens_in(value.span());
    if (tokens.len < 3) return false;
    if (tokens.len % 2 == 0) return false;

    for (tokens, 0..) |token, index| {
        if (index % 2 == 0) {
            if (token.kind != .identifier) return false;
        } else {
            if (!token.is_punctuation(.dot)) return false;
        }
    }

    const last = context.text(tokens[tokens.len - 1]);
    if (!is_title_case(last)) return false;

    const index = shape.binding_of(context, tokens[0].span()) orelse return false;
    const class = context.front.bindings().at(index).class;

    return class == .import or class == .type;
}

fn is_title_case(name: []const u8) bool {
    assert(name.len <= std.math.maxInt(u32));

    const trimmed = naming.trimmed_underscores(name);
    if (trimmed.len < 2) return false;
    if (!std.ascii.isUpper(trimmed[0])) return false;

    assert(trimmed.len <= name.len);

    for (trimmed[1..]) |byte| {
        if (std.ascii.isLower(byte)) return true;
    }

    return false;
}

fn names_a_special_method(context: *const Context, name: []const u8) bool {
    assert(name.len > 0);
    assert(name.len <= context.source.len);

    if (!support.names_the_data_model(context, name)) return false;
    return scan.word_listed(context.conventions.member_method_names, name);
}

fn spells_a_type_alias(context: *const Context, annotation: View) bool {
    assert(annotation.span().end() <= context.source.len);

    const tokens = context.tokens_in(annotation.span());
    if (tokens.len == 0) return false;

    const last = tokens[tokens.len - 1];

    assert(last.end() <= annotation.span().end());

    return std.mem.eql(u8, context.text(last), type_alias_annotation);
}

fn wraps_a_method(context: *const Context, value: View) bool {
    assert(value.span().end() <= context.source.len);

    const call = value.as_call() orelse return false;
    const callee = call.name_token() orelse return false;
    const name = context.front_text(callee);

    assert(name.len > 0);

    return scan.word_listed(context.conventions.member_method_wrapper_names, name);
}

fn reads_another_class(context: *const Context, value: View) bool {
    assert(value.span().end() <= context.source.len);

    const tokens = context.tokens_in(value.span());
    if (tokens.len < 3) return false;
    if (tokens.len % 2 == 0) return false;

    for (tokens, 0..) |token, index| {
        if (index % 2 == 0) {
            if (token.kind != .identifier) return false;
        } else {
            if (!token.is_punctuation(.dot)) return false;
        }
    }

    const class = context.text(tokens[tokens.len - 3]);
    const member = context.text(tokens[tokens.len - 1]);

    assert(class.len > 0);
    assert(member.len > 0);

    if (shape.names_a_type(context, naming.trimmed_underscores(member))) return false;
    if (support.is_primitive_type(context, class)) return true;
    return shape.names_a_type(context, naming.trimmed_underscores(class));
}

fn expect_one(language: scylla.Language, source: []const u8, wanted: ?[]const u8) !void {
    assert(languages.linted_set.contains(language));
    assert(source.len > 0);

    if (wanted) |text| assert(text.len > 0);

    var findings = try testing.analyze(@This(), language, source);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), findings.count());

    if (wanted) |text| try std.testing.expect(std.mem.find(u8, findings.message(0), text) != null);
}

test "TIGER-494 an enum value generator bound by an assignment has no rank" {
    const head = "from enum import Enum, auto\n\n\ndef upper(name, start, count, last):\n" ++
        "    return name.upper()\n\n\n";

    const lambda = head ++ "class Country(Enum):\n" ++
        "    _generate_next_value_ = lambda name, start, count, last: name\n    CA = auto()\n";

    const wrapped = head ++ "class Country(Enum):\n" ++
        "    _generate_next_value_ = staticmethod(upper)\n    CA = auto()\n";

    const plain = head ++ "class Country:\n" ++
        "    _generate_next_value_ = lambda name, start, count, last: name\n    CA = auto()\n";

    try testing.expect_quiet(@This(), .python, lambda);
    try testing.expect_quiet(@This(), .python, wrapped);
    try testing.expect_anchors(@This(), .python, plain, &.{.{ 10, 5 }});
}

test "TIGER-1799 an alias of a module alias of a function ranks as a method" {
    const head = "def load(self):\n    return 1\n\n\nfirst = load\nlimit, second = 3, load\n" ++
        "third = second\n\n\nclass Box:\n    def run(self):\n        return 1\n\n";

    try testing.expect_quiet(@This(), .python, head ++ "    total = first\n");
    try testing.expect_quiet(@This(), .python, head ++ "    total: Callable = first\n");
    try testing.expect_quiet(@This(), .python, head ++ "    total = third\n");
    try testing.expect_anchors(@This(), .python, head ++ "    total = limit\n", &.{.{ 14, 5 }});
}

test "a zig container reports a field after a method" {
    const source = "const Point = struct {\n    pub fn zero() u32 {\n        return 0;\n" ++
        "}\n\n    x: u32,\n};\n";

    try expect_one(.zig, source, "a field comes after");
}

test "a zig container in order is quiet" {
    const source = "const Point = struct {\n    x: u32,\n\n    const Inner = struct {\n" ++
        "y: u32,\n    };\n\n    pub fn zero() u32 {\n        return 0;\n    }\n};\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "a rust impl reports a constant after a method" {
    const source = "impl Reader {\n    fn read(&self) -> u32 {\n        0\n    }\n\n" ++
        "const WIDTH: u32 = 1;\n}\n";

    try expect_one(.rust, source, null);
}

test "a rust struct body is out of scope" {
    try testing.expect_quiet(@This(), .rust, "struct Reader {\n    first: u32,\n}\n");
}

test "a python class reports a field after a method" {
    const source = "class Store:\n    def read(self):\n        return self.limit\n\n" ++
        "    limit = 4\n";

    try expect_one(.python, source, "a field comes after");
}

test "a python class in order is quiet" {
    const source = "class Store:\n    limit = 4\n\n    def read(self):\n" ++
        "        return self.limit\n";

    try testing.expect_quiet(@This(), .python, source);
}

test "a python name bound to a method the class declares is a method" {
    const alias = "class Flag:\n    def configure(self):\n        return 1\n\n" ++
        "    config = configure\n    __eq__ = __ne__ = configure\n";

    const field = "class Flag:\n    def configure(self):\n        return 1\n\n" ++
        "    limit = configure_limit\n";

    try testing.expect_quiet(@This(), .python, alias);
    try expect_one(.python, field, "a field comes after");
}

test "a python assignment in a method is not a field" {
    const source = "class Store:\n    limit = 4\n\n    def read(self):\n        total = " ++
        "1\n        return total\n";

    try testing.expect_quiet(@This(), .python, source);
}

test "a go struct is out of scope" {
    try testing.expect_quiet(@This(), .go, "type Reader struct {\n\tfirst int\n}\n");
}

test "a rust associated type after a method is reported" {
    const source = "impl Reader {\n    fn read(&self) -> u32 {\n        0\n    }\n\n    type " ++
        "Item = u32;\n}\n";

    try expect_one(.rust, source, "a nested type comes after");
}

test "a zig enum is a container" {
    try expect_one(.zig, "const E = enum(u8) {\n    fn name() void {}\n    a,\n    b,\n};\n", null);
}

test "a zig constant is labelled as one" {
    const source = "const S = struct {\n    fn f() void {}\n\n    const max: u32 = 4;\n};\n";

    try expect_one(.zig, source, "a constant comes after");
}

test "a python nested class after a method is reported" {
    const source = "class Store:\n    def read(self):\n        return 1\n\n    class Inner:\n" ++
        "pass\n";

    try expect_one(.python, source, "a nested type comes after");
}

test "a typescript interface is a container" {
    const source = "interface Range {\n    read(): number;\n    start: number;\n}\n";

    try expect_one(.typescript, source, null);
}

test "a zig prototype without a body is a method" {
    const bare = "const A = struct {\n    extern fn ext() void;\n    a: u8,\n};\n";
    const linked = "const A = struct {\n    pub extern \"c\" fn ext() void;\n    a: u8,\n};\n";
    const ordered = "const A = struct {\n    a: u8,\n\n    extern fn ext() void;\n};\n";
    const typed = "const A = struct {\n    run: *const fn (u8) void,\n    a: u8,\n};\n";

    try expect_one(.zig, bare, "a field comes after a method");
    try expect_one(.zig, linked, "a field comes after a method");
    try testing.expect_quiet(@This(), .zig, ordered);
    try testing.expect_quiet(@This(), .zig, typed);
}

test "a zig constant bound to a function the file declares is a method" {
    const below = "const S = struct {\n    a: u8,\n\n    pub fn read(s: S) u8 {\n" ++
        "        return s.a;\n    }\n\n    pub const get = read;\n    pub const again = get;\n};\n";

    const above = "const S = struct {\n    pub const get = read;\n    a: u8,\n\n" ++
        "    pub fn read(s: S) u8 {\n        return s.a;\n    }\n};\n";

    const foreign = "const create = dispatch_create;\n\n" ++
        "extern \"c\" fn dispatch_create() void;\n\n" ++
        "const S = opaque {\n    pub fn run() void {}\n\n    pub const open = create;\n};\n";

    const selected = "const native = .windows;\n\nconst S = struct {\n    a: u8,\n\n" ++
        "    fn posix() void {}\n    fn windows() void {}\n\n    const run = switch (native) {\n" ++
        "        .windows => windows,\n        else => posix,\n    };\n" ++
        "    const halt = if (native == .windows) windows else posix;\n};\n";

    try testing.expect_quiet(@This(), .zig, below);
    try testing.expect_quiet(@This(), .zig, foreign);
    try testing.expect_quiet(@This(), .zig, selected);
    try expect_one(.zig, above, "a field comes after a method");
}

test "a zig constant bound to a value is a constant" {
    const value = "const limit = 4;\n\nconst S = struct {\n    a: u8,\n\n    fn f() void {}\n\n" ++
        "    const max = limit;\n};\n";

    const result = "const S = struct {\n    a: u8,\n\n    fn f() u8 {\n        return 1;\n" ++
        "    }\n\n    const max = f();\n};\n";

    const member = "const S = struct {\n    a: u8,\n\n    fn f() void {}\n\n" ++
        "    pub const add = Shared.add;\n};\n";

    const looped = "const S = struct {\n    a: u8,\n\n    fn f() void {}\n\n" ++
        "    const first = second;\n    const second = first;\n};\n";

    try expect_one(.zig, value, "a constant comes after a method");
    try expect_one(.zig, result, "a constant comes after a method");
    try expect_one(.zig, member, "a constant comes after a method");
    try expect_one(.zig, looped, "a constant comes after a method");
}

test "a zig variable is labelled as one" {
    const plain = "const S = struct {\n    a: u8,\n\n    pub fn f() void {}\n\n" ++
        "    var counter: u32 = 0;\n};\n";

    const threaded = "const S = struct {\n    a: u8,\n\n    pub fn f() void {}\n\n" ++
        "    pub threadlocal var counter: u32 = 0;\n};\n";

    const linked = "const S = struct {\n    a: u8,\n\n    pub fn f() void {}\n\n" ++
        "    extern \"c\" var counter: u32;\n};\n";

    const field = "const S = struct {\n    var counter: u32 = 0;\n\n    a: u8,\n};\n";

    try expect_one(.zig, plain, "a variable comes after a method");
    try expect_one(.zig, threaded, "a variable comes after a method");
    try expect_one(.zig, linked, "a variable comes after a method");
    try expect_one(.zig, field, "a field comes after a variable");
}

test "a zig test block is labelled as one" {
    const source = "const S = struct {\n    a: u8,\n\n    test \"held\" {}\n\n" ++
        "    const max = 4;\n};\n";

    try expect_one(.zig, source, "a constant comes after a test");
}

test "a zig file that declares a field is a container" {
    const field = "pub fn method() void {}\n\nheight: f32,\n";
    const constant = "height: f32,\n\npub fn method() void {}\n\nconst max = 4;\n";
    const nested = "const Inner = struct { a: u8 };\n\nheight: f32,\n";
    const plain = "pub fn method() void {}\n\nconst max = 4;\n";

    try expect_one(.zig, field, "a field comes after a method");
    try expect_one(.zig, constant, "a constant comes after a method");
    try expect_one(.zig, nested, "a field comes after a nested type");
    try testing.expect_quiet(@This(), .zig, plain);
}

test "a zig file's imports and the alias for its own type are no members" {
    const above = "const std = @import(\"std\");\nconst assert = std.debug.assert;\n" ++
        "const log = std.log.scoped(.trace);\nconst native = switch (std.target.os) {\n" ++
        "    .linux => @import(\"linux.zig\"),\n    else => @import(\"posix.zig\"),\n};\n" ++
        "pub const Tracer = @This();\n\nheight: f32,\n\nconst Inner = struct { a: u8 };\n\n" ++
        "pub fn init() Tracer {\n    return .{ .height = 1 };\n}\n";

    const below = "height: f32,\n\nconst Inner = struct { a: u8 };\nconst Tracer = @This();\n\n" ++
        "pub fn init() Tracer {\n    return .{ .height = 1 };\n}\n\n" ++
        "const assert = std.debug.assert;\nconst std = @import(\"std\");\n";

    const container = "const S = struct {\n    const Self" ++ " = @This();\n\n" ++
        "    height: f32,\n};\n";

    const compared = "const std = @import(\"std\");\n" ++
        "const is_linux = std.target.os == .linux;\n\nheight: f32,\n";

    try testing.expect_quiet(@This(), .zig, above);
    try testing.expect_quiet(@This(), .zig, below);
    try expect_one(.zig, container, "a field comes after a nested type");
    try expect_one(.zig, compared, "a field comes after a constant");
}

test "a zig file's test support is no member" {
    const reads = "const Store = @This();\n\nheight: f32,\n\npub fn read(store: Store) f32 {\n" ++
        "    return store.height;\n}\n\n";

    const unused = "const Sample = struct { height: f32 };\nconst height_sample: f32 = 1;\n" ++
        "var sample_count: u32 = 0;\n\nfn sample() Sample {\n    sample_count += 1;\n" ++
        "    return .{ .height = height_sample };\n}\n\n";

    const checked = "test \"a store reads its height\" {\n    _ = sample();\n}\n";
    const used = "pub fn first() f32 {\n    return sample().height;\n}\n";
    const public = "pub const Sample = struct { height: f32 };\n\n" ++
        "test \"a sample has a height\" {\n    _ = Sample;\n}\n";

    try testing.expect_quiet(@This(), .zig, reads ++ unused ++ checked);
    try expect_one(.zig, reads ++ unused ++ checked ++ used, "a nested type comes after a method");
    try expect_one(.zig, reads ++ public, "a nested type comes after a method");
}

test "a rust constant is found behind its visibility and its attributes" {
    const restricted = "impl Reader {\n    fn read(&self) -> u32 {\n        0\n    }\n\n" ++
        "    pub(crate) const WIDTH: u32 = 1;\n}\n";

    const attributed = "impl Reader {\n    fn read(&self) -> u32 {\n        0\n    }\n\n" ++
        "    #[cfg(test)]\n    const WIDTH: u32 = 1;\n}\n";

    try expect_one(.rust, restricted, "a constant comes after a method");
    try expect_one(.rust, attributed, "a constant comes after a method");
}

test "a python type statement is a nested type" {
    const alias = "class Store:\n    def read(self):\n        pass\n\n    type Alias = int\n";
    const field = "class Store:\n    type Alias = int\n    limit = 4\n";
    const spelled = "class Store:\n    def read(self):\n        pass\n\n" ++
        "    Alias: TypeAlias = int\n";
    const named = "class Store:\n    def read(self):\n        pass\n\n    type = 4\n";

    try expect_one(.python, alias, "a nested type comes after a method");
    try expect_one(.python, field, "a field comes after a nested type");
    try expect_one(.python, spelled, "a nested type comes after a method");
    try expect_one(.python, named, "a field comes after a method");
}

test "a python binding that makes a method is a method" {
    const wrapped = "class Store:\n    def read(self):\n        return 1\n\n" ++
        "    __class_getitem__ = classmethod(GenericAlias)\n    other = staticmethod(outside)\n" ++
        "    size = property(lambda self: 1)\n    half = functools.partialmethod(outside, 2)\n";

    const disabled = "class Store:\n    def read(self):\n        return 1\n\n" ++
        "    __hash__ = None\n    __reversed__: ClassVar[None]\n    __ne__ = object.__ne__\n" ++
        "    __add__ = make_operator(\"add\")\n";

    const written = "class Store:\n    def read(self):\n        return 1\n\n" ++
        "    handler = lambda self: 1\n";

    const outside = "def outside(self):\n    return 1\n\n\nclass Store:\n    def read(self):\n" ++
        "        return 1\n\n    run = outside\n";

    const field = "class Store:\n    size = property(read)\n    limit = 4\n";

    try testing.expect_quiet(@This(), .python, wrapped);
    try testing.expect_quiet(@This(), .python, disabled);
    try testing.expect_quiet(@This(), .python, written);
    try testing.expect_quiet(@This(), .python, outside);
    try expect_one(.python, field, "a field comes after a method");
}

test "a python binding that holds a value is a field" {
    const slots = "class Store:\n    def read(self):\n        return 1\n\n    __slots__ = ()\n";
    const module = "class Store:\n    def read(self):\n        return 1\n\n" ++
        "    unlink = os.unlink\n";
    const member = "class Store:\n    def read(self):\n        return 1\n\n    mode = Mode.OPEN\n";

    const annotated = "class Store:\n    def read(self):\n        return 1\n\n" ++
        "    limit: int = 4\n";

    const unpacked = "class Store:\n    def read(self):\n        return 1\n\n    [a, b] = 1, 2\n";

    try expect_one(.python, slots, "a field comes after a method");
    try expect_one(.python, module, "a field comes after a method");
    try expect_one(.python, member, "a field comes after a method");
    try expect_one(.python, annotated, "a field comes after a method");
    try expect_one(.python, unpacked, "a field comes after a method");
}

test "a python binding read from another class has no rank" {
    const dotted = "class Store:\n    def read(self):\n        return 1\n\n" ++
        "    forget = tkinter.PanedWindow.forget\n    translate = str.maketrans\n" ++
        "    _pad = _Mixin._pad\n";

    try testing.expect_quiet(@This(), .python, dotted);
}

test "a python field that reads a name the body binds below the fields stays below it" {
    const choices = "class Order(models.Model):\n    class Status(models.TextChoices):\n" ++
        "        OPEN = 'open', 'Open'\n\n" ++
        "    status = models.CharField(choices=Status.choices)\n" ++
        "    other = models.CharField(choices=status.choices)\n" ++
        "    held: Status = None\n    listed = [value for value in Status]\n";

    const method = "class Upload(models.Model):\n    def path_of(self, name):\n" ++
        "        return name\n\n    image = models.ImageField(upload_to=path_of)\n" ++
        "    config = dict(path=path_of)\n\n    @property\n    def size(self):\n" ++
        "        return 1\n\n    get_size = size.fget\n";

    const free = "class Order(models.Model):\n    class Status(models.TextChoices):\n" ++
        "        OPEN = 'open', 'Open'\n\n" ++
        "    status = models.CharField(choices=Status.choices)\n" ++
        "    name = models.CharField(max_length=20)\n";

    const deferred = "class Order(models.Model):\n    class Status(models.TextChoices):\n" ++
        "        OPEN = 'open', 'Open'\n\n    status = Field(default=lambda: Status.OPEN)\n";

    const early = "class Order(models.Model):\n    base = 4\n\n    class Status:\n" ++
        "        pass\n\n    limit = base + 1\n";

    try testing.expect_quiet(@This(), .python, choices);
    try testing.expect_quiet(@This(), .python, method);
    try expect_one(.python, free, "a field comes after a nested type");
    try expect_one(.python, deferred, "a field comes after a nested type");
    try expect_one(.python, early, "a field comes after a nested type");
}

test "a python stub orders the fields its annotations read" {
    const source = "class Order:\n    class Status: ...\n\n    status: Status\n";
    var findings = try testing.analyze_stub(@This(), source);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
}

test "a script property that holds a function is a method" {
    const written = "class Shape {\n    area() {}\n    static create = (side) => side;\n" ++
        "    scale = function () {};\n}\n";

    const named = "function outside() {}\n\nclass Shape {\n    area() {}\n" ++
        "    static create = outside;\n}\n";

    const field = "class Shape {\n    create = () => {};\n    name = \"x\";\n}\n";

    try testing.expect_quiet(@This(), .javascript, written);
    try testing.expect_quiet(@This(), .typescript, written);
    try testing.expect_quiet(@This(), .javascript, named);
    try expect_one(.javascript, field, "a field comes after a method");
}

test "a script property that reads a method of its class is a second name for it" {
    const alias = "class Shape {\n    area() {}\n    async grow() {}\n    size = this.area;\n" ++
        "    widen = (this.grow);\n    static make() {}\n    static create = this.make;\n}\n";

    const value = "class Shape {\n    side = 4;\n    area() {}\n    size = this.side;\n}\n";
    const getter = "class Shape {\n    get area() {}\n    size = this.area;\n}\n";
    const result = "class Shape {\n    area() {}\n    size = this.area();\n}\n";
    const inherited = "class Shape {\n    area() {}\n    size = this.volume;\n}\n";
    const other = "class Shape {\n    area() {}\n    size = options.area;\n}\n";

    try testing.expect_quiet(@This(), .javascript, alias);
    try testing.expect_quiet(@This(), .typescript, alias);
    try expect_one(.javascript, value, "a field comes after a method");
    try expect_one(.javascript, getter, "a field comes after a method");
    try expect_one(.javascript, result, "a field comes after a method");
    try expect_one(.javascript, inherited, "a field comes after a method");
    try expect_one(.javascript, other, "a field comes after a method");
}

test "a python subscript or attribute target in a class body has no rank" {
    const source = "class Store:\n    state = [1]\n\n    def read(self):\n        return 1\n\n" ++
        "    state[0] = 2\n    read.limit = 4\n";

    try testing.expect_quiet(@This(), .python, source);
}

test "a typescript interface property is a field whatever its modifiers" {
    const frozen = "interface Range {\n    read(): number;\n    readonly start: number;\n}\n";
    const optional = "interface Range {\n    read(): number;\n    start?: number;\n}\n";
    const quoted = "interface Range {\n    read(): number;\n    \"start\": number;\n}\n";
    const indexed = "interface Range {\n    read(): number;\n    [key: string]: unknown;\n}\n";

    try expect_one(.typescript, frozen, "a field comes after a method");
    try expect_one(.typescript, optional, "a field comes after a method");
    try expect_one(.typescript, quoted, "a field comes after a method");
    try testing.expect_quiet(@This(), .typescript, indexed);
}

test "an uppercase zig constant that holds a value is named a constant" {
    const sources = [_][]const u8{
        "const Held = struct {\n    fn run() void {}\n    const MASK = 0xfc;\n};\n",
        "const BITS = 249;\nconst Held = struct {\n    fn run() void {}\n" ++
            "    const COUNT = BITS;\n};\n",
        "const Held = struct {\n    fn run() void {}\n" ++
            "    const MAGIC: *const [4:0]u8 = \"four\";\n};\n",
    };

    for (sources) |source| try expect_one(.zig, source, "a constant comes after a method");
}

test "an uppercase zig constant that may hold a type is named a nested type" {
    const sources = [_][]const u8{
        "const Held = struct {\n    fn run() void {}\n    const DWORD = u32;\n};\n",
        "const Held = struct {\n    fn run() void {}\n    const Index: type = u32;\n};\n",
        "const Held = struct {\n    fn run() void {}\n    const Slice = []const u8;\n};\n",
        "const Held = struct {\n    fn run() void {}\n    const Error = error{Full};\n};\n",
    };

    for (sources) |source| try expect_one(.zig, source, "a nested type comes after a method");
}

test "a zig constant bound through field access to a file function is a method" {
    const sibling_type = "const BindingKind = enum {\n    local,\n\n" ++
        "    pub fn class_of(kind: BindingKind) u8 {\n        return @" ++
        "intFromEnum(kind);\n" ++
        "    }\n};\n\nconst Store = struct {\n    a: u8,\n\n    fn run() void {}\n\n" ++
        "    pub const class_of = BindingKind.class_of;\n};\n";

    const through_this = "const Store = @This();\n\nheight: f32,\n\n" ++
        "pub fn read(store: Store) f32 {\n    return store.height;\n}\n\n" ++
        "pub const get = Store.read;\n";

    const imported = "const shared = @import(\"shared.zig\");\n\nconst S = struct {\n" ++
        "    a: u8,\n\n    fn f() void {}\n\n    pub const add = shared.add;\n};\n";

    const sibling_constant = "const Shared = struct {\n    pub const limit = 4;\n};\n\n" ++
        "const S = struct {\n    a: u8,\n\n    fn f() void {}\n\n" ++
        "    pub const max = Shared.limit;\n};\n";

    try testing.expect_quiet(@This(), .zig, sibling_type);
    try testing.expect_quiet(@This(), .zig, through_this);
    try testing.expect_quiet(@This(), .zig, imported);
    try expect_one(.zig, sibling_constant, "a constant comes after a method");
}

test "a python enum _generate_next_value_ method above members is quiet" {
    const allowed = "from enum import Enum, auto\n\nclass Country(Enum):\n" ++
        "    def _generate_next_value_(name, start, count, last_values):\n" ++
        "        return name.lower()\n\n    CA = auto()\n";

    const ordinary = "from enum import Enum, auto\n\nclass Country(Enum):\n" ++
        "    def label(self):\n        return self.name\n\n    CA = auto()\n";

    try testing.expect_quiet(@This(), .python, allowed);
    try expect_one(.python, ordinary, "a field comes after a method");
}

test "a python title case class alias ranks as a nested type" {
    const declared = "class DomainSpec:\n    pass\n\nclass Metric:\n" ++
        "    class Target:\n        pass\n\n    Domain = DomainSpec\n";

    const imported = "from specs import DomainSpec\n\nclass Metric:\n" ++
        "    class Target:\n        pass\n\n    Domain = DomainSpec\n";

    const trailed = "class DomainSpec:\n    pass\n\nclass Metric:\n" ++
        "    class Target:\n        pass\n\n    Domain = DomainSpec\n    limit = 4\n";

    try testing.expect_quiet(@This(), .python, declared);
    try testing.expect_quiet(@This(), .python, imported);
    try expect_one(.python, trailed, "a field comes after a nested type");
}

test "a python annotated binding holding a function is a method" {
    const lambda_member = "class Store:\n    def read(self):\n        return 1\n\n" ++
        "    total: Callable[..., int] = lambda self: 1\n";

    const file_fn = "def load(self):\n    return 1\n\nclass Store:\n" ++
        "    def read(self):\n        return 1\n\n    total: Callable[..., int] = load\n" ++
        "    make: Callable[..., int] = classmethod(load)\n";

    const field_after = "class Store:\n    total: Callable[..., int] = lambda self: 1\n" ++
        "    limit = 4\n";

    try testing.expect_quiet(@This(), .python, lambda_member);
    try testing.expect_quiet(@This(), .python, file_fn);
    try expect_one(.python, field_after, "a field comes after a method");
}

test "a zig alias from an import or comptime type parameter has no rank" {
    const imported_after_local = "const other = @import(\"other.zig\");\n\n" ++
        "const Local = struct {\n    pub fn open() void {}\n};\n\n" ++
        "const View = struct {\n    pub const open = Local.open;\n" ++
        "    pub const scroll = other.scroll;\n};\n";

    const comptime_host = "const Local = struct {\n    pub fn open() void {}\n};\n\n" ++
        "fn ViewType(comptime Host: type) type {\n    return struct {\n" ++
        "        pub const open = Local.open;\n        pub const scroll = Host.scroll;\n" ++
        "    };\n}\n";

    const typed_import = "const other = @import(\"other.zig\");\n\n" ++
        "const View = struct {\n    pub fn open() void {}\n" ++
        "    pub const count: u32 = other.count;\n};\n";

    const typed_parameter = "fn ViewType(comptime n: u32) type {\n    return struct {\n" ++
        "        pub fn open() void {}\n        pub const limit = n;\n    };\n}\n";

    try testing.expect_quiet(@This(), .zig, imported_after_local);
    try testing.expect_quiet(@This(), .zig, comptime_host);
    try expect_one(.zig, typed_import, "a constant comes after a method");
    try expect_one(.zig, typed_parameter, "a constant comes after a method");
}

test "a capitalized zig alias from an import or comptime type parameter is a nested type" {
    const imported_type = "const Ast = @import(\"Ast.zig\");\n\n" ++
        "const View = struct {\n    pub fn open() void {}\n" ++
        "    pub const Span = Ast.Span;\n};\n";

    const comptime_type = "fn ViewType(comptime Host: type) type {\n    return struct {\n" ++
        "        pub fn open() void {}\n        pub const Span = Host.Span;\n    };\n}\n";

    const before_field = "const Ast = @import(\"Ast.zig\");\n\n" ++
        "const View = struct {\n    pub const Span = Ast.Span;\n    x: u32,\n};\n";

    const file_header = "const Ast = @import(\"Ast.zig\");\nconst Span = Ast.Span;\n\nx: u32,\n";

    try expect_one(.zig, imported_type, "a nested type comes after a method");
    try expect_one(.zig, comptime_type, "a nested type comes after a method");
    try expect_one(.zig, before_field, "a field comes after a nested type");
    try testing.expect_quiet(@This(), .zig, file_header);
}

test "a python alias of a lowercase import has no rank" {
    const imported_alias = "from other import _scroll\n\n\ndef _open(self):\n    return 1\n\n\n" ++
        "class View:\n    open = _open\n    scroll = _scroll\n";

    const imported_attribute = "import other\n\n\ndef _open(self):\n    return 1\n\n\n" ++
        "class View:\n    open = _open\n    scroll = other.scroll\n";

    const imported_class = "from models import Order\n\n\nclass View:\n    def get(self):\n" ++
        "        return 1\n\n    model = Order\n";

    const local_constant = "limit = 4\n\n\ndef _open(self):\n    return 1\n\n\n" ++
        "class View:\n    open = _open\n    max_items = limit\n";

    try testing.expect_quiet(@This(), .python, imported_alias);
    try testing.expect_quiet(@This(), .python, imported_attribute);
    try expect_one(.python, imported_class, "a field comes after a method");
    try expect_one(.python, local_constant, "a field comes after a method");
}

test "a decorated script class holding a brace is still ordered" {
    const source = "declare function Component(options: object): ClassDecorator;\n" ++
        "declare function Injectable(): ClassDecorator;\n\n" ++
        "@Component({ selector: 'app-plain' })\nclass Plain {\n    run(): void {}\n" ++
        "    count = 0;\n}\n\n@Injectable()\nclass Bare {\n    run(): void {}\n" ++
        "    count = 0;\n}\n\n@Component({ selector: 'app-exported' })\n" ++
        "export class Exported {\n    run(): void {}\n    count = 0;\n}\n\n" ++
        "export @Component({ selector: 'app-after' }) class AfterExport {\n" ++
        "    run(): void {}\n    count = 0;\n}\n\n" ++
        "@Component({ selector: 'app-abstract' })\nabstract class Abstract {\n" ++
        "    run(): void {}\n    count = 0;\n}\n\n" ++
        "const Expression = @Component({ selector: 'app-expression' }) class {\n" ++
        "    run(): void {}\n    count = 0;\n};\n\n" ++
        "export { Plain, Bare, Abstract, Expression };\n";

    try testing.expect_anchors(@This(), .typescript, source, &.{
        .{ 7, 5 },
        .{ 13, 5 },
        .{ 19, 5 },
        .{ 24, 5 },
        .{ 30, 5 },
        .{ 35, 5 },
    });
}

test "a script field holding a cast, alias, field, class, or namespace function is a method" {
    const quiet = "function helper(): number {\n    return 1;\n}\n\n" ++
        "const arrowConst = () => 1;\nconst alias = helper;\n\n" ++
        "namespace Tools {\n    export const make = () => 1;\n}\n\n" ++
        "class Other {\n    static make(): number {\n        return 1;\n    }\n}\n\n" ++
        "class Cast {\n    run(): void {}\n    handle = (() => 1) as () => number;\n}\n\n" ++
        "class ThroughField {\n    run(): void {}\n    first = () => 1;\n" ++
        "    second = this.first;\n}\n\nclass ArrowName {\n    run(): void {}\n" ++
        "    call = arrowConst;\n}\n\nclass AliasName {\n    run(): void {}\n" ++
        "    call = alias;\n}\n\nclass OtherClass {\n    run(): void {}\n" ++
        "    call = Other.make;\n}\n\nclass OwnClass {\n" ++
        "    static make(): number {\n        return 1;\n    }\n" ++
        "    static create = OwnClass.make;\n}\n\nclass NamespaceMember {\n" ++
        "    run(): void {}\n    call = Tools.make;\n}\n";

    const missed = "class Missed {\n    private readonly compare = Missed.order;\n" ++
        "    private readonly size: number = 0;\n    static order(): number {\n" ++
        "        return 1;\n    }\n}\n";

    try testing.expect_quiet(@This(), .typescript, quiet);
    try testing.expect_anchors(@This(), .typescript, missed, &.{.{ 3, 5 }});
}

test "a typescript function-typed property or bound call field ranks as a field" {
    const source = "interface MethodFirst {\n    area(): number;\n" ++
        "    onChange: (value: string) => void;\n}\n\ninterface PropertyFirst {\n" ++
        "    onChange: (value: string) => void;\n    size: number;\n}\n\n" ++
        "class Bound {\n    run(): void {}\n    handle = this.run.bind(this);\n}\n";

    try testing.expect_anchors(@This(), .typescript, source, &.{
        .{ 3, 5 },
        .{ 13, 5 },
    });
}

test "an untyped script class field aliasing a lowercase import has no rank" {
    const source = "import * as t from '@babel/types';\n" ++
        "import { processEnv } from './process';\n\nclass Factory {\n" ++
        "    constructor() {}\n    createArrayLiteral = t.arrayExpression;\n}\n\n" ++
        "class Holder {\n    constructor() {}\n    environment = processEnv;\n" ++
        "    count = 0;\n}\n";

    const typed_or_upper = "import { Order, processEnv } from './process';\n\n" ++
        "class Typed {\n    constructor() {}\n    environment: object = processEnv;\n}\n\n" ++
        "class Model {\n    constructor() {}\n    order = Order;\n}\n";

    try testing.expect_anchors(@This(), .typescript, source, &.{.{ 12, 5 }});
    try testing.expect_anchors(@This(), .typescript, typed_or_upper, &.{
        .{ 5, 5 },
        .{ 10, 5 },
    });
}
