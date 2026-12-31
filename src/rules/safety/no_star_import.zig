const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const languages = @import("../../linter.zig").languages;
const safety = @import("../safety.zig");
const scan = scylla.scan;
const stream = scylla.stream;
const testing = @import("../testing.zig");
const Context = @import("../context.zig");
const Language = scylla.Language;
const Rule = scylla.Rule;
const Sink = scylla.rule.Sink;
const Token = scylla.Token;

const CfgKind = enum {
    all,
    any,
    not,
};

const CfgFrame = struct {
    arm_count: u32,
    kind: CfgKind,
    result: bool,

    fn apply(frame: *CfgFrame, value: bool) void {
        assert(frame.arm_count < std.math.maxInt(u32));

        frame.arm_count += 1;

        switch (frame.kind) {
            .all => frame.result = frame.result or value,
            .any => frame.result = frame.result and value,
            .not => {},
        }

        assert(frame.arm_count > 0);
    }

    fn resolved(frame: *const CfgFrame) bool {
        assert(frame.arm_count <= std.math.maxInt(u32));

        const value = switch (frame.kind) {
            .all => frame.arm_count > 0 and frame.result,
            .any => frame.arm_count > 0 and frame.result,
            .not => false,
        };

        if (frame.kind == .not) assert(!value);

        return value;
    }
};

const CfgStep = enum {
    done,
    invalid,
    next,
};

const TokenRange = struct {
    end: u32,
    start: u32,
};

const UsePath = struct {
    depth: u32,
    depth_beyond: u32,
    depth_super: u32,
    reach: Reach,

    const Reach = enum {
        beyond,
        root,
        super,
    };

    const root: UsePath = .{
        .depth = 0,
        .depth_beyond = use_depth_none,
        .depth_super = use_depth_none,
        .reach = .root,
    };

    fn advance(path: *UsePath, token: Token, text: []const u8) void {
        assert(token.length == text.len);
        assert(path.depth < use_depth_none);

        switch (token.kind) {
            .block_end => path.group_close(),
            .block_start => path.group_open(),
            .identifier, .keyword => path.segment(text),
            .punctuation => |punctuation| {
                if (punctuation == .comma) path.item_open();
            },
            else => {},
        }
    }

    fn group_close(path: *UsePath) void {
        if (path.depth == 0) return;

        path.depth -= 1;

        if (path.depth < path.depth_beyond) path.depth_beyond = use_depth_none;
        if (path.depth < path.depth_super) path.depth_super = use_depth_none;

        path.item_open();

        assert(path.depth_beyond == use_depth_none or path.depth_beyond <= path.depth);
        assert(path.depth_super == use_depth_none or path.depth_super <= path.depth);
    }

    fn group_open(path: *UsePath) void {
        assert(path.depth < use_depth_none - 1);

        path.depth += 1;

        switch (path.reach) {
            .beyond => path.depth_beyond = @min(path.depth_beyond, path.depth),
            .root => {},
            .super => path.depth_super = @min(path.depth_super, path.depth),
        }

        assert(path.depth > 0);
    }

    fn item_open(path: *UsePath) void {
        const is_beyond = path.depth >= path.depth_beyond;
        const is_super = path.depth >= path.depth_super;

        path.reach = if (is_beyond) .beyond else if (is_super) .super else .root;

        if (path.depth == 0) assert(path.reach == .root);
    }

    fn segment(path: *UsePath, text: []const u8) void {
        assert(text.len > 0);

        const is_super = path.reach == .root and std.mem.eql(u8, text, super_word);

        path.reach = if (is_super) .super else .beyond;

        assert(path.reach != .root);
    }
};

pub const rule: Rule = .{
    .citations = &.{
        .{
            .standard = "TigerStyle",
            .text = "\"Declare variables at the smallest possible scope, and minimize the " ++
                "number of variables in scope, to reduce the probability that variables are " ++
                "misused.\"",
        },
        .{
            .standard = "NASA",
            .text = "NASA P10 Rule 6: \"Data objects must be declared at the smallest possible " ++
                "level of scope.\"",
        },
    },
    .code = "TS011",
    .default_on = true,
    .description = "An import names what it brings in, so a reader can tell where a name came " ++
        "from.",
    .explanation = "",
    .fix_title = "",
    .fixable = .never,
    .group = .stable,
    .name = "no-star-import",
    .severity = .warning,
    .summary = "An import must name what it brings in",
    .url = "",
};

