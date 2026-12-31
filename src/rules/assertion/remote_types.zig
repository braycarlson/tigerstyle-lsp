const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const scan = scylla.scan;
const Context = @import("../context.zig");
const NamedNodes = @import("../../linter.zig").NamedNodes;
const member_index = @import("member_index.zig");
const unreachable_domains = @import("unreachable_domains.zig");
const Front = scylla.Front;
const Span = scylla.Span;
const Token = scylla.Token;
const View = scylla.View;
const token_index_at = unreachable_domains.token_index_at;
const is_name_path = unreachable_domains.is_name_path;
const parameter_count_max = scylla.limits.parameter_count_max;

pub const Held = struct {
    code_tokens: []const Token,
    context: *const Context,
    front: *const Front,
    local: bool,
    nodes: *const NamedNodes,
    path: []const u8,
    source: []const u8,

    pub fn local_of(context: *const Context) Held {
        assert(context.front.node_count() > 0);
        assert(context.source.len > 0);

        return .{
            .code_tokens = context.code_tokens,
            .context = context,
            .front = context.front,
            .local = true,
            .nodes = context.nodes(),
            .path = context.path,
            .source = context.source,
        };
    }

    pub fn branch_first(held: *const Held, branch: View) View {
        assert(branch.category() == .branch);

        return held.as_unreachable().branch_first(branch);
    }

    pub fn text_of(held: *const Held, token: Token) []const u8 {
        assert(token.end() <= held.source.len);
        assert(token.length > 0);

        return held.source[token.offset..token.end()];
    }

    pub fn code_text(held: *const Held, position: u32) []const u8 {
        assert(position < held.code_tokens.len);

        return held.text_of(held.code_tokens[position]);
    }

    pub fn token_text(held: *const Held, position: u32) []const u8 {
        const tokens = held.front.tokens();

        assert(position < tokens.len);

        return held.text_of(tokens[position]);
    }

    pub fn as_unreachable(held: *const Held) unreachable_domains.Held {
        assert(held.front.node_count() > 0);
        assert(held.source.len > 0);

        return .{
            .code_tokens = held.code_tokens,
            .enclosures = if (held.local) held.context.enclosures else null,
            .front = held.front,
            .nodes = held.nodes,
            .source = held.source,
        };
    }

    pub fn span_text(held: *const Held, span: Span) []const u8 {
        assert(span.end() <= held.source.len);
        assert(span.offset <= span.end());

        return held.source[span.offset..span.end()];
    }
};

pub const Holders = struct {
    category: View.Category,
    current: ?View,
    offset_min: u32,
    remaining: u32,

    pub fn next(holders: *Holders) ?View {
        assert(holders.category != .other);

        const held = holders.current orelse return null;
        if (held.span().offset < holders.offset_min) return null;

        holders.current = held.ancestor_of(holders.category);

        return held;
    }
};

pub const Range = struct {
    high: i256,
    low: i256,
};

pub const Judging = struct {
    arithmetic_total: bool,
    fields_readable: bool,
    records_released: bool,
    scalar: bool,
    store_total: bool,
    typed: []const u8,
};

const ArrayType = struct {
    element: []const u8,
    length: u64,
};

const type_alias_max: u32 = 4;
const scope_depth_max = scylla.limits.parse_depth_max;
pub const declaration_scan_max: u32 = 16;
pub const depth_max: u32 = 16;
pub const extern_word = "extern";
pub const field_depth_max: u32 = 8;
pub const float_types = [_][]const u8{ "comptime_float", "f128", "f16", "f32", "f64", "f80" };
pub const root_node: u32 = 0;
pub const this_call = "@This()";

const c_integer_types = [_][]const u8{
    "c_char",
    "c_int",
    "c_long",
    "c_longlong",
    "c_short",
    "c_uint",
    "c_ulong",
    "c_ulonglong",
    "c_ushort",
};

const list_slices = [_][]const u8{
    "[]u8",
    "[]u16",
    "[]u32",
    "[]u64",
    "[]usize",
    "[]i32",
    "[]i64",
    "[]f32",
    "[]f64",
    "[]bool",
    "[][]const u8",
    "[][]u8",
};

const list_types = [_][]const u8{
    "std.ArrayList(",
    "std.ArrayListUnmanaged(",
    "std.array_list.Aligned(",
    "std.array_list.Managed(",
};

