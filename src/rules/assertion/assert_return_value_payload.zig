const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const assert_return_value = @import("assert_return_value.zig");
const assert_return_value_captures = @import("assert_return_value_captures.zig");
const assert_return_value_declared = @import("assert_return_value_declared.zig");
const Context = @import("../context.zig");
const Enclosures = @import("../enclosures.zig");
const Path = assert_return_value.Path;
const RustView = scylla.rust.View;
const Token = scylla.Token;
const word_in = scylla.scan.word_in;
const binding_mode_words = [_][]const u8{ "&", "mut", "ref" };
const branch_slot = Enclosures.slot_of(.branch).?;
const capture_opening_words = [_][]const u8{ ")", "*", "|" };
const wrapper_words = [_][]const u8{ "Ok", "Some" };

pub fn asserts_a_payload(
    context: *const Context,
    assertion: []const Token,
    path: *const Path,
    written_at: ?u32,
) bool {
    assert(assertion.len <= context.tokens.len);
    assert(path.count > 0);

    for (assertion) |token| {
        if (token.kind != .identifier) continue;

        const subject = subject_of(context, token) orelse continue;
        if (!spells(context, subject, path)) continue;

        const stale = if (written_at) |written| subject[0].offset <= written else false;
        if (!stale) return true;
    }

    return false;
}

pub fn subject_of(context: *const Context, name: Token) ?[]const Token {
    assert(name.kind == .identifier);
    assert(name.end() <= context.source.len);

    const subject = switch (context.front.language) {
        .rust => rust_subject(context, name),
        .zig => zig_subject(context, name),
        .css, .go, .javascript, .markup, .odin, .python, .typescript => null,
    };

    return assert_return_value.without_comments(subject orelse return null);
}

fn rust_subject(context: *const Context, name: Token) ?[]const Token {
    assert(context.front.language == .rust);
    assert(name.kind == .identifier);

    const innermost = context.enclosures.innermost(context.front, .{
        .offset = name.offset,
        .slot = branch_slot,
    });

    var branch = switch (innermost) {
        .absent, .unordered => return null,
        .found => |position| context.view(position),
    };

    for (0..scylla.limits.parse_depth_max) |_| {
        if (rust_condition_subject(context, branch.rust, name)) |subject| return subject;

        branch = branch.ancestor_of(.branch) orelse return null;
    }

    return null;
}

fn rust_condition_subject(
    context: *const Context,
    branch: RustView,
    name: Token,
) ?[]const Token {
    assert(name.kind == .identifier);
    assert(branch.span().contains(name.offset));

    if (branch.kind() != .expr_if) return null;

    const condition = branch.child_at(0) orelse return null;
    const body = branch.child_at(1) orelse return null;
    if (condition.kind() != .expr_let) return null;
    if (!body.span().contains(name.offset)) return null;

    const pattern = condition.child_at(0) orelse return null;
    const subject = condition.child_at(1) orelse return null;
    if (!rust_pattern_unwraps(context, pattern, context.text(name))) return null;
    return context.tokens_in(subject.span());
}

fn rust_pattern_unwraps(context: *const Context, pattern: RustView, name: []const u8) bool {
    assert(name.len > 0);
    assert(pattern.span().end() <= context.source.len);

    if (pattern.kind() != .pat_tuple_struct) return false;

    var children = pattern.children();
    const constructor = children.next() orelse return false;
    const value = children.next() orelse return false;
    if (children.next() != null) return false;
    if (!word_in(&wrapper_words, context.span_text(constructor.span()))) return false;

    const tokens = assert_return_value.without_comments(context.tokens_in(value.span()));
    if (tokens.len == 0) return false;

    for (tokens[0 .. tokens.len - 1]) |token| {
        if (!word_in(&binding_mode_words, context.text(token))) return false;
    }

    return std.mem.eql(u8, context.text(tokens[tokens.len - 1]), name);
}

fn zig_subject(context: *const Context, name: Token) ?[]const Token {
    assert(context.front.language == .zig);
    assert(name.kind == .identifier);

    const captured = assert_return_value_captures.captured_by(context, name) orelse return null;
    if (captured.step != .unwrap) return null;
    if (captured.subject.len == 0) return null;

    const bound = assert_return_value_declared.binding_of(context, name.span()) orelse return null;
    const declared_at = context.front.bindings().at(bound).name.offset;
    const start = context.lexer_index_from(captured.subject[captured.subject.len - 1].end());
    const end = context.lexer_index_from(declared_at);
    if (start > end) return null;

    for (context.tokens[start..end]) |token| {
        if (!Token.is_significant(token.kind)) continue;
        if (!word_in(&capture_opening_words, context.text(token))) return null;
    }

    return captured.subject;
}

fn spells(context: *const Context, tokens: []const Token, path: *const Path) bool {
    assert(path.count > 0);
    assert(tokens.len <= context.tokens.len);

    if (tokens.len != path.count * 2 - 1) return false;

    for (tokens, 0..) |token, index| {
        if (index % 2 == 1) {
            if (!token.is_punctuation(.dot)) return false;

            continue;
        }

        if (token.kind != .identifier) return false;
        if (!std.mem.eql(u8, context.text(token), path.segments[index / 2])) return false;
    }

    return true;
}