const alias_word = "as";
const attribute_count_max: u32 = 64;
const configuration_depth_max: u32 = 16;
const configuration_word = "cfg";
const macro_sigil = "$";
const message = "the import brings in every name";
const module_word = "mod";
const pub_word = "pub";
const super_word = "super";
const test_word = "test";
const type_word = "type";
const use_depth_none: u32 = std.math.maxInt(u32);
const visibility_inner_words = [_][]const u8{ "crate", "in", "self", "super" };

pub fn run(context: *const Context, sink: *Sink) void {
    const tokens = context.tokens;

    assert(tokens.len <= std.math.maxInt(u32));

    const scripted = context.front.language == .javascript or context.front.language == .typescript;

    if (scripted) {
        javascript_run(context, sink);

        return;
    }

    for (tokens, 0..) |token, position| {
        const index: u32 = @intCast(position);

        if (!token.is_keyword(.import)) continue;
        if (!opens_an_import(context, index)) continue;

        const end = import_end(context, index + 1);

        assert(end > index);

        if (context.front.language == .rust) {
            rust_use_report(context, sink, .{ .end = end, .start = index + 1 });

            continue;
        }

        for (index + 1..end) |offset| {
            if (!wildcard(context, @intCast(offset))) continue;

            const anchor = wildcard_start(context, @intCast(offset));

            sink.report(tokens[anchor].span(), message);
        }
    }
}

fn rust_use_report(context: *const Context, sink: *Sink, range: TokenRange) void {
    assert(context.front.language == .rust);
    assert(range.start > 0);
    assert(range.start <= range.end);

    const tokens = context.tokens;
    var in_test_module: ?bool = null;
    var path: UsePath = .root;

    for (tokens[range.start..range.end], range.start..) |token, position| {
        const index: u32 = @intCast(position);

        path.advance(token, context.text(token));

        if (!wildcard(context, index)) continue;

        if (path.reach == .super) {
            const enclosed = in_test_module orelse test_module_encloses(context, range.start - 1);

            in_test_module = enclosed;

            if (enclosed) continue;
        }

        sink.report(tokens[wildcard_start(context, index)].span(), message);
    }
}

fn javascript_run(context: *const Context, sink: *Sink) void {
    assert(context.front.language == .javascript or context.front.language == .typescript);
    assert(context.front.node_count() <= std.math.maxInt(u32));

    var imports = context.views(.import);

    for (0..imports.remaining) |_| {
        const node = imports.next() orelse break;
        const view = node.javascript;
        if (view.kind() != .export_statement) continue;

        const star = view.token_first(.star) orelse continue;

        assert(star < view.token_count());

        sink.report(view.token_at(star).span(), message);
    }
}

fn wildcard(context: *const Context, offset: u32) bool {
    assert(offset < context.tokens.len);

    const tokens = context.tokens;
    const candidate = tokens[offset];

    if (!candidate.is_punctuation(.star)) {
        if (!candidate.is_punctuation(.dot)) return false;
        if (context.front.language != .go) return false;

        const following = next_non_inline_comment(context, offset + 1) orelse return false;
        return tokens[following].kind == .string;
    }

    if (!opens_a_glob(context, offset)) return false;

    const next = stream.significant_next(
        tokens,
        .{ .from = offset + 1, .until = @intCast(tokens.len) },
    ) orelse return true;

    assert(tokens[next].offset >= candidate.end());

    return !std.mem.eql(u8, context.text(tokens[next]), alias_word);
}

fn next_non_inline_comment(context: *const Context, start: u32) ?u32 {
    assert(start <= context.tokens.len);
    assert(context.tokens.len <= std.math.maxInt(u32));

    for (context.tokens[start..], start..) |token, position| {
        if (token.kind != .comment) return @intCast(position);
        if (std.mem.findScalar(u8, context.text(token), '\n') != null) return null;
    }

    return null;
}

fn opens_a_glob(context: *const Context, star: u32) bool {
    assert(star < context.tokens.len);

    const tokens = context.tokens;
    const previous = stream.significant_previous(tokens, star) orelse return false;
    const token = tokens[previous];

    if (context.front.language == .rust) {
        if (separates_a_macro_repetition(context, previous)) return false;
    }

    if (context.is_path_separator(token)) return true;
    if (token.is_keyword(.import)) return true;
    if (context.front.language == .rust) return opens_a_use_tree_item(token);
    if (!std.mem.eql(u8, context.text(token), type_word)) return false;

    const before = stream.significant_previous(tokens, previous) orelse return false;

    assert(before < previous);

    return tokens[before].is_keyword(.import);
}