pub fn enclosing_scope(view: View) u32 {
    assert(view.index() < view.node_count());

    var current: ?View = view;

    for (0..scope_depth_max) |_| {
        const node = current orelse return root_node;
        const above = node.parent();

        if (opens_a_scope(node, above)) return node.index();

        current = above;
    }

    return root_node;
}

pub fn member_function(held: *const Held, scope: View, name: []const u8) ?View {
    assert(name.len > 0);
    assert(scope.span().end() <= held.source.len);

    switch (member_index.member_named(held.front, scope, name)) {
        .absent => return null,
        .node => |node| {
            if (node.as_function() != null) return node;
            if (node.as_declaration() != null) return null;
        },
        .unindexed => {},
    }

    return held.nodes.first(&.{
        .category = .function,
        .name = name,
        .place = .{ .parent = scope.index() },
        .spelling = .unquoted,
    });
}

pub fn member_value(held: *const Held, scope: View, name: []const u8) ?View {
    assert(name.len > 0);
    assert(scope.span().end() <= held.source.len);

    switch (member_index.member_named(held.front, scope, name)) {
        .absent => return null,
        .node => |node| {
            if (node.as_declaration()) |declaration| return declaration.value();
            if (node.as_function() != null) return null;
        },
        .unindexed => {},
    }

    const declaration = declaration_in(held, scope, name) orelse return null;

    return declaration.value();
}

fn declaration_in(held: *const Held, scope: View, name: []const u8) ?View.Declaration {
    assert(name.len > 0);
    assert(scope.span().end() <= held.source.len);

    var members = held.nodes.nodes_of(&.{
        .category = .declaration,
        .name = name,
        .place = .{ .parent = scope.index() },
    });

    for (0..held.front.node_count()) |_| {
        const node = members.next() orelse break;
        if (node.as_declaration()) |declaration| return declaration;
    }

    return null;
}

pub fn member_field_type(held: *const Held, scope: View, name: []const u8) ?[]const u8 {
    assert(name.len > 0);
    assert(scope.span().end() <= held.source.len);

    var members = held.nodes.nodes_of(&.{
        .category = .declaration,
        .name = name,
        .place = .{ .parent = scope.index() },
    });

    for (0..held.front.node_count()) |_| {
        const node = members.next() orelse break;
        const field = node.as_field() orelse continue;
        const typed = field.type_of() orelse return null;
        const spelled = typed.text(held.source);
        const aligned = std.mem.find(u8, spelled, " align(") orelse spelled.len;
        const text = scan.trim_ascii(spelled[0..aligned]);
        if (text.len == 0) return null;

        return text;
    }

    return null;
}

pub fn declaring_scope(held: *const Held, scope: View, name: []const u8) ?View {
    assert(name.len > 0);
    assert(scope.span().end() <= held.source.len);

    var current: ?View = scope;

    for (0..scope_depth_max) |_| {
        const node = current orelse return null;
        const above = node.parent();

        if (opens_a_scope(node, above)) {
            if (declares(held, node, name)) return node;
        } else if (node.category() == .block) {
            if (declares_a_type(held, node, name)) return node;
        } else {}

        current = above;
    }

    return null;
}

fn declares_a_type(held: *const Held, block: View, name: []const u8) bool {
    assert(name.len > 0);
    assert(block.category() == .block);

    var wanted = name;

    for (0..type_alias_max) |_| {
        const value = member_value(held, block, wanted) orelse return false;
        if (names_a_type(held, value)) return true;

        wanted = scan.trim_ascii(value.text(held.source));
        if (value.category() != .name) return false;
        if (wanted.len == 0) return false;
    }

    return false;
}

pub fn names_a_type(held: *const Held, value: View) bool {
    assert(value.span().end() <= held.source.len);

    if (value.as_container() != null) return true;

    const call = value.as_call() orelse return false;
    const callee = call.callee() orelse return false;
    const text = scan.trim_ascii(callee.text(held.source));
    const last = if (std.mem.findScalarLast(u8, text, '.')) |dot| text[dot + 1 ..] else text;
    if (last.len == 0) return false;
    return std.ascii.isUpper(last[0]);
}

fn opens_a_scope(view: View, above: ?View) bool {
    assert(view.index() < view.node_count());
    if (above) |parent| assert(parent.index() < view.index());

    if (above == null) return true;
    return view.as_container() != null;
}

pub fn declares(held: *const Held, scope: View, name: []const u8) bool {
    assert(name.len > 0);
    assert(scope.span().end() <= held.source.len);

    if (member_function(held, scope, name) != null) return true;
    if (member_value(held, scope, name) != null) return true;
    return member_extern(held, scope, name);
}

