const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const scan = scylla.scan;
const Words = @import("../named_tokens.zig").Words;
const remote_types = @import("remote_types.zig");
const unreachable_domains = @import("unreachable_domains.zig");
const Function = scylla.View.Function;
const Span = scylla.Span;
const Token = scylla.Token;
const View = scylla.View;
const token_index_at = unreachable_domains.token_index_at;
const Held = remote_types.Held;
const Range = remote_types.Range;
const array_type = remote_types.array_type;
const declaration_bound = remote_types.declaration_bound;
const declaration_scan_max = remote_types.declaration_scan_max;
const declares_a_struct = remote_types.declares_a_struct;
const field_depth_max = remote_types.field_depth_max;
const holders_of = remote_types.holders_of;
const identifier_type = remote_types.identifier_type;
const integer_limit = remote_types.integer_limit;
const integer_range = remote_types.integer_range;
const member_field_type = remote_types.member_field_type;
const path_type_at = remote_types.path_type_at;
const positive_constant = remote_types.positive_constant;
const resolve_type = remote_types.resolve_type;
const slice_element = remote_types.slice_element;
const strip_pointer_type = remote_types.strip_pointer_type;
const struct_scope = remote_types.struct_scope;

pub const Holding = struct {
    call: View.Call,
    position: u32,
};

pub const StoreTarget = struct {
    container: View,
    field: []const u8,
    returned: bool,
};

const OperandInfo = struct {
    end: u32,
    limit: ?Range,
    range: Range,
    start: u32,
};

pub const comptime_word = "comptime";
pub const group_scan_max: u32 = 512;
pub const operand_token_max: u32 = 64;
pub const call_closers = [_][]const u8{ ")", "]" };
pub const wrapper_depth_max: u32 = 8;

pub const casts_total = [_][]const u8{
    "@backingInt",
    "@bitCast",
    "@" ++ "intFromEnum",
    "@splat",
    "@truncate",
};

pub const results_total = [_][]const u8{
    "@abs",
    "@addWithOverflow",
    "@bitReverse",
    "@byteSwap",
    "@ceil",
    "@clz",
    "@cos",
    "@ctz",
    "@exp",
    "@exp2",
    "@floatFromInt",
    "@floor",
    "@intFromBool",
    "@log",
    "@log10",
    "@log2",
    "@max",
    "@min",
    "@mulAdd",
    "@mulWithOverflow",
    "@popCount",
    "@reduce",
    "@round",
    "@select",
    "@shlWithOverflow",
    "@sin",
    "@sqrt",
    "@subWithOverflow",
    "@tagName",
    "@tan",
    "@trunc",
};

const seed_call = "std.Random.DefaultPrng.init";

const group_keywords = [_][]const u8{
    "and",
    comptime_word,
    "else",
    "or",
    "orelse",
    "return",
    "try",
};

pub fn parameter_at(function: Function, index: u32) ?View.Parameter {
    assert(index < std.math.maxInt(u32));
    assert(function.view.span().length > 0);

    var parameters = function.parameters();

    for (0..parameters.remaining) |position| {
        const parameter = parameters.next() orelse return null;
        if (position == index) return parameter;
    }

    return null;
}

pub fn store_target(held: *const Held, body: View, offset: u32) ?StoreTarget {
    assert(offset < body.span().end());
    assert(body.span().end() <= held.source.len);

    if (struct_literal_target(held, body, offset)) |target| return target;
    return direct_field_target(held, body, offset);
}

fn struct_literal_target(held: *const Held, body: View, offset: u32) ?StoreTarget {
    assert(offset < body.span().end());
    assert(body.span().end() <= held.source.len);

    const tokens = held.code_tokens;
    const start = token_index_at(tokens, body.span().offset);
    const target = token_index_at(tokens, offset);
    if (target <= start) return null;

    const open = enclosing_brace(held, tokens, .{ .start = start, .target = target }) orelse
        return null;
    if (open <= start) return null;

    const field = initializer_field_from(held, .{ .first = open + 1, .target = target }) orelse
        return null;
    const owner = body.parent() orelse body;
    const before = held.text_of(tokens[open - 1]);

    if (std.mem.eql(u8, before, ".")) {
        if (open < start + 2) return null;

        const lead = held.text_of(tokens[open - 2]);

        if (std.mem.eql(u8, lead, "return")) {
            const container = returned_struct(held, body) orelse return null;

            return .{ .container = container, .field = field, .returned = true };
        }

        const assigning = std.mem.eql(u8, lead, "=");
        const written = if (assigning)
            assigned_struct(held, body, open - 2)
        else
            passed_struct(held, body, open);
        const container = written orelse return null;

        return .{ .container = container, .field = field, .returned = false };
    }

    if (std.mem.eql(u8, before, "}")) {
        const container = container_ending(held, tokens[open - 1].end()) orelse return null;

        return .{ .container = container, .field = field, .returned = false };
    }

    if (tokens[open - 1].kind != .identifier) return null;

    const text_previous = if (open >= start + 2) held.text_of(tokens[open - 2]) else "";
    if (std.mem.eql(u8, text_previous, ":")) return null;

    const resolved = resolve_type(held, owner, before);
    const container = struct_scope(held, owner, resolved) orelse return null;
    const is_return = std.mem.eql(u8, text_previous, "return");

    return .{ .container = container, .field = field, .returned = is_return };
}

