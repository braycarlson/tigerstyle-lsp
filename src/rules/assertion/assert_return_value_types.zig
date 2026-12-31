const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const assert_return_value = @import("assert_return_value.zig");
const assert_return_value_captures = @import("assert_return_value_captures.zig");
const closed_types = @import("closed_types.zig");
const remote_domains = @import("remote_domains.zig");
const support = @import("../support.zig");
const scan = scylla.scan;
const Context = @import("../context.zig");
const Declaration = scylla.View.Declaration;
const Extent = NameUses.Extent;
const Function = scylla.View.Function;
const NameUses = @import("../name_uses.zig");
const Parameter = scylla.View.Parameter;
const Span = scylla.Span;
const Token = scylla.Token;
const View = scylla.View;

const Peel = union(enum) {
    deref,
    element,
    member: []const u8,
    unwrap,
};

const zig_closed_non_enum_words = [_][]const u8{ "anyerror", "bool", "noreturn", "void" };
const zig_peel_max: u32 = 4;

pub fn zig_expression_type(
    context: *const Context,
    function: Function,
    raw: []const Token,
) ?[]const u8 {
    assert(context.front.language == .zig);
    assert(function.view.span().end() <= context.source.len);
    assert(raw.len > 0);
    assert(raw.len <= context.tokens.len);

    var current = raw;
    var peels: [zig_peel_max]Peel = undefined;
    var peel_count: u32 = 0;

    for (0..assert_return_value.alias_depth_max) |_| {
        const core = zig_peel_postfix(context, current, &peels, &peel_count);
        if (core.len == 0) return null;

        if (zig_call_return_type(context, function, core)) |returned| {
            return apply_zig_peels(context, function, returned, peels[0..peel_count]);
        }

        if (core.len > assert_return_value.step_core_max) return null;

        const path = assert_return_value.parse_path(context, core) orelse return null;
        const head = path.segments[0];
        const target = core[0].span();

        if (zig_local_declaration_of(context, function, head, target)) |declaration| {
            if (zig_local_alias_tokens(
                context,
                declaration,
                path.count,
                &peels,
                &peel_count,
            )) |next| {
                current = next;

                continue;
            }

            const base = zig_local_base_type(context, function, declaration) orelse return null;

            return zig_apply_field_peels(context, function, base, &path, peels[0..peel_count]);
        }

        if (assert_return_value_captures.captured_by(context, core[0])) |captured| {
            if (captured.sliced) return null;
            if (!zig_push_capture(&captured, &path, &peels, &peel_count)) return null;

            current = captured.subject;

            continue;
        }

        if (zig_parameter_or_const_type(context, function, head)) |base| {
            return zig_apply_field_peels(context, function, base, &path, peels[0..peel_count]);
        }

        if (path.count == 2) {
            if (peel_count == 0) {
                if (is_closed_backing_type(context, function, head)) return head;
            }
        }

        return null;
    }

    return null;
}

fn zig_push_capture(
    captured: *const assert_return_value_captures.Captured,
    path: *const assert_return_value.Path,
    peels: *[zig_peel_max]Peel,
    peel_count: *u32,
) bool {
    assert(peel_count.* <= zig_peel_max);
    assert(path.count > 0);

    for (1..path.count) |offset| {
        if (peel_count.* == zig_peel_max) return false;

        peels[peel_count.*] = .{ .member = path.segments[path.count - offset] };
        peel_count.* += 1;
    }

    const points_whole = captured.pointer and path.count == 1;

    if (points_whole) {
        if (peel_count.* == 0) return false;
        if (peels[peel_count.* - 1] != .deref) return false;

        peel_count.* -= 1;
    }

    const peel: Peel = switch (captured.step) {
        .element => .element,
        .member => |name| .{ .member = name },
        .unwrap => .unwrap,
        .whole => return captured.subject.len > 0,
    };

    if (peel_count.* == zig_peel_max) return false;

    peels[peel_count.*] = peel;
    peel_count.* += 1;

    return captured.subject.len > 0;
}