fn opens_a_use_tree_item(token: Token) bool {
    if (token.is_punctuation(.comma)) return true;
    return token.kind == .block_start;
}

fn separates_a_macro_repetition(context: *const Context, separator: u32) bool {
    assert(separator < context.tokens.len);
    assert(context.front.language == .rust);

    const tokens = context.tokens;
    const close = stream.significant_previous(tokens, separator) orelse return false;
    if (!tokens[close].is_punctuation(.paren_close)) return false;

    const open = context.pairs.open_of(close) orelse return false;
    const sigil = stream.significant_previous(tokens, open) orelse return false;

    assert(sigil < open);

    return std.mem.eql(u8, context.text(tokens[sigil]), macro_sigil);
}

fn wildcard_start(context: *const Context, star: u32) u32 {
    assert(star < context.tokens.len);

    const tokens = context.tokens;
    var cursor = star;

    for (0..star) |_| {
        const separator = stream.significant_previous(tokens, cursor) orelse break;
        if (!context.is_path_separator(tokens[separator])) break;

        const segment = stream.significant_previous(tokens, separator) orelse {
            cursor = separator;

            break;
        };

        if (is_path_segment(tokens[segment])) {
            cursor = segment;

            continue;
        }

        cursor = separator;

        break;
    }

    assert(cursor <= star);

    return cursor;
}

fn is_path_segment(token: Token) bool {
    assert(token.length <= std.math.maxInt(u32) - token.offset);

    const segment = switch (token.kind) {
        .identifier => true,
        .keyword => !token.is_keyword(.import),
        else => false,
    };

    if (segment) assert(!token.is_keyword(.import));

    return segment;
}

fn test_module_encloses(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    const tokens = context.tokens;
    const brace = block_start_before(context, index);
    if (tokens[brace].kind != .block_start) return false;

    const name = stream.significant_previous(tokens, brace) orelse return false;
    if (tokens[name].kind != .identifier) return false;

    const mod_keyword = stream.significant_previous(tokens, name) orelse return false;
    if (!std.mem.eql(u8, context.text(tokens[mod_keyword]), module_word)) return false;

    var cursor = step_over_rust_visibility(context, mod_keyword) orelse mod_keyword;

    for (0..attribute_count_max) |_| {
        const close = stream.significant_previous(tokens, cursor) orelse return false;
        if (!tokens[close].is_punctuation(.bracket_close)) return false;

        const open = context.pairs.open_of(close) orelse return false;
        const hash = stream.significant_previous(tokens, open) orelse return false;
        if (!std.mem.eql(u8, context.text(tokens[hash]), "#")) return false;

        if (attribute_requires_test(context, .{ .end = close, .start = open + 1 })) return true;

        cursor = hash;
    }

    return false;
}

fn attribute_requires_test(context: *const Context, range: TokenRange) bool {
    assert(range.start <= range.end);
    assert(range.end <= context.tokens.len);

    const tokens = context.tokens;
    const name = stream.significant_next(
        tokens,
        .{ .from = range.start, .until = range.end },
    ) orelse return false;

    if (tokens[name].kind != .identifier) return false;
    if (!std.mem.eql(u8, context.text(tokens[name]), configuration_word)) return false;

    const open = stream.significant_next(
        tokens,
        .{ .from = name + 1, .until = range.end },
    ) orelse return false;

    if (!tokens[open].is_punctuation(.paren_open)) return false;

    const close = context.pairs.partner_of(open) orelse return false;
    if (close >= range.end) return false;

    const trailing = stream.significant_next(tokens, .{ .from = close + 1, .until = range.end });
    if (trailing != null) return false;

    return configuration_predicate_requires_test(context, .{ .end = close, .start = open + 1 });
}