pub fn member_extern(held: *const Held, scope: View, name: []const u8) bool {
    assert(name.len > 0);
    assert(scope.span().end() <= held.source.len);

    if (member_index.member_named(held.front, scope, name) == .absent) return false;

    var prototypes = held.nodes.nodes_of(&.{
        .category = .parameters,
        .name = name,
        .place = .{ .parent = scope.index() },
    });

    for (0..held.front.node_count()) |_| {
        const node = prototypes.next() orelse break;
        const tokens = tokens_within(held, node.span());
        if (tokens.len < 3) continue;
        if (prototype_named(held, tokens, name)) return true;
    }

    return false;
}

fn prototype_named(held: *const Held, tokens: []const Token, name: []const u8) bool {
    assert(tokens.len >= 3);
    assert(name.len > 0);

    var external = false;

    for (tokens[0 .. tokens.len - 1], 0..) |token, index| {
        const text = held.text_of(token);

        if (std.mem.eql(u8, text, extern_word)) external = true;
        if (std.mem.eql(u8, text, "{")) return false;
        if (!std.mem.eql(u8, text, "fn")) continue;
        if (!external) return false;

        return std.mem.eql(u8, held.text_of(tokens[index + 1]), name);
    }

    return false;
}

pub fn path_type_at(
    held: *const Held,
    body: View,
    options: struct { end: u32, head: u32 },
) ?[]const u8 {
    const tokens = held.code_tokens;

    assert(options.head <= options.end);
    assert(options.end < tokens.len);
    assert(body.span().end() <= held.source.len);

    const base = identifier_type(held, body, options.head) orelse return null;
    if (options.head == options.end) return base;

    const owner = body.parent() orelse body;
    const stripped = strip_pointer_type(base) orelse base;
    const resolved = resolve_type(held, owner, stripped);

    return field_path_type(held, owner, resolved, .{ .first = options.head, .last = options.end });
}

pub fn identifier_type(held: *const Held, body: View, index: u32) ?[]const u8 {
    const tokens = held.code_tokens;

    assert(index < tokens.len);
    assert(body.span().end() <= held.source.len);

    if (tokens[index].kind != .identifier) return null;

    const name = held.text_of(tokens[index]);

    if (body.parent()) |owner| {
        if (owner.as_function()) |function| {
            var parameters = function.parameters();

            for (0..parameter_count_max + 1) |_| {
                const parameter = parameters.next() orelse break;
                const position = parameter.name orelse continue;
                if (!std.mem.eql(u8, held.token_text(position), name)) continue;

                const span = parameter.type_span orelse return null;

                return scan.trim_ascii(held.span_text(span));
            }
        }
    }

    const source = declaration_bound(held, tokens[index].offset) orelse found: {
        if (binding_type(held, body, name)) |typed| return typed;

        const owner = body.parent() orelse body;
        const declared = member_declaration(held, owner, name) orelse return null;

        break :found declared.view;
    };
    const declaration = source.as_declaration() orelse return null;

    if (declaration.type_of()) |typed| return scan.trim_ascii(typed.text(held.source));

    const value = declaration.value() orelse return null;
    const spelled = scan.trim_ascii(value.text(held.source));

    if (std.mem.startsWith(u8, spelled, "@as(")) return as_first_argument(spelled);

    const brace = std.mem.findScalar(u8, spelled, '{') orelse return null;
    const head = scan.trim_ascii(spelled[0..brace]);

    return if (is_name_path(head)) head else null;
}

fn as_first_argument(spelled: []const u8) ?[]const u8 {
    assert(std.mem.startsWith(u8, spelled, "@as("));
    assert(spelled.len <= std.math.maxInt(u32));

    const comma = std.mem.findScalar(u8, spelled, ',') orelse return null;
    if (comma <= 4) return null;

    const typed = scan.trim_ascii(spelled[4..comma]);

    return if (typed.len > 0) typed else null;
}

pub fn strip_pointer_type(typed: []const u8) ?[]const u8 {
    assert(typed.len <= std.math.maxInt(u32));

    if (typed.len < 2) return null;
    if (typed[0] != '*') return null;

    const rest = scan.trim_ascii(typed[1..]);
    const inner = scan.trim_ascii(std.mem.cutPrefix(u8, rest, "const ") orelse rest);

    assert(inner.len < typed.len);

    return if (inner.len > 0) inner else null;
}