fn passed_struct(held: *const Held, body: View, open: u32) ?View {
    const tokens = held.code_tokens;

    assert(open < tokens.len);
    assert(body.span().end() <= held.source.len);

    const lead = held.text_of(tokens[open - 2]);
    if (!scan.word_in(&.{ "(", "," }, lead)) return null;

    const literal = passed_literal(held, open) orelse return null;
    const holding = argument_holding(held, body, literal) orelse return null;
    const callee = callee_text(held, holding.call) orelse return null;
    if (!std.mem.eql(u8, callee, "@as")) return null;

    var arguments = holding.call.arguments();
    const first = arguments.next() orelse return null;
    const typed = scan.trim_ascii(first.text(held.source));

    return struct_scope(held, holding.call.view, resolve_type(held, holding.call.view, typed));
}

pub fn passed_literal(held: *const Held, open: u32) ?Span {
    const tokens = held.code_tokens;

    assert(open > 0);
    assert(open < tokens.len);

    const close = brace_close(held, open) orelse return null;
    const start = tokens[open - 1].offset;

    assert(close > open);

    return .{ .length = tokens[close].end() - start, .offset = start };
}

fn brace_close(held: *const Held, open: u32) ?u32 {
    const tokens = held.code_tokens;

    assert(open < tokens.len);
    assert(std.mem.eql(u8, held.text_of(tokens[open]), "{"));

    const end = @min(tokens.len, open + group_scan_max);
    var depth: u32 = 0;

    for (tokens[open..end], open..) |token, index| {
        const text = held.text_of(token);

        if (std.mem.eql(u8, text, "{")) depth += 1;
        if (!std.mem.eql(u8, text, "}")) continue;

        depth -= 1;
        if (depth == 0) return @intCast(index);
    }

    return null;
}

fn container_ending(held: *const Held, end: u32) ?View {
    assert(end > 0);
    assert(end <= held.source.len);

    var current = held.front.enclosing(.@"struct", end - 1);
    var found: ?View = null;

    for (0..held.front.node_count()) |_| {
        const node = current orelse break;
        if (node.span().end() != end) break;

        found = node;
        current = node.ancestor_of(.@"struct");
    }

    const node = found orelse return null;
    if (node.as_container() == null) return null;
    return if (declares_a_struct(scan.trim_ascii(node.text(held.source)))) node else null;
}

pub fn enclosing_brace(
    held: *const Held,
    tokens: []const Token,
    options: struct { start: u32, target: u32 },
) ?u32 {
    assert(options.start < options.target);
    assert(options.target < tokens.len);

    var cursor = options.target;
    var depth: u32 = 0;

    for (0..group_scan_max) |_| {
        if (cursor <= options.start) return null;

        cursor -= 1;

        assert(cursor >= options.start);
        assert(cursor < options.target);

        const text = held.text_of(tokens[cursor]);

        if (std.mem.eql(u8, text, "}")) {
            depth += 1;
        } else if (std.mem.eql(u8, text, "{")) {
            if (depth == 0) return cursor;

            depth -= 1;
        } else if (std.mem.eql(u8, text, ";")) {
            if (depth == 0) return null;
        } else {
            continue;
        }
    }

    return null;
}

pub fn initializer_field_from(
    held: *const Held,
    options: struct { first: u32, target: u32 },
) ?[]const u8 {
    const tokens = held.code_tokens;

    assert(options.first <= options.target);
    assert(options.target < tokens.len);

    var braces: u32 = 0;
    var nested: u32 = 0;
    var field: ?[]const u8 = null;

    for (tokens[options.first..options.target], options.first..) |token, index| {
        const text = held.text_of(token);

        if (std.mem.eql(u8, text, "{")) {
            braces += 1;

            continue;
        }

        if (std.mem.eql(u8, text, "}")) {
            if (braces == 0) return null;

            braces -= 1;

            continue;
        }

        if (scan.word_in(&.{ "(", "[" }, text)) {
            nested += 1;

            continue;
        }

        if (scan.word_in(&.{ ")", "]" }, text)) {
            if (nested == 0) return null;

            nested -= 1;

            continue;
        }

        if (braces > 0) continue;
        if (nested > 0) continue;

        if (std.mem.eql(u8, text, ",")) {
            field = null;

            continue;
        }

        if (!std.mem.eql(u8, text, ".")) continue;
        if (index + 2 >= options.target) continue;
        if (tokens[index + 1].kind != .identifier) continue;
        if (!std.mem.eql(u8, held.text_of(tokens[index + 2]), "=")) continue;

        field = held.text_of(tokens[index + 1]);
    }

    if (braces > 0) return null;
    return field;
}