fn configuration_predicate_requires_test(context: *const Context, range: TokenRange) bool {
    assert(range.start <= range.end);
    assert(range.end <= context.tokens.len);

    const tokens = context.tokens;
    var stack: [configuration_depth_max]CfgFrame = undefined;
    var depth: u32 = 1;

    stack[0] = .{ .arm_count = 0, .kind = .all, .result = false };

    var cursor = range.start;

    for (0..range.end - range.start + 1) |_| {
        if (cursor >= range.end) break;

        const token = tokens[cursor];

        cursor += 1;

        if (!Token.is_significant(token.kind)) continue;
        if (token.is_punctuation(.comma)) continue;

        if (token.is_punctuation(.paren_close)) {
            if (depth <= 1) return false;

            depth -= 1;
            stack[depth - 1].apply(stack[depth].resolved());

            continue;
        }

        if (token.kind != .identifier) {
            stack[depth - 1].apply(false);

            continue;
        }

        switch (configuration_step_identifier(context, &.{
            .cursor = &cursor,
            .depth = &depth,
            .range = range,
            .stack = &stack,
            .token = token,
        })) {
            .done => {},
            .invalid => return false,
            .next => {},
        }
    }

    if (depth != 1) return false;
    return stack[0].resolved();
}

fn configuration_step_identifier(
    context: *const Context,
    state: *const struct {
        cursor: *u32,
        depth: *u32,
        range: TokenRange,
        stack: *[configuration_depth_max]CfgFrame,
        token: Token,
    },
) CfgStep {
    assert(state.depth.* >= 1);
    assert(state.depth.* <= configuration_depth_max);

    const tokens = context.tokens;
    const next = stream.significant_next(
        tokens,
        .{ .from = state.cursor.*, .until = state.range.end },
    );

    if (next) |following| {
        if (tokens[following].is_punctuation(.paren_open)) {
            if (configuration_combinator_kind(context.text(state.token))) |kind| {
                if (state.depth.* >= configuration_depth_max) return .invalid;

                state.stack[state.depth.*] = .{
                    .arm_count = 0,
                    .kind = kind,
                    .result = kind == .any,
                };
                state.depth.* += 1;
                state.cursor.* = following + 1;

                return .next;
            }

            const close = context.pairs.partner_of(following) orelse return .invalid;
            if (close >= state.range.end) return .invalid;

            state.stack[state.depth.* - 1].apply(false);
            state.cursor.* = close + 1;

            return .next;
        }

        if (tokens[following].is_punctuation(.assign)) {
            state.stack[state.depth.* - 1].apply(false);

            const value = stream.significant_next(
                tokens,
                .{ .from = following + 1, .until = state.range.end },
            ) orelse return .invalid;

            state.cursor.* = value + 1;

            return .next;
        }
    }

    state.stack[state.depth.* - 1].apply(std.mem.eql(u8, context.text(state.token), test_word));

    return .done;
}

fn configuration_combinator_kind(text: []const u8) ?CfgKind {
    assert(text.len > 0);
    assert(text.len <= std.math.maxInt(u32));

    if (std.mem.eql(u8, text, "all")) return .all;
    if (std.mem.eql(u8, text, "any")) return .any;
    if (std.mem.eql(u8, text, "not")) return .not;
    return null;
}

fn block_start_before(context: *const Context, index: u32) u32 {
    assert(index < context.tokens.len);

    var depth: u32 = 0;
    var cursor = index;

    for (0..index) |_| {
        cursor -= 1;

        const token = context.tokens[cursor];

        if (token.kind == .block_end) {
            depth += 1;

            continue;
        }

        if (token.kind != .block_start) continue;
        if (depth == 0) break;

        depth -= 1;
    }

    assert(cursor <= index);

    return cursor;
}

fn import_end(context: *const Context, start: u32) u32 {
    assert(start <= context.tokens.len);

    var depth: u32 = 0;

    const end: u32 = end: for (context.tokens[start..], start..) |token, position| {
        const offset: u32 = @intCast(position);

        if (token.kind == .block_start) {
            if (depth == 0) {
                if (!groups_a_path(context, offset)) break :end offset;
            }
        }

        if (token.is_punctuation(.paren_open)) depth += 1;
        if (token.kind == .block_start) depth += 1;

        if (closes_an_import_group(token)) {
            if (depth == 0) break :end offset;

            depth -= 1;
        }

        if (depth == 0) {
            if (terminates_an_import(context, token)) break :end offset;
        }
    } else @intCast(context.tokens.len);

    assert(end >= start);
    assert(end <= context.tokens.len);

    return end;
}

