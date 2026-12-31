const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const assert_return_value_javascript = @import("assert_return_value_javascript.zig");
const scan = scylla.scan;
const Context = @import("../context.zig");
const JsView = scylla.javascript.View;
const PythonView = scylla.python.View;

pub const Alias = struct {
    arguments: []const u8,
    parameters: Parameters,
    value: []const u8,
};

const Parameters = struct {
    count: u32 = 0,
    defaults: [parameter_count_max]?[]const u8 = undefined,
    names: [parameter_count_max][]const u8 = undefined,

    fn push(parameters: *Parameters, name: []const u8, default: ?[]const u8) void {
        if (default) |spelled| assert(spelled.len > 0);
        assert(name.len > 0);
        assert(parameters.count <= parameter_count_max);

        if (parameters.count == parameter_count_max) return;

        for (parameters.names[0..parameters.count]) |held| {
            if (std.mem.eql(u8, held, name)) return;
        }

        parameters.defaults[parameters.count] = default;
        parameters.names[parameters.count] = name;
        parameters.count += 1;
    }
};

const default_none: ?[]const u8 = null;
const parameter_count_max: u32 = 16;
const python_variable_makers = [_][]const u8{ "ParamSpec", "TypeVar", "TypeVarTuple" };
const root_node: u32 = 0;

pub fn alias_of(context: *const Context, spelled: []const u8) ?Alias {
    assert(spelled.len <= std.math.maxInt(u32));

    const text = scan.trim_ascii(spelled);
    const opener: u8 = if (context.front.language == .python) '[' else '<';
    const open = std.mem.findScalar(u8, text, opener);
    const head = scan.trim_ascii(text[0 .. open orelse text.len]);
    if (head.len == 0) return null;

    var arguments: []const u8 = "";

    if (open) |start| {
        const closer: u8 = if (context.front.language == .python) ']' else '>';
        if (text[text.len - 1] != closer) return null;

        arguments = scan.trim_ascii(text[start + 1 .. text.len - 1]);
    }

    return switch (context.front.language) {
        .python => python_alias(context, &.{ .arguments = arguments, .head = head }),
        .typescript => typescript_alias(context, &.{ .arguments = arguments, .head = head }),
        .css, .go, .javascript, .markup, .odin, .rust, .zig => null,
    };
}

pub fn substituted(aliases: []const Alias, spelled: []const u8) []const u8 {
    assert(aliases.len <= std.math.maxInt(u32));
    assert(spelled.len <= std.math.maxInt(u32));

    var text = spelled;
    var remaining = aliases.len;

    for (0..aliases.len) |_| {
        remaining -= 1;

        const alias = &aliases[remaining];

        text = argument_for(alias, scan.trim_ascii(text)) orelse return text;
    }

    return text;
}

fn argument_for(alias: *const Alias, name: []const u8) ?[]const u8 {
    assert(alias.parameters.count <= parameter_count_max);

    const parameters = &alias.parameters;

    for (0..parameters.count) |index| {
        if (!std.mem.eql(u8, parameters.names[index], name)) continue;

        return argument_at(alias.arguments, @intCast(index)) orelse parameters.defaults[index];
    }

    return null;
}

fn argument_at(arguments: []const u8, ordinal: u32) ?[]const u8 {
    assert(arguments.len <= std.math.maxInt(u32));
    assert(ordinal < parameter_count_max);

    var depth: u32 = 0;
    var position: u32 = 0;
    var start: usize = 0;

    for (arguments, 0..) |byte, index| {
        switch (byte) {
            '(', '<', '[', '{' => depth += 1,
            ')', ']', '}' => depth -|= 1,
            '>' => {
                const arrow = index > 0 and arguments[index - 1] == '=';
                if (!arrow) depth -|= 1;
            },
            ',' => if (depth == 0) {
                if (position == ordinal) return scan.trim_ascii(arguments[start..index]);

                position += 1;
                start = index + 1;
            },
            else => {},
        }
    }

    if (position != ordinal) return null;

    const last = scan.trim_ascii(arguments[start..]);

    return if (last.len > 0) last else null;
}

fn typescript_alias(
    context: *const Context,
    options: *const struct { arguments: []const u8, head: []const u8 },
) ?Alias {
    assert(context.front.language == .typescript);
    assert(options.head.len > 0);

    var aliases = context.nodes().nodes_of(&.{ .category = .declaration, .name = options.head });

    for (0..context.front.node_count()) |_| {
        const held = aliases.next() orelse break;
        if (held != .javascript) continue;

        const node = held.javascript;
        if (node.kind() != .type_alias_declaration) continue;
        if (!assert_return_value_javascript.is_file_level_declaration(node)) continue;

        const name = node.child_first_of(.type_identifier) orelse continue;
        if (!std.mem.eql(u8, context.span_text(name.span()), options.head)) continue;

        const value = node.children().last() orelse return null;
        if (value.index() <= name.index()) return null;

        return .{
            .arguments = options.arguments,
            .parameters = typescript_parameters(context, node),
            .value = scan.trim_ascii(context.span_text(value.span())),
        };
    }

    return null;
}