fn assigned_struct(held: *const Held, body: View, eq: u32) ?View {
    const tokens = held.code_tokens;

    assert(eq < tokens.len);
    assert(body.span().end() <= held.source.len);

    const owner = body.parent() orelse body;

    if (declared_type_before(held, body, eq)) |typed| {
        const payload = result_payload(typed) orelse return null;
        const resolved = resolve_type(held, owner, payload);

        return struct_scope(held, owner, resolved);
    }

    if (eq == 0) return null;

    const previous = held.text_of(tokens[eq - 1]);
    const deref = std.mem.eql(u8, previous, ".*");
    const end = if (deref) (if (eq >= 2) eq - 2 else return null) else eq - 1;
    if (tokens[end].kind != .identifier) return null;

    const head = reader_head(held, end) orelse return null;
    const raw = path_type_at(held, body, .{ .end = end, .head = head }) orelse return null;
    const stripped = if (deref) strip_pointer_type(raw) orelse return null else raw;
    const payload = result_payload(stripped) orelse return null;
    const resolved = resolve_type(held, owner, payload);

    return struct_scope(held, owner, resolved);
}

fn declared_type_before(held: *const Held, body: View, eq: u32) ?[]const u8 {
    const tokens = held.code_tokens;

    assert(eq < tokens.len);
    assert(body.span().end() <= held.source.len);

    const start = token_index_at(tokens, body.span().offset);
    var cursor = eq;
    var colon: ?u32 = null;

    for (0..declaration_scan_max) |_| {
        if (cursor <= start) return null;

        cursor -= 1;

        const text = held.text_of(tokens[cursor]);

        if (scan.word_in(&.{ ";", "{", "}" }, text)) return null;
        if (std.mem.eql(u8, text, ":")) colon = cursor;

        if (scan.word_in(&.{ "const", "var" }, text)) {
            const at = colon orelse return null;
            if (at + 1 >= eq) return null;

            return scan.trim_ascii(held.source[tokens[at + 1].offset..tokens[eq].offset]);
        }
    }

    return null;
}

fn direct_field_target(held: *const Held, body: View, offset: u32) ?StoreTarget {
    assert(offset < body.span().end());
    assert(body.span().end() <= held.source.len);

    const tokens = held.code_tokens;
    const start = token_index_at(tokens, body.span().offset);
    const index = direct_value_start(held, body, offset);
    if (index < start + 5) return null;
    if (!std.mem.eql(u8, held.text_of(tokens[index - 1]), "=")) return null;

    const eq = index - 1;
    if (tokens[eq - 1].kind != .identifier) return null;
    if (!std.mem.eql(u8, held.text_of(tokens[eq - 2]), ".")) return null;

    const field = held.text_of(tokens[eq - 1]);
    var end = eq - 3;

    if (std.mem.eql(u8, held.text_of(tokens[end]), ".*")) {
        if (end <= start) return null;

        end -= 1;
    }

    if (tokens[end].kind != .identifier) return null;

    const head = reader_head(held, end) orelse return null;
    const raw = path_type_at(held, body, .{ .end = end, .head = head }) orelse return null;
    const inner = strip_pointer_type(raw) orelse raw;
    const owner = body.parent() orelse body;
    const resolved = resolve_type(held, owner, inner);
    const container = struct_scope(held, owner, resolved) orelse return null;

    return .{ .container = container, .field = field, .returned = false };
}

fn direct_value_start(held: *const Held, body: View, offset: u32) u32 {
    assert(offset < body.span().end());
    assert(body.span().end() <= held.source.len);

    const tokens = held.code_tokens;
    const initial = token_index_at(tokens, offset);
    if (initial >= tokens.len) return initial;

    const last = if (tokens[initial].kind == .identifier)
        field_path_end(held, initial)
    else
        initial;
    var value: Span = .{
        .length = tokens[last].end() - tokens[initial].offset,
        .offset = tokens[initial].offset,
    };

    for (0..wrapper_depth_max) |_| {
        const before = token_before(held, value.offset);
        if (std.mem.eql(u8, before, "=")) break;

        if (std.mem.eql(u8, before, comptime_word)) {
            value = prefixed(held, value);

            continue;
        }

        if (grouped(held, value)) |group| {
            value = group;

            continue;
        }

        const holding = argument_holding(held, body, value) orelse break;
        const callee = callee_text(held, holding.call) orelse break;
        if (!cast_wraps_position(callee, holding.position)) break;

        value = holding.call.view.span();
    }

    return token_index_at(tokens, value.offset);
}

fn cast_wraps_position(callee: []const u8, position: u32) bool {
    assert(callee.len > 0);

    if (std.mem.eql(u8, callee, "@as")) return position == 1;
    if (position != 0) return false;
    return scan.word_in(&casts_total, callee);
}