pub fn binding_type(held: *const Held, body: View, name: []const u8) ?[]const u8 {
    assert(body.span().end() <= held.source.len);
    assert(name.len > 0);

    const tokens = held.code_tokens;
    const first = token_index_at(tokens, body.span().offset);

    for (tokens[first..], first..) |token, index| {
        if (token.offset >= body.span().end()) return null;
        if (!scan.word_in(&.{ "const", "var" }, held.text_of(token))) continue;
        if (index + 3 >= tokens.len) return null;
        if (!std.mem.eql(u8, held.text_of(tokens[index + 1]), name)) continue;
        if (!std.mem.eql(u8, held.text_of(tokens[index + 2]), ":")) return null;

        const start = tokens[index + 3].offset;

        for (tokens[index + 3 ..]) |typed| {
            if (typed.offset >= body.span().end()) return null;
            if (!std.mem.eql(u8, held.text_of(typed), "=")) continue;

            const spelled = scan.trim_ascii(held.source[start..typed.offset]);

            return if (spelled.len == 0) null else spelled;
        }

        return null;
    }

    return null;
}

pub fn resolve_type(held: *const Held, scope: View, typed: []const u8) []const u8 {
    assert(scope.span().end() <= held.source.len);
    assert(typed.len <= std.math.maxInt(u32));

    var current = typed;
    var at = scope;

    for (0..depth_max) |_| {
        if (current.len == 0) break;
        if (integer_type(current)) break;
        if (scan.word_in(&float_types, current)) break;
        if (std.mem.eql(u8, current, "bool")) break;
        if (std.mem.eql(u8, current, "anytype")) break;
        if (!is_name_path(current)) break;
        if (std.mem.findScalar(u8, current, '.') != null) break;

        const owner = declaring_scope(held, at, current) orelse break;
        const value = member_value(held, owner, current) orelse break;
        const spelled = scan.trim_ascii(value.text(held.source));
        if (spelled.len == 0) break;
        if (value.as_container() != null) break;
        if (std.mem.eql(u8, spelled, this_call)) break;
        if (std.mem.startsWith(u8, spelled, "@import")) break;
        if (std.mem.eql(u8, spelled, current)) break;

        current = spelled;
        at = owner;
    }

    return current;
}

pub fn enum_closed(held: *const Held, container: View.Container) bool {
    assert(container.view.span().end() <= held.source.len);

    var fields = container.fields();

    for (0..fields.remaining + 1) |_| {
        const field = fields.next() orelse return true;
        if (std.mem.eql(u8, scan.trim_ascii(field.text(held.source)), "_")) return false;
    }

    return false;
}

pub fn struct_named(held: *const Held, function: View, typed: []const u8) bool {
    assert(typed.len > 0);
    assert(function.span().end() <= held.source.len);

    return struct_scope(held, function, typed) != null;
}

pub fn struct_scope(held: *const Held, function: View, typed: []const u8) ?View {
    assert(typed.len > 0);
    assert(function.span().end() <= held.source.len);

    if (declares_a_struct(typed)) return inline_container(held, typed);

    if (std.mem.eql(u8, typed, this_call)) {
        const owner = held.front.view(enclosing_scope(function)) orelse return null;

        return if (this_is_a_struct(held, owner)) owner else null;
    }

    if (!is_name_path(typed)) return null;

    if (std.mem.findScalar(u8, typed, '.') != null) {
        const nested = local_type_value(held, function, typed) orelse return null;
        if (nested.as_container() == null) return null;

        return if (declares_a_struct(scan.trim_ascii(nested.text(held.source)))) nested else null;
    }

    const scope = declaring_scope(held, function, typed) orelse
        writing_scope(held, typed) orelse return null;
    const value = member_value(held, scope, typed) orelse return null;
    const spelled = scan.trim_ascii(value.text(held.source));

    if (std.mem.eql(u8, spelled, this_call)) {
        return if (this_is_a_struct(held, scope)) scope else null;
    }

    if (value.as_container() == null) return null;
    return if (declares_a_struct(spelled)) value else null;
}

pub fn written_offset(held: *const Held, text: []const u8) ?u32 {
    assert(text.len > 0);
    assert(held.source.len <= std.math.maxInt(u32));

    const start = @intFromPtr(held.source.ptr);
    const at = @intFromPtr(text.ptr);
    if (at < start) return null;
    if (at - start + text.len > held.source.len) return null;

    const offset: u32 = @intCast(at - start);

    assert(offset < held.source.len);

    return offset;
}