fn typescript_parameters(context: *const Context, node: JsView) Parameters {
    assert(node.kind() == .type_alias_declaration);
    assert(node.span().end() <= context.source.len);

    var parameters: Parameters = .{};
    const list = node.child_first_of(.type_parameters) orelse return parameters;
    var children = list.children_of(.type_parameter);

    for (0..children.remaining) |_| {
        const child = children.next() orelse break;
        const name = child.child_first_of(.type_identifier) orelse continue;

        const default = if (child.child_first_of(.default_type)) |held| found: {
            const typed = held.child_first() orelse break :found null;

            break :found scan.trim_ascii(context.span_text(typed.span()));
        } else null;

        parameters.push(context.span_text(name.span()), default);
    }

    return parameters;
}

fn python_alias(
    context: *const Context,
    options: *const struct { arguments: []const u8, head: []const u8 },
) ?Alias {
    assert(context.front.language == .python);
    assert(options.head.len > 0);

    const node = python_declaration(context, options.head) orelse return null;

    if (node.kind() == .type_alias) {
        const value = node.children().last() orelse return null;

        return .{
            .arguments = options.arguments,
            .parameters = python_spelled_parameters(context, node),
            .value = scan.trim_ascii(context.span_text(value.span())),
        };
    }

    const assign = node.as_assign() orelse return null;
    const value = assign.value() orelse return null;

    return .{
        .arguments = options.arguments,
        .parameters = python_free_parameters(context, value),
        .value = scan.trim_ascii(context.span_text(value.span())),
    };
}

fn python_declaration(context: *const Context, name: []const u8) ?PythonView {
    assert(context.front.language == .python);
    assert(name.len > 0);

    var declarations = context.nodes().nodes_of(&.{
        .category = .declaration,
        .name = name,
        .place = .{ .parent = root_node },
    });

    for (0..context.front.node_count()) |_| {
        const child = declarations.next() orelse break;
        if (child != .python) continue;

        const node = child.python;

        if (node.kind() == .type_alias) {
            const named = node.child_first_of(.name_node) orelse continue;
            if (std.mem.eql(u8, context.span_text(named.span()), name)) return node;

            continue;
        }

        const assign = node.as_assign() orelse continue;
        if (assign.kind() == .aug_assign) continue;

        const target = node.child_first() orelse continue;
        if (target.kind() != .name_node) continue;
        if (std.mem.eql(u8, context.span_text(target.span()), name)) return node;
    }

    return null;
}

fn python_spelled_parameters(context: *const Context, node: PythonView) Parameters {
    assert(node.kind() == .type_alias);
    assert(node.span().end() <= context.source.len);

    var parameters: Parameters = .{};
    const list = node.child_first_of(.type_params) orelse return parameters;
    var children = list.children();

    for (0..children.remaining) |_| {
        const child = children.next() orelse break;
        const position = child.token_first(.identifier) orelse continue;

        parameters.push(context.front_text(position), default_none);
    }

    return parameters;
}

fn python_free_parameters(context: *const Context, value: PythonView) Parameters {
    assert(context.front.language == .python);
    assert(value.span().end() <= context.source.len);

    var parameters: Parameters = .{};
    const tokens = context.tokens_in(value.span());

    for (tokens, 0..) |token, index| {
        if (token.kind != .identifier) continue;

        if (index > 0) {
            if (tokens[index - 1].is_punctuation(.dot)) continue;
        }

        const name = context.text(token);

        if (python_type_variable(context, name)) parameters.push(name, default_none);
    }

    return parameters;
}

fn python_type_variable(context: *const Context, name: []const u8) bool {
    assert(context.front.language == .python);
    assert(name.len > 0);

    const node = python_declaration(context, name) orelse return false;
    const assign = node.as_assign() orelse return false;
    const value = assign.value() orelse return false;
    const text = context.span_text(value.span());
    const open = std.mem.findScalar(u8, text, '(') orelse return false;
    const callee = scan.trim_ascii(text[0..open]);
    const dot = std.mem.findScalarLast(u8, callee, '.');
    const suffix = if (dot) |at| callee[at + 1 ..] else callee;

    return scan.word_in(&python_variable_makers, suffix);
}