fn zig_local_alias_tokens(
    context: *const Context,
    declaration: Declaration,
    path_count: u32,
    peels: *[zig_peel_max]Peel,
    peel_count: *u32,
) ?[]const Token {
    assert(context.front.language == .zig);
    assert(declaration.view.span().end() <= context.source.len);
    assert(path_count > 0);

    if (path_count != 1) return null;
    if (declaration.type_of() != null) return null;

    const value = declaration.value() orelse return null;
    const next = assert_return_value.unwrap_token_parens(context.tokens_in(value.span()));
    if (next.len == 0) return null;

    var depth: u32 = 0;

    for (next, 0..) |token, index| {
        if (token.opens_a_group_or_block()) depth += 1;
        if (token.closes_a_group_or_block()) depth -|= 1;
        if (depth > 0) continue;
        if (!std.mem.eql(u8, context.text(token), "orelse")) continue;
        if (index == 0) return null;
        if (peel_count.* == zig_peel_max) return null;

        peels[peel_count.*] = .unwrap;
        peel_count.* += 1;

        return next[0..index];
    }

    return next;
}

fn zig_apply_field_peels(
    context: *const Context,
    function: Function,
    base: []const u8,
    path: *const assert_return_value.Path,
    peels: []const Peel,
) ?[]const u8 {
    assert(function.view.span().end() <= context.source.len);
    assert(base.len > 0);
    assert(path.count > 0);
    assert(path.count <= assert_return_value.path_segment_count_max);
    assert(peels.len <= zig_peel_max);

    const field = zig_field_path_type(
        context,
        function,
        base,
        path.segments[1..path.count],
    ) orelse return null;

    return apply_zig_peels(context, function, field, peels);
}

fn zig_local_base_type(
    context: *const Context,
    function: Function,
    declaration: Declaration,
) ?[]const u8 {
    assert(context.front.language == .zig);
    assert(function.view.span().end() <= context.source.len);
    assert(declaration.view.span().end() <= context.source.len);

    if (declaration.type_of()) |type_view| {
        const text = scan.trim_ascii(context.span_text(type_view.span()));
        if (text.len == 0) return null;
        return text;
    }

    const value = declaration.value() orelse return null;
    const tokens = assert_return_value.unwrap_token_parens(context.tokens_in(value.span()));
    if (tokens.len != 1) return null;
    if (tokens[0].kind != .identifier) return null;

    return zig_parameter_or_const_type(context, function, context.text(tokens[0]));
}

fn zig_peel_postfix(
    context: *const Context,
    raw: []const Token,
    peels: *[zig_peel_max]Peel,
    peel_count: *u32,
) []const Token {
    assert(raw.len <= context.tokens.len);
    assert(peel_count.* <= zig_peel_max);

    var current = assert_return_value.unwrap_token_parens(raw);

    for (0..zig_peel_max) |_| {
        if (peel_count.* == zig_peel_max) break;
        if (current.len < 2) break;

        const last = current.len - 1;
        const text = context.text(current[last]);

        if (std.mem.eql(u8, text, ".*")) {
            peels[peel_count.*] = .deref;
            peel_count.* += 1;
            current = assert_return_value.unwrap_token_parens(current[0..last]);

            continue;
        }

        if (current.len >= 3) {
            if (current[last - 1].is_punctuation(.dot)) {
                if (std.mem.eql(u8, text, "*")) {
                    peels[peel_count.*] = .deref;
                    peel_count.* += 1;
                    current = assert_return_value.unwrap_token_parens(current[0 .. last - 1]);

                    continue;
                }

                if (std.mem.eql(u8, text, "?")) {
                    peels[peel_count.*] = .unwrap;
                    peel_count.* += 1;
                    current = assert_return_value.unwrap_token_parens(current[0 .. last - 1]);

                    continue;
                }
            }
        }

        break;
    }

    assert(current.len <= raw.len);

    return current;
}