fn returned_struct(held: *const Held, body: View) ?View {
    assert(body.span().end() <= held.source.len);

    const node = body.parent() orelse return null;
    const function = node.as_function() orelse return null;
    const owned = function.body() orelse return null;
    if (owned.index() != body.index()) return null;

    const returns = function.returns() orelse return null;
    const typed = result_payload(scan.trim_ascii(returns.text(held.source))) orelse return null;
    const resolved = resolve_type(held, node, typed);

    return struct_scope(held, node, resolved);
}

fn result_payload(spelled: []const u8) ?[]const u8 {
    assert(spelled.len <= std.math.maxInt(u32));

    var payload = spelled;

    if (std.mem.findScalarLast(u8, payload, '!')) |bang| {
        payload = scan.trim_ascii(payload[bang + 1 ..]);
    }

    if (std.mem.startsWith(u8, payload, "?")) payload = scan.trim_ascii(payload[1..]);
    if (payload.len == 0) return null;
    return payload;
}

pub fn reader_head(held: *const Held, last: u32) ?u32 {
    const tokens = held.code_tokens;

    assert(last < tokens.len);
    assert(tokens[last].kind == .identifier);

    var head = last;

    for (0..field_depth_max) |_| {
        const dot = index_before(tokens, head) orelse return head;
        if (!std.mem.eql(u8, held.text_of(tokens[dot]), ".")) return head;

        const owner = index_before(tokens, dot) orelse return head;
        if (tokens[owner].kind != .identifier) return null;

        head = owner;
    }

    return null;
}

pub fn cast_destination(held: *const Held, body: View, call: View.Call) ?[]const u8 {
    assert(call.view.span().end() <= held.source.len);
    assert(body.span().end() <= held.source.len);

    const chosen = chosen_whole(held, &.{ .body = body, .value = call.view });
    const span = chosen.span();
    const before = token_before(held, span.offset);

    if (std.mem.eql(u8, before, "return")) {
        const function = (body.parent() orelse return null).as_function() orelse return null;
        const returns = function.returns() orelse return null;

        return error_payload(scan.trim_ascii(returns.text(held.source)));
    }

    if (std.mem.eql(u8, before, "=")) {
        if (chosen.parent()) |parent| {
            if (parent.as_declaration()) |declaration| {
                if (declaration.type_of()) |typed| return scan.trim_ascii(typed.text(held.source));
            }
        }

        if (store_target(held, body, span.offset)) |target| {
            if (member_field_type(held, target.container, target.field)) |typed| return typed;
        }

        return assigned_destination(held, body, span.offset);
    }

    const holding = argument_holding(held, body, span) orelse return null;
    if (holding.position != 1) return null;

    const callee = callee_text(held, holding.call) orelse return null;
    if (!std.mem.eql(u8, callee, "@as")) return null;

    var arguments = holding.call.arguments();
    const first = arguments.next() orelse return null;

    return scan.trim_ascii(first.text(held.source));
}

fn error_payload(typed: []const u8) []const u8 {
    assert(typed.len <= std.math.maxInt(u32));

    const bang = std.mem.findScalarLast(u8, typed, '!') orelse return typed;

    return scan.trim_ascii(typed[bang + 1 ..]);
}

fn chosen_whole(held: *const Held, options: *const struct { body: View, value: View }) View {
    assert(options.value.span().end() <= held.source.len);
    assert(options.body.span().end() <= held.source.len);

    var node = options.value;

    for (0..group_scan_max) |_| {
        const above = node.parent() orelse break;
        if (above.category() != .branch) break;
        if (above.index() <= options.body.index()) break;

        const opening = scan.trim_ascii(above.text(held.source));
        if (!std.mem.startsWith(u8, opening, "if")) break;

        node = above;
    }

    return node;
}

fn assigned_destination(held: *const Held, body: View, offset: u32) ?[]const u8 {
    assert(offset < body.span().end());
    assert(body.span().end() <= held.source.len);

    const tokens = held.code_tokens;
    const index = token_index_at(tokens, offset);
    if (index < 2) return null;
    if (!std.mem.eql(u8, held.text_of(tokens[index - 1]), "=")) return null;

    const eq = index - 1;
    const deref = std.mem.eql(u8, held.text_of(tokens[eq - 1]), ".*");
    const end = if (deref) (if (eq >= 2) eq - 2 else return null) else eq - 1;
    if (std.mem.eql(u8, held.text_of(tokens[end]), "]")) {
        return element_destination(held, body, end);
    }
    if (tokens[end].kind != .identifier) return null;

    const head = reader_head(held, end) orelse return null;
    const raw = path_type_at(held, body, .{ .end = end, .head = head }) orelse return null;

    return if (deref) strip_pointer_type(raw) else raw;
}