pub fn writing_scope(held: *const Held, name: []const u8) ?View {
    assert(name.len > 0);
    assert(held.source.len > 0);

    const offset = written_offset(held, name) orelse return null;

    if (held.front.view_at(.name, offset)) |leaf| {
        if (declaring_scope(held, leaf, name)) |scope| return scope;
    }

    const innermost = held.front.enclosing(.@"struct", offset) orelse return null;

    return declaring_scope(held, innermost, name);
}

pub fn inline_container(held: *const Held, typed: []const u8) ?View {
    assert(typed.len > 0);

    const offset = written_offset(held, typed) orelse return null;
    const written: Span = .{ .length = @intCast(typed.len), .offset = offset };

    for (held.front.nodes_in(.@"struct", written)) |position| {
        const node = held.front.view(position) orelse continue;
        if (node.span().end() != written.end()) continue;
        if (node.as_container() == null) return null;

        return node;
    }

    return null;
}

pub fn field_type_named(
    held: *const Held,
    function: View,
    options: *const struct { member: []const u8, typed: []const u8 },
) ?[]const u8 {
    assert(options.member.len > 0);
    assert(options.typed.len > 0);
    assert(function.span().end() <= held.source.len);

    const pointed = strip_pointer_type(options.typed) orelse options.typed;
    const scope = struct_scope(held, function, pointed) orelse {
        if (std.mem.eql(u8, options.member, "items")) {
            if (list_items_type(held, function, options.typed)) |items| return items;
        }

        return slice_member_type(&.{ .member = options.member, .typed = options.typed });
    };

    return member_field_type(held, scope, options.member);
}

fn list_items_type(held: *const Held, function: View, typed: []const u8) ?[]const u8 {
    assert(typed.len > 0);
    assert(function.span().end() <= held.source.len);

    const element = list_element(held, function, typed) orelse return null;

    for (list_slices) |slice| {
        if (std.mem.eql(u8, slice["[]".len..], element)) return slice;
    }

    return null;
}

pub fn list_element(held: *const Held, function: View, typed: []const u8) ?[]const u8 {
    assert(typed.len > 0);
    assert(function.span().end() <= held.source.len);

    const open = std.mem.findScalar(u8, typed, '(') orelse return null;
    if (!std.mem.endsWith(u8, typed, ")")) return null;

    const written = typed[0..open];
    if (!is_name_path(written)) return null;

    const value = local_type_value(held, function, written);
    const head = if (value) |aliased| scan.trim_ascii(aliased.text(held.source)) else written;

    for (list_types) |spelled| {
        if (!std.mem.eql(u8, spelled[0 .. spelled.len - 1], head)) continue;

        const inner = typed[open + 1 .. typed.len - 1];
        const comma = std.mem.findScalar(u8, inner, ',') orelse inner.len;

        return scan.trim_ascii(inner[0..comma]);
    }

    return null;
}

fn field_path_type(
    held: *const Held,
    function: View,
    typed: []const u8,
    path: struct { first: u32, last: u32 },
) ?[]const u8 {
    assert(function.span().end() <= held.source.len);
    assert(typed.len > 0);
    assert(path.first < path.last);
    assert(path.last < held.code_tokens.len);

    var current = typed;
    var cursor = path.first;

    for (0..field_depth_max) |_| {
        if (cursor == path.last) return current;
        if (current.len == 0) return null;

        const scope = struct_scope(held, function, current) orelse {
            current = field_type_named(held, function, &.{
                .member = held.code_text(cursor + 2),
                .typed = current,
            }) orelse return null;
            cursor += 2;

            continue;
        };

        cursor += 2;
        current = member_field_type(held, scope, held.code_text(cursor)) orelse return null;
    }

    return null;
}

pub fn this_is_a_struct(held: *const Held, scope: View) bool {
    assert(scope.span().end() <= held.source.len);

    if (scope.parent() == null) return true;
    if (scope.as_container() == null) return false;
    return declares_a_struct(scan.trim_ascii(scope.text(held.source)));
}