fn closes_an_import_group(token: Token) bool {
    assert(token.length <= std.math.maxInt(u32) - token.offset);

    const closes = switch (token.kind) {
        .block_end => true,
        .punctuation => |punctuation| punctuation == .paren_close,
        else => false,
    };

    if (closes) assert(token.closes_a_group_or_block());
    if (closes) assert(!token.opens_a_group_or_block());

    return closes;
}

fn terminates_an_import(context: *const Context, token: Token) bool {
    assert(token.end() <= context.source.len);

    const terminal = switch (token.kind) {
        .comment => std.mem.findScalar(u8, context.text(token), '\n') != null,
        .newline => true,
        .punctuation => |punctuation| punctuation == .semicolon,
        else => false,
    };

    if (terminal) assert(token.kind != .identifier);
    if (terminal) assert(!token.opens_a_group_or_block());

    return terminal;
}

fn groups_a_path(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    const previous = stream.significant_previous(context.tokens, index) orelse return false;
    const before = context.tokens[previous];

    assert(before.offset < context.tokens[index].offset);

    if (before.is_punctuation(.colon)) return true;
    if (context.front.language != .rust) return false;
    return before.is_keyword(.import);
}

fn opens_an_import(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    if (opens_at_boundary(context, index)) return true;

    const visibility = step_over_rust_visibility(context, index) orelse return false;

    assert(visibility < index);

    return opens_at_boundary(context, visibility);
}

fn opens_at_boundary(context: *const Context, index: u32) bool {
    assert(index <= context.tokens.len);

    if (index == 0) return true;
    if (context.tokens[index - 1].is_punctuation(.bracket_close)) return true;
    return safety.follows_a_statement_or_header(context, index);
}

fn step_over_rust_visibility(context: *const Context, index: u32) ?u32 {
    assert(index <= context.tokens.len);

    if (context.front.language != .rust) return null;

    const tokens = context.tokens;
    const previous = stream.significant_previous(tokens, index) orelse return null;

    if (std.mem.eql(u8, context.text(tokens[previous]), pub_word)) {
        assert(previous < index);

        return previous;
    }

    if (!tokens[previous].is_punctuation(.paren_close)) return null;

    const open = context.pairs.open_of(previous) orelse return null;
    const before_open = stream.significant_previous(tokens, open) orelse return null;
    if (!std.mem.eql(u8, context.text(tokens[before_open]), pub_word)) return null;

    const inner_first = stream.significant_next(
        tokens,
        .{ .from = open + 1, .until = previous },
    ) orelse return null;

    if (!scan.word_in(&visibility_inner_words, context.text(tokens[inner_first]))) return null;

    assert(before_open < index);

    return before_open;
}

fn expect_count(language: Language, source: []const u8, expected: u32) !void {
    assert(languages.linted_set.contains(language));
    assert(source.len > 0);
    assert(expected <= testing.limits.diagnostic_count_max);

    var findings = try testing.analyze(@This(), language, source);
    defer findings.deinit();

    if (findings.count() != expected) findings.print();

    try std.testing.expectEqual(expected, findings.count());
}

test "a star import under an attribute is reported" {
    try expect_count(.rust, "#[cfg(unix)]\nuse unix::*;\n", 1);
}

test "a public re export is reported" {
    try expect_count(.rust, "pub use unix::*;\n", 1);
}

test "a crate visible re export is reported" {
    try expect_count(.rust, "pub(crate) use std::fmt::*;\n", 1);
}

test "a super glob inside a test module is quiet" {
    try testing.expect_quiet(@This(), .rust, "#[cfg(test)]\nmod tests {\n    use super::*;\n}\n");
}

test "a super glob outside a test module is reported" {
    try expect_count(.rust, "use super::*;\n\nmod inner {\n    use super::*;\n}\n", 2);
}

test "a star import inside a function is reported" {
    try expect_count(.python, "def run():\n    from os import *\n", 1);
}

test "a star import is reported" {
    try expect_count(.python, "from module import *\n", 1);
}

test "a wildcard is reported once per wildcard" {
    const source = "use std::io::*;\nuse foo::{bar::*, baz::*};\nfn f() {}\n";

    try testing.expect_anchors(@This(), .rust, source, &.{ .{ 1, 5 }, .{ 2, 11 }, .{ 2, 19 } });
}

test "a wildcard anchors past a path keyword" {
    try testing.expect_anchors(@This(), .rust, "use crate::error::*;\nfn f() {}\n", &.{.{ 1, 5 }});
}