fn element_destination(held: *const Held, body: View, close: u32) ?[]const u8 {
    const tokens = held.code_tokens;

    assert(close < tokens.len);
    assert(body.span().end() <= held.source.len);

    var cursor = close;
    var depth: u32 = 0;

    for (0..group_scan_max) |_| {
        const text = held.text_of(tokens[cursor]);

        if (std.mem.eql(u8, text, "]")) depth += 1;
        if (std.mem.eql(u8, text, "[")) depth -= 1;
        if (cursor == 0) return null;

        cursor -= 1;

        if (depth == 0) break;
    } else return null;

    if (tokens[cursor].kind != .identifier) return null;

    const head = reader_head(held, cursor) orelse return null;
    const raw = path_type_at(held, body, .{ .end = cursor, .head = head }) orelse return null;
    const typed = resolve_type(held, body, strip_pointer_type(raw) orelse raw);

    if (array_type(held, body, typed)) |array| return array.element;
    return slice_element(typed);
}

pub fn field_after_path(held: *const Held, last: u32) ?u32 {
    const tokens = held.code_tokens;

    assert(last < tokens.len);

    const dot = index_from(tokens, last + 1) orelse return null;
    if (!std.mem.eql(u8, held.text_of(tokens[dot]), ".")) return null;

    const field = index_from(tokens, dot + 1) orelse return null;
    if (tokens[field].kind != .identifier) return null;

    const after = index_from(tokens, field + 1) orelse return field;

    return if (std.mem.eql(u8, held.text_of(tokens[after]), "(")) null else field;
}

pub fn group_open(held: *const Held, close: u32) ?u32 {
    const tokens = held.code_tokens;

    assert(close < tokens.len);
    assert(scan.word_in(&.{ ")", "]", "}" }, held.text_of(tokens[close])));

    var cursor = close;
    var depth: u32 = 0;

    for (0..group_scan_max) |_| {
        const text = held.text_of(tokens[cursor]);

        if (scan.word_in(&.{ ")", "]", "}" }, text)) depth += 1;

        if (scan.word_in(&.{ "(", "[", "{" }, text)) {
            if (depth == 0) return null;

            depth -= 1;

            if (depth == 0) return cursor;
        }

        if (cursor == 0) return null;

        cursor -= 1;
    }

    return null;
}

pub fn grouped(held: *const Held, value: Span) ?Span {
    assert(value.end() <= held.source.len);
    assert(value.length > 0);

    const tokens = held.code_tokens;
    const first = token_index_at(tokens, value.offset);
    const close = index_from(tokens, token_index_at(tokens, value.end())) orelse return null;
    if (first < 2) return null;
    if (!std.mem.eql(u8, held.text_of(tokens[first - 1]), "(")) return null;
    if (!std.mem.eql(u8, held.text_of(tokens[close]), ")")) return null;

    const leading = tokens[first - 2];
    const leading_text = held.text_of(leading);
    if (leading.kind == .identifier) return null;
    if (std.mem.startsWith(u8, leading_text, "@")) return null;
    if (scan.word_in(&call_closers, leading_text)) return null;

    if (leading.kind == .keyword) {
        if (!scan.word_in(&group_keywords, leading_text)) return null;
    }

    const open = tokens[first - 1];

    return .{ .offset = open.offset, .length = tokens[close].end() - open.offset };
}

pub fn prefixed(held: *const Held, value: Span) Span {
    assert(value.end() <= held.source.len);
    assert(value.length > 0);

    const tokens = held.code_tokens;
    const index = token_index_at(tokens, value.offset);

    assert(index > 0);
    assert(index < tokens.len);

    const prefix = tokens[index - 1];

    return .{ .offset = prefix.offset, .length = value.end() - prefix.offset };
}

pub fn field_path_end(held: *const Held, index: u32) u32 {
    const tokens = held.code_tokens;

    assert(index < tokens.len);
    assert(tokens[index].kind == .identifier);

    var last = index;

    for (0..field_depth_max) |_| last = field_after_path(held, last) orelse break;

    assert(last >= index);

    return last;
}

pub fn operand_at(held: *const Held, body: View, first: u32, sized: bool) ?OperandInfo {
    const tokens = held.code_tokens;

    assert(first < tokens.len);
    assert(body.span().end() <= held.source.len);

    if (std.mem.eql(u8, held.text_of(tokens[first]), "@as")) {
        if (first + 5 >= tokens.len) return null;
        if (!std.mem.eql(u8, held.text_of(tokens[first + 1]), "(")) return null;

        const close = delimiter_close(held, first + 1) orelse return null;
        const comma = find_comma(held, tokens, .{ .close = close, .start = first + 2 }) orelse
            return null;
        const target = scan.trim_ascii(held.source[tokens[first + 2].offset..tokens[comma].offset]);
        const resolved = resolve_type(held, body, target);
        const limit = integer_limit(resolved, sized) orelse return null;
        const inner = scalar_operand_at(held, body, comma + 1, sized) orelse return null;
        if (inner.end + 1 != close) return null;

        return .{ .end = close, .limit = limit, .range = inner.range, .start = first };
    }

    return scalar_operand_at(held, body, first, sized);
}