pub fn declares_a_struct(spelled: []const u8) bool {
    assert(spelled.len <= std.math.maxInt(u32));

    const words = [_][]const u8{
        "extern struct",
        "extern union",
        "packed struct",
        "packed union",
        "struct",
    };

    for (words) |word| {
        const rest = std.mem.cutPrefix(u8, spelled, word) orelse continue;
        const opening = scan.trim_ascii(rest);

        if (std.mem.startsWith(u8, opening, "{")) return true;
        if (std.mem.startsWith(u8, opening, "(")) return true;
    }

    return false;
}

pub fn integer_type(text: []const u8) bool {
    assert(text.len <= std.math.maxInt(u32));
    assert(text.len == 0 or !std.ascii.isWhitespace(text[0]));

    if (std.mem.eql(u8, text, "usize")) return true;
    if (std.mem.eql(u8, text, "isize")) return true;
    if (scan.word_in(&c_integer_types, text)) return true;
    if (text.len < 2) return false;

    if (text[0] != 'u') {
        if (text[0] != 'i') return false;
    }

    for (text[1..]) |byte| {
        if (!std.ascii.isDigit(byte)) return false;
    }

    return true;
}

pub fn narrow_integer_type(text: []const u8) bool {
    assert(text.len <= std.math.maxInt(u32));
    assert(text.len == 0 or !std.ascii.isWhitespace(text[0]));

    if (std.mem.eql(u8, text, "c_char")) return true;

    const signed_prefix = text.len >= 2 and (text[0] == 'u' or text[0] == 'i');
    if (!signed_prefix) return false;

    const bits = parse_int_optional(u16, text[1..], 10) orelse return false;

    return bits >= 1 and bits <= 8;
}

pub fn parse_int_optional(comptime T: type, text: []const u8, base: u8) ?T {
    assert(text.len <= std.math.maxInt(u32));
    assert(base <= 10);

    return std.fmt.parseInt(T, text, base) catch |err| switch (err) {
        error.InvalidCharacter, error.Overflow => return null,
    };
}

pub fn member_declaration(held: *const Held, scope: View, name: []const u8) ?View.Declaration {
    assert(name.len > 0);
    assert(scope.span().end() <= held.source.len);

    const owner = declaring_scope(held, scope, name) orelse return null;

    switch (member_index.member_named(held.front, owner, name)) {
        .absent => return null,
        .node => |node| if (node.as_declaration()) |declaration| return declaration,
        .unindexed => {},
    }

    return declaration_in(held, owner, name);
}

pub fn binding_at(
    held: *const Held,
    body: View,
    options: *const struct { name: []const u8, offset: u32 },
) ?View.Declaration {
    assert(options.name.len > 0);
    assert(body.span().end() <= held.source.len);

    if (!body.span().contains(options.offset)) return null;

    const innermost = body.covering(.{ .length = 1, .offset = options.offset }) orelse return null;
    var current = innermost;

    for (body.index()..innermost.index() + 1) |_| {
        var found: ?View.Declaration = null;

        var members = held.nodes.nodes_of(&.{
            .category = .declaration,
            .name = options.name,
            .place = .{ .parent = current.index() },
        });

        for (0..held.front.node_count()) |_| {
            const node = members.next() orelse break;
            if (node.span().offset >= options.offset) break;

            found = node.as_declaration() orelse continue;
        }

        if (found) |declaration| return declaration;
        if (current.index() == body.index()) return null;

        current = current.parent() orelse return null;
    }

    return null;
}

pub fn array_type(held: *const Held, body: View, typed: []const u8) ?ArrayType {
    assert(body.span().end() <= held.source.len);

    if (typed.len < 4) return null;
    if (typed[0] != '[') return null;

    const close = std.mem.findScalar(u8, typed, ']') orelse return null;
    if (close <= 1) return null;
    if (close + 1 >= typed.len) return null;

    const inside = scan.trim_ascii(typed[1..close]);
    const colon = std.mem.findScalar(u8, inside, ':') orelse inside.len;
    const spelled_length = scan.trim_ascii(inside[0..colon]);
    const length = array_length(held, body, spelled_length) orelse return null;
    if (length == 0) return null;

    const element = scan.trim_ascii(typed[close + 1 ..]);
    if (element.len == 0) return null;

    return .{ .element = element, .length = length };
}

fn array_length(held: *const Held, body: View, text: []const u8) ?u64 {
    assert(body.span().end() <= held.source.len);

    if (text.len == 0) return null;

    const parsed = std.fmt.parseInt(u64, text, 0) catch |err| switch (err) {
        error.InvalidCharacter, error.Overflow => null,
    };

    if (parsed) |value| return value;
    if (shifted_constant(text)) |value| return value;
    if (!is_name_path(text)) return null;
    if (std.mem.findScalar(u8, text, '.') != null) return null;

    const scope = declaring_scope(held, body, text) orelse return null;
    const value = member_value(held, scope, text) orelse return null;

    return positive_constant(held, value);
}