test "a python wildcard anchors at the star" {
    try testing.expect_anchors(@This(), .python, "from os.path import *\n", &.{.{ 1, 21 }});
}

test "a product or a power in an export is not a wildcard" {
    const source = "export const area = width * height;\nexport const limit = 2 ** 31;\n";

    try testing.expect_quiet(@This(), .typescript, source);
}

test "a glob inside a use group is a wildcard" {
    try expect_count(.rust, "use std::cmp::Ordering::{self, *};\nuse crate::{*};\nfn f() {}\n", 2);
}

test "a type only export of every name is a wildcard" {
    try expect_count(.typescript, "export type * from \"./kinds\";\n", 1);
    try expect_count(.javascript, "export * from \"./kinds\";\n", 1);
}

test "a python star import on the line of a header is reported" {
    const source = "if True: from a import *\n" ++
        "else: from b import *\n" ++
        "try: from c import *\n" ++
        "except ValueError: from d import *\n" ++
        "with ctx: from e import *\n";

    try testing.expect_anchors(@This(), .python, source, &.{
        .{ 1, 24 },
        .{ 2, 21 },
        .{ 3, 20 },
        .{ 4, 34 },
        .{ 5, 25 },
    });
}

test "a python named import on the line of a header is quiet" {
    const source = "if True: from a import name\ntry: from b import other\n" ++
        "except ValueError: x = a * b\n";

    try testing.expect_quiet(@This(), .python, source);
}

test "a javascript export star without a preceding semicolon is reported" {
    const after_export = "export { a } from \"./a\"\nexport * from \"./b\"\n";
    const after_import = "import { a } from \"./a\"\nexport * from \"./b\"\n";
    const after_const = "const a = 1\nexport * from \"./b\"\nexport type * from \"./c\"\n";

    try testing.expect_anchors(@This(), .javascript, after_export, &.{.{ 2, 8 }});
    try testing.expect_anchors(@This(), .javascript, after_import, &.{.{ 2, 8 }});
    try testing.expect_anchors(@This(), .typescript, after_const, &.{ .{ 2, 8 }, .{ 3, 13 } });
}

test "a javascript export star with comments before the star is reported and aliases stay quiet" {
    const reported = "export /* all */ * from \"./x\";\n" ++
        "export /* a */ type /* b */ * /* c */ from \"./y\";\n";

    const quiet = "export * as ns from \"./x\";\n" ++
        "export * /* alias */ as other from \"./y\";\n" ++
        "export type * as types from \"./z\";\n" ++
        "import * as all from \"./w\";\n" ++
        "export function* gen() {}\n" ++
        "export default a * b;\n";

    try testing.expect_anchors(@This(), .typescript, reported, &.{ .{ 1, 18 }, .{ 2, 29 } });
    try testing.expect_quiet(@This(), .typescript, quiet);
}

test "a rust glob behind a pub in path visibility is reported" {
    const source =
        \\mod outer {
        \\    mod inner {
        \\        pub struct Item;
        \\    }
        \\    mod middle {
        \\        pub(in crate::outer) use super::inner::*;
        \\        pub(in crate::outer::middle) use super::inner::*;
        \\        pub(super) use super::inner::*;
        \\    }
        \\}
        \\
    ;

    try testing.expect_anchors(@This(), .rust, source, &.{
        .{ 6, 34 },
        .{ 7, 42 },
        .{ 8, 24 },
    });
}

test "a rust use tree opening with a brace reports every glob" {
    const source =
        \\use {std::io::*, std::fmt::*};
        \\pub use {std::collections::*};
        \\use ::{std::collections::*};
        \\use std::{collections::{hash_map::*}};
        \\
    ;

    try testing.expect_anchors(@This(), .rust, source, &.{
        .{ 1, 6 },
        .{ 1, 18 },
        .{ 2, 10 },
        .{ 3, 8 },
        .{ 4, 25 },
    });
}

test "a rust test module exempts only use super star itself" {
    const source =
        \\#[cfg(test)]
        \\mod tests {
        \\    use super::*;
        \\    use super::sibling::*;
        \\    use self::fixtures::*;
        \\    use super::super::*;
        \\    use self::*;
        \\}
        \\
    ;

    try testing.expect_anchors(@This(), .rust, source, &.{
        .{ 4, 9 },
        .{ 5, 9 },
        .{ 6, 9 },
        .{ 7, 9 },
    });
}

