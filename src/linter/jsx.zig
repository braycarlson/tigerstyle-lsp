const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const Front = scylla.Front;
const JavascriptKind = scylla.javascript.Kind;
const JavascriptView = scylla.javascript.View;
const Span = scylla.Span;
const Token = scylla.Token;
const search_steps_max: u32 = 34;
const sentinel: u32 = std.math.maxInt(u32);
const whitespace = " \t\r\n";

pub fn children_range(root: JavascriptView, element: @TypeOf(root.tree.slice()[0])) ?Span {
    assert(element.kind == .jsx_element);
    assert(element.child_first == sentinel or element.child_first < root.tree.count());

    const nodes = root.tree.slice();
    var open_end: ?u32 = null;
    var close_start: ?u32 = null;
    var child = element.child_first;

    for (0..nodes.len) |_| {
        if (child == sentinel) break;

        const held = nodes[child];

        if (held.kind == .jsx_opening_element) {
            open_end = held.span(Token, root.tokens).end();
        } else if (held.kind == .jsx_closing_element) {
            close_start = held.span(Token, root.tokens).offset;
        } else {}

        child = held.sibling_next;
    }

    const start = open_end orelse return null;
    const stop = close_start orelse return null;
    if (start > stop) return null;

    return Span.between(.{ .start = start, .stop = stop });
}

pub fn in_children(front: *const Front, offset: u32) bool {
    assert(front.node_count() > 0);
    assert(offset <= front.source.len);

    const root = front.root_as(JavascriptView);
    const nodes = root.tree.slice();
    var inside = false;

    for (nodes) |node| {
        const span = node.span(Token, root.tokens);
        if (offset < span.offset) continue;
        if (offset > span.end()) continue;

        switch (node.kind) {
            .jsx_element => {
                const range = children_range(root, node) orelse continue;

                if (offset >= range.offset) {
                    if (offset <= range.end()) inside = true;
                }
            },
            .jsx_closing_element,
            .jsx_expression,
            .jsx_opening_element,
            .jsx_self_closing_element,
            => {
                if (offset > span.offset) {
                    if (offset < span.end()) inside = false;
                }
            },
            else => {},
        }
    }

    return inside;
}

pub fn is_text(kind: JavascriptKind) bool {
    return switch (kind) {
        .jsx_chars, .jsx_entity => true,
        else => false,
    };
}

pub fn present(front: *const Front) bool {
    assert(front.language == .javascript or front.language == .typescript);

    if (front.node_count() == 0) return false;

    const root = front.root_as(JavascriptView);

    for (root.tree.slice()) |node| {
        if (node.kind == .jsx_element) return true;
    }

    return false;
}

pub fn splits_text(front: *const Front, offset: u32) bool {
    assert(front.node_count() > 0);
    assert(offset > 0);

    const root = front.root_as(JavascriptView);
    const index = token_at_or_after(root.tokens, offset);
    if (index >= root.tokens.len) return false;
    if (!is_text(root.raw[index])) return false;

    const source = front.source;
    const held = root.tokens[index];
    if (held.offset >= offset) return false;

    var first = index;
    var before = has_words(source[held.offset..offset]);

    for (0..index) |_| {
        if (before) break;
        if (first == 0) break;
        if (!is_text(root.raw[first - 1])) break;

        first -= 1;
        before = has_words(root.tokens[first].text(source));
    }

    if (!before) return false;

    var last = index;
    var after = has_words(source[offset..held.end()]);

    for (index..root.tokens.len) |_| {
        if (after) break;
        if (last + 1 >= root.tokens.len) break;
        if (!is_text(root.raw[last + 1])) break;

        last += 1;
        after = has_words(root.tokens[last].text(source));
    }

    assert(first <= index);
    assert(last >= index);

    return after;
}

pub fn token_at_or_after(tokens: []const Token, offset: u32) u32 {
    assert(tokens.len <= std.math.maxInt(u32));
    assert(offset < std.math.maxInt(u32));

    var low: u32 = 0;
    var high: u32 = @intCast(tokens.len);

    for (0..search_steps_max) |_| {
        if (low >= high) break;

        const middle = low + (high - low) / 2;

        if (tokens[middle].end() <= offset) {
            low = middle + 1;
        } else {
            high = middle;
        }
    } else unreachable;

    assert(low <= tokens.len);

    return low;
}

fn has_words(text: []const u8) bool {
    assert(text.len <= std.math.maxInt(u32));

    return std.mem.trim(u8, text, whitespace).len > 0;
}