pub fn holders_of(
    held: *const Held,
    category: View.Category,
    body: View,
    offset: u32,
) Holders {
    assert(body.span().end() <= held.source.len);
    assert(offset <= held.source.len);

    return .{
        .category = category,
        .current = held.front.enclosing(category, offset),
        .offset_min = body.span().offset,
        .remaining = held.front.node_count(),
    };
}

pub fn positions_before(
    held: *const Held,
    category: View.Category,
    body: View,
    offset: u32,
) []const u32 {
    assert(body.span().end() <= held.source.len);
    assert(offset <= held.source.len);

    const span = body.span();
    if (offset < span.offset) return &.{};

    const target = held.as_unreachable();
    const until = @min(offset, span.end());

    return unreachable_domains.views_before(&target, category, span, until).positions;
}

pub fn positive_constant(held: *const Held, initial: View) ?u64 {
    assert(initial.span().end() <= held.source.len);

    var node = initial;

    for (0..declaration_scan_max) |_| {
        const text = scan.trim_ascii(node.text(held.source));

        const parsed = std.fmt.parseInt(u64, text, 0) catch |err| switch (err) {
            error.InvalidCharacter, error.Overflow => null,
        };

        if (parsed) |value| return value;
        if (shifted_constant(text)) |value| return value;
        if (node.category() != .name) return null;

        const source = declaration_bound(held, node.span().offset) orelse return null;
        const declaration = source.as_declaration() orelse return null;
        if (declaration.is_mutable()) return null;

        node = declaration.value() orelse return null;
    }

    return null;
}

fn shifted_constant(text: []const u8) ?u64 {
    assert(text.len <= std.math.maxInt(u32));

    const shift = std.mem.find(u8, text, "<<") orelse return null;
    const base_text = scan.trim_ascii(text[0..shift]);
    const amount_text = scan.trim_ascii(text[shift + 2 ..]);

    assert(shift + 2 <= text.len);

    const base = parse_int_optional(u64, base_text, 0) orelse return null;
    const amount = parse_int_optional(u6, amount_text, 0) orelse return null;
    const shifted = @shlWithOverflow(base, amount);
    if (shifted[1] != 0) return null;
    return shifted[0];
}

fn declaration_named(held: *const Held, offset: u32) ?View {
    assert(offset <= held.source.len);

    const tokens = held.code_tokens;
    const index = token_index_at(tokens, offset);

    if (index >= tokens.len) return null;
    if (tokens[index].kind != .identifier) return null;

    const node = held.front.function_at(offset) orelse return null;
    const function = node.as_function() orelse return null;
    const body = function.body() orelse return null;
    const name = held.text_of(tokens[index]);
    const declaration = binding_at(held, body, &.{ .name = name, .offset = offset }) orelse
        member_declaration(held, node, name) orelse
        return null;

    return declaration.view;
}

pub fn declaration_bound(held: *const Held, offset: u32) ?View {
    const bindings = held.front.bindings();

    assert(offset <= held.source.len);

    if (bindings == .empty) return declaration_named(held, offset);

    const position = token_index_at(held.code_tokens, offset);
    if (position == held.code_tokens.len) return null;

    const name = held.code_tokens[position];
    if (name.offset != offset) return null;

    const reference = bindings.reference_bound_named(name.span()) orelse return null;

    const bound = switch (bindings.reference_at(reference).resolution) {
        .bound => |index| index,
        .builtin, .external, .maybe, .unresolved => return null,
    };
    if (bound >= bindings.count()) return null;

    const view = held.front.view(bindings.at(bound).node) orelse return null;

    return view.declaring_of();
}

pub fn integer_limit(text: []const u8, sized: bool) ?Range {
    assert(text.len <= std.math.maxInt(u32));

    if (sized) return integer_range(text);
    if (std.mem.eql(u8, text, "usize")) return integer_range("u32");
    if (std.mem.eql(u8, text, "isize")) return integer_range("i32");
    return integer_range(text);
}