test "a rust test module exempts a wildcard whose path through brace groups is super" {
    const quiet = [_][]const u8{
        "super::{*};",
        "super::{*,};",
        "super::{{*}};",
        "{super::*};",
        "{super::{*}};",
        "super::{*, sibling::Item};",
        "super::{sibling::{deep::Item, Other}, *};",
        "super :: /* all */ { /* every */ * };",
    };

    for (quiet) |tree| {
        var buffer: [128]u8 = undefined;
        const module = "#[cfg(test)]\nmod tests {{\n    use {s}\n}}\n";
        const source = try std.mem.print(&buffer, module, .{tree});

        try testing.expect_quiet(@This(), .rust, source);
    }

    const reported =
        \\#[cfg(test)]
        \\mod tests {
        \\    use super::{sibling::*, *};
        \\    use super::{*, sibling::{*}};
        \\    use {super::sibling::*, super::*};
        \\    use super::{super::*};
        \\    use super::super::{*};
        \\    use {self::*, super::*};
        \\}
        \\
        \\mod plain {
        \\    use super::{*};
        \\}
        \\
    ;

    try testing.expect_anchors(@This(), .rust, reported, &.{
        .{ 3, 17 },
        .{ 4, 30 },
        .{ 5, 10 },
        .{ 6, 17 },
        .{ 7, 24 },
        .{ 8, 10 },
        .{ 12, 17 },
    });
}

test "a star that repeats a macro group is no wildcard" {
    const source =
        \\macro_rules! bring {
        \\    ($($name:ident)::*) => {
        \\        use crate::sibling::{$($name),*};
        \\        use $($name)::*;
        \\        use $($name)::*::*;
        \\        use $crate::sibling::*;
        \\    };
        \\}
        \\
    ;

    try testing.expect_anchors(@This(), .rust, source, &.{ .{ 5, 24 }, .{ 6, 14 } });
}

test "a rust test module is recognized across stacked, inline, commented, and all cfg attributes" {
    const quiet =
        \\#[cfg(test)]
        \\#[allow(unused)]
        \\mod tests_a {
        \\    use super::*;
        \\}
        \\
        \\#[cfg(test)]
        \\#[cfg(windows)]
        \\mod windows {
        \\    use super::*;
        \\}
        \\
        \\#[cfg(test)] mod inline_tests { use super::*; }
        \\
        \\#[cfg(test)] // the tests
        \\mod commented_tests {
        \\    use super::*;
        \\}
        \\
        \\#[cfg(all(test, unix))]
        \\mod unix_tests {
        \\    use super::*;
        \\}
        \\
    ;

    const reported =
        \\#[cfg(any(test, feature = "x"))]
        \\mod shared {
        \\    use super::*;
        \\}
        \\
        \\#[cfg(not(test))]
        \\mod prod {
        \\    use super::*;
        \\}
        \\
        \\#[cfg(feature = "test")]
        \\mod feat {
        \\    use super::*;
        \\}
        \\
        \\#[cfg(test)]
        \\fn helper() {}
        \\mod plain {
        \\    use super::*;
        \\}
        \\
    ;

    try testing.expect_quiet(@This(), .rust, quiet);
    try testing.expect_anchors(@This(), .rust, reported, &.{
        .{ 3, 9 },
        .{ 8, 9 },
        .{ 13, 9 },
        .{ 19, 9 },
    });
}

test "a rust glob under a leading double colon anchors at the leading colons" {
    const source =
        \\use ::std::io::*;
        \\pub use ::std::fmt::*;
        \\use std::io::*;
        \\
    ;

    try testing.expect_anchors(@This(), .rust, source, &.{
        .{ 1, 5 },
        .{ 2, 9 },
        .{ 3, 5 },
    });
}

test "a go dot import with an inline comment before the path is reported" {
    const grouped =
        \\package main
        \\
        \\import (
        \\    . /* dot */ "os"
        \\    . "strings"
        \\)
        \\
    ;

    const single = "package main\n\nimport . /* dot */ \"os\"\n";

    try testing.expect_anchors(@This(), .go, grouped, &.{ .{ 4, 5 }, .{ 5, 5 } });
    try testing.expect_anchors(@This(), .go, single, &.{.{ 3, 8 }});
}
