const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const scan = scylla.scan;
const Context = @import("../context.zig");
const parameter_domains = @import("parameter_domains.zig");
const remote_domains = @import("remote_domains.zig");
const unreachable_domains = @import("unreachable_domains.zig");
const View = scylla.View;

pub const Object = struct {
    first: u32,
    last: u32,
};

const Pair = struct {
    left: []const u8,
    offset: u32,
    right: []const u8,
};

const header_scan_max: u32 = 64;

pub fn unproven(context: *const Context, body: View, own: Object) bool {
    const tokens = context.code_tokens;

    assert(own.first <= own.last);
    assert(own.last < tokens.len);
    assert(body.span().end() <= context.source.len);

    const open = header_open(context, own.first) orelse return false;
    const left = context.source[tokens[own.first].offset..tokens[own.last].end()];
    var depth: u32 = 0;
    var start = open + 1;

    for (tokens[start..], start..) |token, position| {
        const text = context.code_text(@intCast(position));
        const separates = scan.word_in(&.{ ")", "," }, text);
        const ends = separates and depth == 0;

        if (ends) {
            if (start != own.first) {
                const right = context.source[tokens[start].offset..token.offset];

                const pair: Pair = .{
                    .left = left,
                    .offset = tokens[own.first].offset,
                    .right = scan.trim_ascii(right),
                };

                if (!pair_proven(context, body, &pair, start)) return true;
            }

            if (std.mem.eql(u8, text, ")")) return false;

            start = @intCast(position + 1);

            continue;
        }

        if (scan.word_in(&.{ "(", "[", "{" }, text)) depth += 1;
        if (scan.word_in(&.{ ")", "]", "}" }, text)) depth -= 1;
    }

    return false;
}

fn header_open(context: *const Context, first: u32) ?u32 {
    assert(first < context.code_tokens.len);
    assert(context.source.len > 0);

    var open = first;

    for (0..header_scan_max) |_| {
        if (open == 0) return null;

        open -= 1;

        if (!std.mem.eql(u8, context.code_text(open), "(")) continue;

        assert(open < first);

        return open;
    }

    return null;
}

fn pair_proven(context: *const Context, body: View, pair: *const Pair, start: u32) bool {
    const tokens = context.code_tokens;

    assert(pair.left.len > 0);
    assert(start < tokens.len);
    assert(body.span().end() <= context.source.len);

    if (pair.right.len == 0) return true;
    if (std.mem.endsWith(u8, pair.right, "..")) return true;
    if (names_length(&.{ .path = pair.left, .text = pair.right })) return true;

    if (tokens[start].length == pair.right.len) {
        if (bound_from_length(context, tokens[start].offset, pair.left)) return true;
    }

    return branch_compares(context, body, pair) or assertion_compares(context, body, pair);
}

fn bound_from_length(context: *const Context, offset: u32, left: []const u8) bool {
    assert(offset < context.source.len);
    assert(left.len > 0);

    const bound = remote_domains.declaration_at(context, offset) orelse return false;

    return names_length(&.{ .path = left, .text = bound.text(context.source) });
}

fn branch_compares(context: *const Context, body: View, pair: *const Pair) bool {
    assert(pair.offset < context.source.len);
    assert(body.span().end() <= context.source.len);

    var branches = parameter_domains.body_views(context, .branch, body);

    for (0..branches.remaining) |_| {
        const statement = branches.next() orelse break;
        if (statement.span().offset > pair.offset) break;

        const condition = parameter_domains.branch_condition(context, statement) orelse continue;
        if (!names_both(condition, pair)) continue;

        if (statement.span().contains(pair.offset)) {
            if (std.mem.find(u8, condition, "==") != null) return true;

            continue;
        }

        const parent = statement.parent() orelse continue;
        if (!parent.span().contains(pair.offset)) continue;
        if (std.mem.find(u8, condition, "!=") == null) continue;
        if (parameter_domains.is_guard(context, statement)) return true;
        if (parameter_domains.branch_leaves(context, statement)) return true;
    }

    return false;
}

fn assertion_compares(context: *const Context, body: View, pair: *const Pair) bool {
    assert(pair.offset < context.source.len);
    assert(body.span().end() <= context.source.len);

    const held = unreachable_domains.Held.local_of(context);
    var calls = parameter_domains.body_views(context, .call, body);

    for (0..calls.remaining) |_| {
        const node = calls.next() orelse break;
        if (node.span().offset > pair.offset) break;

        const call = node.as_call() orelse continue;
        const callee = call.callee() orelse continue;
        const text = node.text(context.source);
        if (!names_both(text, pair)) continue;
        if (std.mem.find(u8, text, "==") == null) continue;

        const written = scan.trim_ascii(callee.text(context.source));
        if (unreachable_domains.is_assert_callee(&held, call, written)) return true;
    }

    return false;
}

fn names_both(text: []const u8, pair: *const Pair) bool {
    assert(pair.left.len > 0);
    assert(pair.right.len > 0);
    assert(text.len <= std.math.maxInt(u32));

    return names_length(&.{ .path = pair.left, .text = text }) and
        names_length(&.{ .path = pair.right, .text = text });
}

fn names_length(options: *const struct { path: []const u8, text: []const u8 }) bool {
    assert(options.path.len > 0);
    assert(options.text.len <= std.math.maxInt(u32));

    var from: usize = 0;

    for (0..options.text.len) |_| {
        const at = std.mem.findPos(u8, options.text, from, options.path) orelse return false;

        from = at + options.path.len;

        if (at > 0) {
            if (scan.is_identifier_part(options.text[at - 1])) continue;
        }

        if (std.mem.startsWith(u8, options.text[from..], ".len")) return true;
    }

    return false;
}