fn zig_call_return_type(
    context: *const Context,
    function: Function,
    core: []const Token,
) ?[]const u8 {
    assert(core.len > 0);
    assert(function.view.span().end() <= context.source.len);

    if (!core[core.len - 1].is_punctuation(.paren_close)) return null;

    const first = core[0].span();
    const end = core[core.len - 1].end();

    for (context.front.nodes_in(.call, first)) |position| {
        const node = context.view(position);
        const span = node.span();
        if (span.offset != first.offset) continue;
        if (span.end() != end) continue;

        const call = node.as_call() orelse return null;

        if (remote_domains.returned_type_local(context, function, call)) |typed| return typed;

        const callee = call.callee() orelse return null;
        const record = context.tables.function_of(callee.text(context.source)) orelse return null;
        const target_fn = context.view(record.node).as_function() orelse return null;
        const returns = support.returns_span(context, target_fn) orelse return null;
        const text = scan.trim_ascii(context.span_text(returns));
        if (text.len == 0) return null;
        return text;
    }

    return null;
}

fn zig_local_declaration_of(
    context: *const Context,
    function: Function,
    name: []const u8,
    target: Span,
) ?Declaration {
    assert(name.len > 0);
    assert(function.view.span().end() <= context.source.len);
    assert(target.end() <= context.source.len);

    const block = assert_return_value.block_of(function) orelse return null;
    const outer = block.span();
    const extent = Extent.of(outer).clipped(.{ .before = target.offset });
    var declarations = context.uses().writes(context, name, extent);

    for (0..declarations.remaining()) |_| {
        const node = context.view(declarations.next_last() orelse break);
        if (node.index() <= block.index()) continue;
        if (!assert_return_value.covers(.{ .inner = node.span(), .outer = outer })) continue;

        const node_owner = context.function_at(node.span().offset);

        if (!assert_return_value.same_function(&.{
            .left = function.view,
            .right = node_owner,
        })) continue;

        const declaration = node.as_declaration() orelse continue;
        if (!assert_return_value.binds(context, declaration, name)) continue;

        const scope = assert_return_value.enclosing_scope(&.{ .block = block, .node = node });
        if (assert_return_value.covers(.{ .inner = target, .outer = scope.span() })) {
            return declaration;
        }
    }

    return null;
}

fn zig_parameter_or_const_type(
    context: *const Context,
    function: Function,
    name: []const u8,
) ?[]const u8 {
    assert(name.len > 0);
    assert(function.view.span().end() <= context.source.len);

    var parameters = function.parameters();

    for (0..scylla.limits.parameter_count_max + 1) |_| {
        const parameter = parameters.next() orelse break;
        const position = parameter.name orelse continue;
        if (!std.mem.eql(u8, context.front_text(position), name)) continue;

        const span = parameter.type_span orelse return null;
        const text = scan.trim_ascii(context.span_text(span));
        if (text.len == 0) return null;
        return text;
    }

    var current: ?View = function.view.parent();

    for (0..scylla.limits.parse_depth_max) |_| {
        const scope = current orelse return null;
        const is_scope = scope.parent() == null or scope.as_container() != null;

        if (is_scope) {
            var members = context.nodes().nodes_of(&.{
                .category = .declaration,
                .name = name,
                .place = .{ .parent = scope.index() },
            });

            for (0..context.front.node_count()) |_| {
                const member = members.next() orelse break;
                const declaration = member.as_declaration() orelse continue;
                const type_view = declaration.type_of() orelse return null;
                const text = scan.trim_ascii(context.span_text(type_view.span()));
                if (text.len == 0) return null;
                return text;
            }
        }

        current = scope.parent();
    }

    return null;
}

fn zig_field_path_type(
    context: *const Context,
    function: Function,
    base_type: []const u8,
    segments: []const []const u8,
) ?[]const u8 {
    assert(base_type.len > 0);
    assert(function.view.span().end() <= context.source.len);
    assert(segments.len <= assert_return_value.path_segment_count_max);

    var current = scan.trim_ascii(base_type);

    for (segments) |segment| {
        if (current.len == 0) return null;

        const derefed = strip_zig_pointer_type(current);
        if (derefed.len == 0) return null;

        const scope = member_scope(context, function.view, derefed) orelse
            return null;

        current = zig_struct_field_type(context, scope, segment) orelse return null;
    }

    if (current.len == 0) return null;
    return current;
}