fn scalar_operand_at(held: *const Held, body: View, first: u32, sized: bool) ?OperandInfo {
    const tokens = held.code_tokens;

    assert(first < tokens.len);
    assert(body.span().end() <= held.source.len);

    if (constant_token(held, first)) |amount| {
        const value: i256 = amount;

        return .{
            .end = first,
            .limit = null,
            .range = .{ .high = value, .low = value },
            .start = first,
        };
    }

    if (tokens[first].kind != .identifier) return null;

    const last = field_path_end(held, first);
    const raw = path_type_at(held, body, .{ .end = last, .head = first }) orelse return null;
    const resolved = resolve_type(held, body, raw);
    const range = integer_range(resolved) orelse return null;
    const limit = integer_limit(resolved, sized) orelse return null;

    return .{ .end = last, .limit = limit, .range = range, .start = first };
}

pub fn operand_before(
    held: *const Held,
    body: View,
    operator_index: u32,
    sized: bool,
) ?OperandInfo {
    const tokens = held.code_tokens;

    assert(operator_index < tokens.len);
    assert(body.span().end() <= held.source.len);

    if (operator_index == 0) return null;

    const previous = operator_index - 1;

    if (std.mem.eql(u8, held.text_of(tokens[previous]), ")")) {
        const open = group_open(held, previous) orelse return null;
        const cast = open > 0 and std.mem.eql(u8, held.text_of(tokens[open - 1]), "@as");
        if (cast) return operand_at(held, body, open - 1, sized);

        if (open + 1 >= previous) return null;

        var inner = operand_at(held, body, open + 1, sized) orelse return null;
        if (inner.end + 1 != previous) return null;

        inner.start = open;
        inner.end = previous;

        return inner;
    }

    if (tokens[previous].kind == .identifier) {
        const head = reader_head(held, previous) orelse return null;

        return operand_at(held, body, head, sized);
    }

    return operand_at(held, body, previous, sized);
}

fn find_comma(
    held: *const Held,
    tokens: []const Token,
    options: struct { close: u32, start: u32 },
) ?u32 {
    assert(options.start <= options.close);
    assert(options.close < tokens.len);

    var depth: u32 = 0;

    for (tokens[options.start..options.close], options.start..) |token, index| {
        const text = held.text_of(token);

        if (scan.word_in(&.{ "(", "[", "{" }, text)) {
            depth += 1;
        } else if (scan.word_in(&.{ ")", "]", "}" }, text)) {
            depth -|= 1;
        } else if (std.mem.eql(u8, text, ",")) {
            if (depth == 0) return @intCast(index);
        } else {
            continue;
        }
    }

    return null;
}

pub fn left_shift_bits(held: *const Held, body: View, operator_index: u32) ?u32 {
    assert(operator_index < held.code_tokens.len);
    assert(body.span().end() <= held.source.len);

    const lhs = operand_before(held, body, operator_index, false) orelse
        return bound_bits(held, body, operator_index);

    if (lhs.limit) |limit| return range_bits(&limit);

    const tokens = held.code_tokens;
    const before = token_before(held, tokens[lhs.start].offset);

    if (std.mem.eql(u8, before, "return")) {
        const function = (body.parent() orelse return null).as_function() orelse return null;
        const returns = function.returns() orelse return null;
        const spelled = scan.trim_ascii(returns.text(held.source));
        const payload = result_payload(spelled) orelse return null;
        const limit = integer_limit(resolve_type(held, body, payload), false) orelse return null;

        return range_bits(&limit);
    }

    if (std.mem.eql(u8, before, "=")) {
        if (lhs.start == 0) return null;

        const declaration = declared_type_before(held, body, lhs.start - 1) orelse return null;
        const payload = result_payload(declaration) orelse return null;
        const limit = integer_limit(resolve_type(held, body, payload), false) orelse return null;

        return range_bits(&limit);
    }

    return null;
}

fn bound_bits(held: *const Held, body: View, operator_index: u32) ?u32 {
    const tokens = held.code_tokens;

    assert(operator_index < tokens.len);
    assert(body.span().end() <= held.source.len);

    const name = index_before(tokens, operator_index) orelse return null;
    if (tokens[name].kind != .identifier) return null;

    const bound = declaration_bound(held, tokens[name].offset) orelse return null;
    const declaration = bound.as_declaration() orelse return null;
    if (declaration.type_of() != null) return null;

    const value = declaration.value() orelse return null;
    const first = token_index_at(tokens, value.span().offset);
    if (first >= tokens.len) return null;
    if (tokens[first].end() != value.span().end()) return null;

    const typed = identifier_type(held, body, first) orelse return null;
    const limit = integer_limit(resolve_type(held, body, typed), false) orelse return null;

    return range_bits(&limit);
}

fn range_bits(limit: *const Range) u32 {
    assert(limit.low <= limit.high);

    const span: u256 = @intCast(limit.high - limit.low + 1);

    assert(span > 0);

    return @ctz(span);
}