pub fn integer_range(text: []const u8) ?Range {
    assert(text.len <= std.math.maxInt(u32));

    if (!integer_type(text)) return null;
    if (scan.word_in(&c_integer_types, text)) return null;

    const sized = std.mem.endsWith(u8, text, "size");
    const bits: u8 = if (sized) 64 else parse_int_optional(u8, text[1..], 10) orelse return null;
    if (bits == 0) return null;
    if (bits > 128) return null;

    if (text[0] == 'u') return .{ .high = (@as(i256, 1) << @intCast(bits)) - 1, .low = 0 };

    const half = @as(i256, 1) << @intCast(bits - 1);

    return .{ .high = half - 1, .low = -half };
}

pub fn slice_member_type(
    options: *const struct { member: []const u8, typed: []const u8 },
) ?[]const u8 {
    assert(options.typed.len <= std.math.maxInt(u32));
    assert(options.member.len > 0);

    if (slice_element(options.typed) == null) return null;
    if (std.mem.eql(u8, options.member, "len")) return "usize";

    if (std.mem.eql(u8, options.member, "ptr")) {
        if (options.typed[1] == ':') return options.typed;
    }

    return null;
}

pub fn slice_element(typed: []const u8) ?[]const u8 {
    assert(typed.len <= std.math.maxInt(u32));

    if (typed.len < 2) return null;
    if (typed[0] != '[') return null;

    if (typed[1] == ']') {
        const rest = scan.trim_ascii(typed[2..]);
        if (rest.len == 0) return null;
        return rest;
    }

    if (typed[1] != ':') return null;

    const close = std.mem.findScalar(u8, typed, ']') orelse return null;
    if (close <= 2) return null;

    const rest = scan.trim_ascii(typed[close + 1 ..]);
    if (rest.len == 0) return null;
    return rest;
}

pub fn payload_exempt(held: *const Held, function: View, typed: []const u8) bool {
    assert(function.span().end() <= held.source.len);

    if (typed.len == 0) return false;

    const resolved = resolve_type(held, function, typed);
    if (resolved.len == 0) return false;
    if (resolved[0] == '*') return true;
    if (std.mem.eql(u8, resolved, "bool")) return true;
    if (std.mem.eql(u8, resolved, "void")) return true;
    if (!is_name_path(resolved)) return false;

    const value = local_type_value(held, function, resolved) orelse return false;
    const container = value.as_container() orelse return false;
    if (!std.mem.startsWith(u8, scan.trim_ascii(value.text(held.source)), "enum")) return false;
    return enum_closed(held, container);
}

pub fn local_type_value(held: *const Held, function: View, path: []const u8) ?View {
    assert(function.span().end() <= held.source.len);
    assert(path.len > 0);

    var parts = std.mem.splitScalar(u8, path, '.');
    const first = parts.next() orelse return null;
    var scope = declaring_scope(held, function, first) orelse return null;
    var value = member_value(held, scope, first) orelse return null;

    for (0..field_depth_max) |_| {
        const segment = parts.next() orelse return value;
        const spelled = scan.trim_ascii(value.text(held.source));

        if (std.mem.eql(u8, spelled, this_call)) {
            value = member_value(held, scope, segment) orelse return null;

            continue;
        }

        if (value.as_container() == null) return null;

        scope = value;
        value = member_value(held, scope, segment) orelse return null;
    }

    return null;
}

pub fn element_judging(held: *const Held, function: View, typed: []const u8) Judging {
    assert(typed.len > 0);
    assert(function.span().end() <= held.source.len);

    const resolved = resolve_type(held, function, typed);
    const float = scan.word_in(&float_types, resolved);
    const integer = integer_type(resolved);
    const optional = resolved[0] == '?';
    const scalar = float or integer or resolved[0] == '*';
    const value = optional or
        (integer and !narrow_integer_type(resolved)) or
        std.mem.eql(u8, resolved, "anytype");
    const slice = slice_element(resolved) != null;
    const readable = slice or (!scalar and struct_named(held, function, resolved));

    return .{
        .arithmetic_total = float,
        .fields_readable = readable,
        .records_released = false,
        .scalar = scalar,
        .store_total = !value,
        .typed = resolved,
    };
}

pub fn tokens_within(held: *const Held, span: Span) []const Token {
    assert(span.end() <= held.source.len);

    const tokens = held.code_tokens;
    const first = token_index_at(tokens, span.offset);
    var last = first;

    for (tokens[first..]) |token| {
        if (token.offset >= span.end()) break;

        last += 1;
    }

    assert(first <= last);
    assert(last <= tokens.len);

    return tokens[first..last];
}