fn member_scope(context: *const Context, function: View, typed: []const u8) ?View {
    assert(function.span().end() <= context.source.len);
    assert(typed.len > 0);

    if (remote_domains.struct_scope_local(context, function, typed)) |scope| return scope;

    return remote_domains.union_scope_of(&.local_of(context), function, typed);
}

fn zig_struct_field_type(context: *const Context, scope: View, name: []const u8) ?[]const u8 {
    assert(name.len > 0);
    assert(scope.span().end() <= context.source.len);

    var members = context.nodes().nodes_of(&.{
        .category = .declaration,
        .name = name,
        .place = .{ .parent = scope.index() },
    });

    for (0..context.front.node_count()) |_| {
        const node = members.next() orelse break;
        const field = node.as_field() orelse continue;
        const typed = field.type_of() orelse return null;
        const text = scan.trim_ascii(context.span_text(typed.span()));
        if (text.len == 0) return null;
        return text;
    }

    return null;
}

fn strip_zig_pointer_type(raw: []const u8) []const u8 {
    assert(raw.len <= std.math.maxInt(u32));

    var text = scan.trim_ascii(raw);
    if (text.len == 0) return text;
    if (text[0] != '*') return text;

    text = assert_return_value.trim_start(text[1..]);

    if (std.mem.startsWith(u8, text, "const ")) {
        text = assert_return_value.trim_start(text["const ".len..]);
    }

    assert(text.len <= raw.len);

    return text;
}

fn apply_zig_peels(
    context: *const Context,
    function: Function,
    raw: []const u8,
    peels: []const Peel,
) ?[]const u8 {
    assert(function.view.span().end() <= context.source.len);
    assert(raw.len <= std.math.maxInt(u32));
    assert(peels.len <= zig_peel_max);

    var text = scan.trim_ascii(raw);
    var cursor = peels.len;

    for (0..peels.len) |_| {
        cursor -= 1;

        if (text.len == 0) return null;

        switch (peels[cursor]) {
            .deref => {
                if (text[0] != '*') return null;

                text = strip_zig_pointer_type(text);
            },
            .element => text = remote_domains.slice_element(text) orelse return null,
            .member => |name| {
                text = zig_field_path_type(context, function, text, &.{name}) orelse closed: {
                    if (!is_closed_backing_type(context, function, text)) return null;

                    break :closed text;
                };
            },
            .unwrap => {
                if (text[0] != '?') return null;

                text = assert_return_value.trim_start(text[1..]);
            },
        }
    }

    if (text.len == 0) return null;
    return text;
}

pub fn is_closed_backing_type(context: *const Context, function: Function, raw: []const u8) bool {
    assert(context.front.language == .zig);
    assert(function.view.span().end() <= context.source.len);
    assert(raw.len <= context.source.len);

    const typed = scan.trim_ascii(raw);
    if (typed.len == 0) return false;
    if (typed[0] == '*') return false;
    if (typed[0] == '?') return false;
    if (std.mem.findScalar(u8, typed, '!') != null) return false;
    if (std.mem.find(u8, typed, "||") != null) return false;
    if (scan.word_in(&zig_closed_non_enum_words, typed)) return false;

    if (std.mem.startsWith(u8, typed, "error")) {
        const rest = scan.trim_ascii(typed["error".len..]);
        if (rest.len == 0) return false;
        if (rest[0] == '{') return false;
    }

    const parameter: Parameter = .{
        .default = null,
        .group = 0,
        .name = null,
        .node = function.view,
        .span = function.view.span(),
        .type_of = null,
        .type_span = null,
        .variadic = false,
    };

    return closed_types.names_a_closed_type(context, function, parameter, typed);
}