pub fn delimiter_close(held: *const Held, open: u32) ?u32 {
    const tokens = held.code_tokens;

    assert(open < tokens.len);

    const end: u32 = @intCast(@min(tokens.len, @as(usize, open) + operand_token_max));

    return delimiter_close_within(held, .{ .end = end, .open = open });
}

pub fn delimiter_close_within(held: *const Held, options: struct { end: u32, open: u32 }) ?u32 {
    const tokens = held.code_tokens;
    var depth: u32 = 0;

    assert(options.open < options.end);
    assert(options.end <= tokens.len);

    for (options.open..options.end) |index| {
        const text = held.text_of(tokens[index]);

        if (scan.word_in(&.{ "(", "[" }, text)) depth += 1;
        if (!scan.word_in(&.{ ")", "]" }, text)) continue;
        if (depth == 0) return null;

        depth -= 1;
        if (depth == 0) return @intCast(index);
    }

    return null;
}

pub fn constant_token(held: *const Held, index: usize) ?u64 {
    const tokens = held.code_tokens;

    assert(index < tokens.len);

    const text = held.text_of(tokens[index]);

    const parsed = std.fmt.parseInt(u64, text, 0) catch |err| switch (err) {
        error.InvalidCharacter, error.Overflow => null,
    };

    if (parsed) |value| return value;
    if (tokens[index].kind != .identifier) return null;

    const source = declaration_bound(held, tokens[index].offset) orelse return null;
    const declaration = source.as_declaration() orelse return null;
    if (declaration.is_mutable()) return null;

    const value = declaration.value() orelse return null;

    return positive_constant(held, value);
}

pub fn range_combined(
    options: struct { left: *const Range, right: *const Range },
    operation: []const u8,
) ?Range {
    assert(options.left.low <= options.left.high);
    assert(options.right.low <= options.right.high);
    assert(operation.len > 0);

    if (std.mem.eql(u8, operation, "+")) {
        const low = @addWithOverflow(options.left.low, options.right.low);
        const high = @addWithOverflow(options.left.high, options.right.high);
        if ((low[1] | high[1]) != 0) return null;
        return .{ .high = high[0], .low = low[0] };
    }

    if (std.mem.eql(u8, operation, "-")) {
        const low = @subWithOverflow(options.left.low, options.right.high);
        const high = @subWithOverflow(options.left.high, options.right.low);
        if ((low[1] | high[1]) != 0) return null;
        return .{ .high = high[0], .low = low[0] };
    }

    if (!std.mem.eql(u8, operation, "*")) return null;

    const low_low = @mulWithOverflow(options.left.low, options.right.low);
    const low_high = @mulWithOverflow(options.left.low, options.right.high);
    const high_low = @mulWithOverflow(options.left.high, options.right.low);
    const high_high = @mulWithOverflow(options.left.high, options.right.high);
    if ((low_low[1] | low_high[1] | high_low[1] | high_high[1]) != 0) return null;

    return .{
        .high = @max(low_low[0], low_high[0], high_low[0], high_high[0]),
        .low = @min(low_low[0], low_high[0], high_low[0], high_high[0]),
    };
}

pub fn declared_name(held: *const Held, offset: u32) ?[]const u8 {
    assert(offset <= held.source.len);

    const tokens = held.code_tokens;
    const index = token_index_at(tokens, offset);
    if (index < 2) return null;

    var cursor = index - 1;

    for (0..declaration_scan_max) |_| {
        if (cursor == 0) return null;

        cursor -= 1;

        const text = held.text_of(tokens[cursor]);

        if (scan.word_in(&.{ ";", "{", "}" }, text)) return null;

        if (scan.word_in(&.{ "const", "var" }, text)) {
            if (cursor + 1 >= index) return null;

            const name = tokens[cursor + 1];
            if (name.kind != .identifier) return null;

            return held.text_of(name);
        }
    }

    return null;
}

pub fn argument_holding(held: *const Held, body: View, value: Span) ?Holding {
    assert(value.end() <= held.source.len);
    assert(body.span().end() <= held.source.len);

    const target = held.as_unreachable();
    var holders = holders_of(held, .call, body, value.offset);

    for (0..holders.remaining) |_| {
        const node = holders.next() orelse return null;
        const call = node.as_call() orelse continue;

        if (unreachable_domains.call_argument_position(&target, call, value)) |position| {
            return .{ .call = call, .position = position };
        }
    }

    return null;
}

pub fn call_argument_covering(
    held: *const Held,
    body: View,
    value: Span,
    require_tuple: bool,
) ?Holding {
    assert(value.end() <= held.source.len);
    assert(body.span().end() <= held.source.len);

    var holders = holders_of(held, .call, body, value.offset);

    for (0..holders.remaining) |_| {
        const node = holders.next() orelse return null;
        const call = node.as_call() orelse continue;
        var arguments = call.arguments();

        for (0..arguments.remaining) |index| {
            const argument = arguments.next() orelse break;
            if (!argument.span().contains(value.offset)) continue;

            const matched = !require_tuple or in_tuple_literal(held, argument, value);
            if (!matched) return null;

            return .{ .call = call, .position = @intCast(index) };
        }
    }

    return null;
}

fn in_tuple_literal(held: *const Held, argument: View, value: Span) bool {
    assert(argument.span().contains(value.offset));
    assert(value.end() <= held.source.len);

    const tokens = held.code_tokens;
    const start = token_index_at(tokens, argument.span().offset);
    const target = token_index_at(tokens, value.offset);
    if (target <= start) return false;

    const open = enclosing_brace(held, tokens, .{ .start = start, .target = target }) orelse
        return false;
    if (open == 0) return false;
    return std.mem.eql(u8, held.text_of(tokens[open - 1]), ".");
}

pub fn called_name(
    held: *const Held,
    target: *const unreachable_domains.Held,
    call: View.Call,
) ?[]const u8 {
    assert(call.view.span().end() <= held.source.len);
    assert(target.source.len == held.source.len);

    const callee = callee_text(held, call) orelse return null;
    if (!std.mem.eql(u8, callee, "@call")) return callee;
    return unreachable_domains.builtin_call_target(target, call);
}

pub fn results_are_total(
    target: *const unreachable_domains.Held,
    call: View.Call,
    callee: []const u8,
) bool {
    assert(callee.len > 0);
    assert(call.view.span().end() <= target.source.len);

    if (unreachable_domains.std_call_total(target, call, callee)) return true;
    if (scan.word_in(&results_total, callee)) return true;

    return unreachable_domains.std_call_is(target, call, &.{
        .target = seed_call,
        .written = callee,
    });
}

pub fn assigned_before(
    held: *const Held,
    body: View,
    assertion: *const struct { offset: u32, text: []const u8 },
) bool {
    assert(assertion.offset <= held.source.len);
    assert(body.span().end() <= held.source.len);

    const until = held.front.node_from(assertion.offset);
    var words: Words = .init(assertion.text);

    for (0..assertion.text.len) |_| {
        const name = words.next() orelse return false;
        if (std.ascii.isDigit(name[0])) continue;

        var assignments = held.nodes.assignments_of(name, .{
            .first = @min(body.index(), until),
            .limit = until,
        });

        for (0..assignments.remaining()) |_| {
            const node = held.front.view(assignments.next() orelse break) orelse continue;
            if (node.category() != .assignment) continue;
            if (node.span().end() > assertion.offset) continue;

            const target = node.child_first() orelse continue;
            const text = scan.trim_ascii(target.text(held.source));
            if (!unreachable_domains.is_name_path(text)) continue;
            if (std.mem.eql(u8, text, "_")) continue;
            if (scan.find_word(&.{ .haystack = assertion.text, .name = text })) return true;
        }
    }

    return false;
}

pub fn bits_of(limit: *const Range) u16 {
    assert(limit.low <= limit.high);
    assert(limit.high >= 0);

    const magnitude: u256 = @intCast(limit.high);
    const signed: u16 = @intFromBool(limit.low < 0);
    const bits = @bitSizeOf(u256) - @as(u16, @clz(magnitude)) + signed;

    assert(bits <= @bitSizeOf(u256));

    return bits;
}

pub fn callee_text(held: *const Held, call: View.Call) ?[]const u8 {
    assert(call.view.span().end() <= held.source.len);

    if (call.callee()) |callee| {
        const text = scan.trim_ascii(callee.text(held.source));
        if (text.len == 0) return null;
        return text;
    }

    const position = call.name_token() orelse return null;

    return held.token_text(position);
}

pub fn index_before(tokens: []const Token, index: u32) ?u32 {
    assert(tokens.len <= std.math.maxInt(u32));
    assert(index <= tokens.len);

    return unreachable_domains.significant_before(tokens, .{ .end = index, .start = 0 });
}

pub fn index_from(tokens: []const Token, index: u32) ?u32 {
    assert(tokens.len <= std.math.maxInt(u32));

    const end: u32 = @intCast(tokens.len);
    if (index >= end) return null;
    return unreachable_domains.next_significant(tokens, .{ .end = end, .start = index });
}

pub fn shifted_down(range: *const Range, bits: u64) Range {
    assert(range.low <= range.high);

    const amount: u7 = @intCast(@min(bits, std.math.maxInt(u7)));
    const shifted: Range = .{ .high = range.high >> amount, .low = range.low >> amount };

    assert(shifted.low <= shifted.high);

    return shifted;
}

pub fn token_before(held: *const Held, offset: u32) []const u8 {
    const tokens = held.code_tokens;
    const index = token_index_at(tokens, offset);

    assert(index <= tokens.len);

    if (index == 0) return "";
    return held.text_of(tokens[index - 1]);
}
