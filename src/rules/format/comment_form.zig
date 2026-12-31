const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const languages = @import("../../linter.zig").languages;
const naming = @import("../naming.zig");
const scan = scylla.scan;
const testing = @import("../testing.zig");
const unicode = scylla.unicode;
const Context = @import("../context.zig");
const PythonKind = scylla.python.Kind;
const Rule = scylla.Rule;
const Sink = scylla.rule.Sink;
const Span = scylla.Span;
const Token = scylla.Token;
const ZigKind = scylla.zig.Kind;
const ascii_whitespace = scan.ascii_whitespace;

const CommentLine = struct {
    aligned: u32,
    body: Span,
    bridged_url: bool,
    column: u32,
    line: u32,
    listed: bool,
    marker: u32,
    paren_depth: u32,
    prose: bool,
    shared: bool,
    start: u32,
    trailing: bool,
};

const Fence = struct {
    attribute_end: u32 = 0,
    example_output_line: u32 = 0,
    metadata_last: u32 = 0,
    metadata_scanned: u32 = 0,
    mode: Mode = .closed,

    const Mode = enum {
        closed,
        code_fence,
        example_output,
        metadata,
    };

    fn pass(fence: *Fence, context: *const Context, index: u32) void {
        assert(index < context.tokens.len);
        assert(context.tokens[index].kind != .comment);

        if (fence.mode == .closed) return;
        if (context.tokens[index].kind == .newline) return;

        const literal_fence = fence.mode == .metadata or fence.mode == .example_output;

        if (literal_fence) {
            fence.mode = .closed;

            return;
        }

        if (index < fence.attribute_end) return;

        fence.attribute_end = attribute_end_at(context, index) orelse {
            fence.mode = .closed;

            return;
        };

        assert(fence.attribute_end > index);
    }

    fn reads(fence: *Fence, context: *const Context, comment: *const CommentLine) bool {
        assert(!comment.trailing);
        assert(comment.body.end() <= context.source.len);

        if (fence.mode == .example_output) {
            if (comment.line == fence.example_output_line + 1) {
                fence.example_output_line = comment.line;

                return false;
            }

            fence.mode = .closed;
        }

        switch (fence.mode) {
            .closed => {
                if (fences(context, comment)) {
                    fence.mode = .code_fence;

                    return false;
                }

                if (context.front.language == .python) {
                    if (fence.opens_metadata(context, comment.line)) return false;
                    if (is_script_metadata_mark(context, comment)) return false;
                }

                if (context.front.language == .go) {
                    if (opens_go_example_output(context, comment)) {
                        fence.mode = .example_output;
                        fence.example_output_line = comment.line;

                        return false;
                    }
                }

                return true;
            },
            .code_fence => {
                if (fences(context, comment)) fence.mode = .closed;

                return false;
            },
            .example_output => unreachable,
            .metadata => {
                if (comment.line >= fence.metadata_last) fence.mode = .closed;

                return false;
            },
        }
    }

    fn opens_metadata(fence: *Fence, context: *const Context, line: u32) bool {
        assert(fence.mode == .closed);
        assert(line < context.line_count());

        if (line < fence.metadata_scanned) return false;
        if (!opens_script_metadata(context.line_text(line))) return false;

        var last: ?u32 = null;

        fence.metadata_scanned = line + 1;

        for (line + 1..context.line_count()) |line_index| {
            const text = context.line_text(@intCast(line_index));
            if (!is_script_metadata_line(text)) break;

            if (line_index > line + 1) {
                if (std.mem.eql(u8, text, script_metadata_close)) last = @intCast(line_index);
            }

            fence.metadata_scanned = @intCast(line_index + 1);
        }

        fence.metadata_last = last orelse return false;
        fence.mode = .metadata;

        return true;
    }
};

const LineRange = struct {
    end: u32,
    start: u32,
};

const Place = struct {
    closes: bool,
    opens: bool,
};

const ProseClass = enum {
    bridged_url,
    code,
    prose,
};

const PythonToken = struct {
    kind: Kind,
    text: []const u8,

    const Kind = enum {
        arrow,
        assign,
        at,
        close,
        colon,
        comma,
        dot,
        identifier,
        keyword,
        literal,
        number,
        open,
        operator,
        semicolon,
        star,
        string,
    };
};

const ZigToken = struct {
    kind: Kind,
    text: []const u8,

    const Kind = enum {
        arrow,
        assign,
        close,
        colon,
        comma,
        dot,
        dot_star,
        identifier,
        number,
        open,
        operator,
        prefix,
        string,
    };
};

const SkippedLines = struct {
    encoding: ?u32,
    license: ?LineRange,
    manifest: ?u32,

    fn contains(skipped: *const SkippedLines, line: u32) bool {
        if (skipped.license) |range| assert(range.start <= range.end);

        if (skipped.encoding) |held| {
            if (line == held) return true;
        }

        if (skipped.license) |range| {
            if (line >= range.start) {
                if (line <= range.end) return true;
            }
        }

        if (skipped.manifest) |start| {
            if (line >= start) return true;
        }

        return false;
    }
};

const ZigScanned = struct {
    next: u32,
    token: ZigToken,
};

const ZigExpressionState = struct {
    brackets: [zig_bracket_depth_max]u8 = undefined,
    cursor: usize = 0,
    depth: u32 = 0,
    expecting: bool = true,
};

const PythonScanned = struct {
    next: u32,
    token: PythonToken,
};

const TargetState = struct {
    cursor: usize = 0,
    depth: u32 = 0,
    expecting: bool = true,
};

const ExpressionState = struct {
    brackets: [python_bracket_depth_max]u8 = undefined,
    cursor: usize = 0,
    depth: u32 = 0,
    expecting: bool = true,
    saw_call: bool = false,
    ternary_pending: u32 = 0,
};

pub const rule: Rule = .{
    .citations = &.{
        .{
            .standard = "TigerStyle",
            .text = "\"Comments are sentences, with a space after the slash, with a capital " ++
                "letter and a full stop, or a colon if they relate to something that follows. " ++
                "Comments are well-written prose describing the code, not just scribblings in " ++
                "the margin. Comments after the end of a line _can_ be phrases, with no " ++
                "punctuation.\"",
        },
    },
    .code = "TS031",
    .default_on = false,
    .description = "A comment is written as prose: it opens with a capital letter and closes " ++
        "with a full stop.",
    .explanation = "",
    .fix_title = "",
    .fixable = .sometimes,
    .group = .stable,
    .name = "comment-form",
    .severity = .information,
    .summary = "Write comments as sentences",
    .url = "",
};

const attribute_inner_mark = "!";
const attribute_mark = "#";
const bullet_item_prefixes = [_][]const u8{ "- ", "* ", "+ " };
const call_code_pairs = [_][2]u8{
    .{ '-', '>' },
    .{ '=', '>' },
};
const closers = "}])";
const code_indent_min: u32 = 4;
const code_link_close = "`]";
const code_span_mark = '`';
const code_terminators = ";{}()[]=";
const column_gap = "   ";
const comma_word_run_max: u32 = 64;
const directives = @import("../directives.zig").words;
const ellipsis_close = "..)";
const fence_mark = "```";
const full_stop = '.';
const go_example_prefix = "Example";
const go_output_marker = "output:";
const go_unordered_output_marker = "unordered output:";
const heading_level_max: u32 = 6;
const heading_marks = "#";

const javascript_extra_directives = [_][]const u8{
    "# sourceMappingURL=",
    "# sourceURL=",
    "#endregion",
    "#region",
    "$FlowExpectedError",
    "$FlowFixMe",
    "$FlowIgnore",
    "$FlowIssue",
    "@ sourceMappingURL=",
    "@ sourceURL=",
    "@flow",
    "@jest-environment",
    "@jsx",
    "@jsx-runtime",
    "@jsxFrag",
    "@jsxImportSource",
    "@jsxRuntime",
    "@license",
    "@noflow",
    "@preserve",
    "@refresh",
    "@ts-",
    "@vitest-environment",
    "c8 ignore",
    "deno-lint-",
    "dprint-",
    "istanbul ignore",
    "jscs:",
    "node:coverage",
    "noinspection",
    "oxlint-",
    "stylelint-",
    "v8 ignore",
    "webpackChunkName:",
    "webpackExclude:",
    "webpackExports:",
    "webpackIgnore:",
    "webpackInclude:",
    "webpackMode:",
    "webpackPrefetch:",
    "webpackPreload:",
};

const license_notice_prefixes = [_][]const u8{
    "Copyright",
    "Licensed under",
    "SPDX-License-Identifier",
};

const link_label_close = "]:";
const link_label_open = '[';
const link_target_open = "](";
const list_continuation_indent_min: u32 = 2;
const list_item_prefixes = [_][]const u8{ "- ", "* ", "+ ", "> ", "| ", "# " };
const message_capital = "the comment opens in lower case";
const message_colon = "the comment ends with a colon, but nothing follows it";
const message_space = "the comment has no space after its marker";
const message_stop = "the comment does not close with a full stop";
const non_ending_abbreviations = [_][]const u8{ "cf.", "e.g.", "i.e.", "vs." };
const ordered_digit_count_max: u32 = 9;
const ordered_digits = "0123456789";
const ordered_marks = ".)";
const parenthetical_close = ')';
const parenthetical_open = '(';
const python_bracket_depth_max: u32 = 32;
const python_extra_directives = [_][]const u8{"coding="};
const python_literal_words = [_][]const u8{ "False", "None", "True" };
const python_token_count_max: u32 = 128;
const script_metadata_close = "# ///";
const script_metadata_mark = "///";
const script_metadata_open = "# /// ";

const semicolon_code_pairs = [_][2]u8{
    .{ '-', '>' },
    .{ '=', '>' },
    .{ ':', ':' },
    .{ '+', '+' },
    .{ '-', '-' },
};

const scanner_directives = [_][]const u8{
    "codeql[",
    "lgtm",
    "nosem",
    "nosemgrep",
};

const sentence_ends = ".!?";
const sentence_gap = "  ";
const separators = ",;";
const terminators = ".:!?";
const tool_directive_separator = ':';
const typescript_triple_slash_tags = [_][]const u8{
    "<amd-dependency",
    "<amd-module",
    "<reference",
    "@ts-",
};
const universal_directives = [_][]const u8{
    "NOSONAR",
    "SPDX-",
    "language=",
};
const url_scheme_mark = "://";
const zig_bracket_depth_max: u32 = 32;

const zig_manifest_keys = [_][]const u8{
    "backend",
    "c_frontend",
    "emit_asm",
    "emit_bin",
    "imports",
    "is_test",
    "link_libc",
    "output_mode",
    "pic",
    "pie",
    "target",
};

const zig_manifest_types = [_][]const u8{
    "cli",
    "compile",
    "error",
    "run",
    "run-translated-c",
    "translate-c",
};

const zig_prefix_words = [_][]const u8{ "allowzero", "comptime", "const", "try", "volatile" };
const zig_token_count_max: u32 = 128;
const zig_word_operators = [_][]const u8{ "catch", "orelse" };

const code_assignment_operators = [_][]const u8{
    "%=",
    "&=",
    "*=",
    "+=",
    "-=",
    "/=",
    ":=",
    "=",
    "^=",
    "|=",
};

const code_declaration_words = [_][]const u8{
    "comptime",
    "const",
    "let",
    "mut",
    "pub",
    "static",
    "type",
    "var",
};

const code_jump_words = [_][]const u8{ "break", "continue", "pass", "return" };

const code_operand_words = [_][]const u8{
    "assert",
    "await",
    "break",
    "continue",
    "defer",
    "del",
    "goto",
    "import",
    "raise",
    "return",
    "throw",
    "yield",
};

const code_operator_words = [_][]const u8{
    "and",
    "as",
    "await",
    "catch",
    "in",
    "is",
    "new",
    "not",
    "or",
    "orelse",
    "try",
};

const code_statement_words = [_][]const u8{
    "assert",
    "async",
    "await",
    "bool",
    "break",
    "char",
    "class",
    "const",
    "continue",
    "def",
    "defer",
    "del",
    "double",
    "elif",
    "enum",
    "errdefer",
    "export",
    "extern",
    "float",
    "fn",
    "for",
    "func",
    "if",
    "import",
    "inline",
    "int",
    "let",
    "long",
    "match",
    "new",
    "package",
    "pass",
    "pub",
    "raise",
    "return",
    "short",
    "signed",
    "static",
    "struct",
    "switch",
    "throw",
    "try",
    "type",
    "typedef",
    "union",
    "unsigned",
    "use",
    "var",
    "void",
    "while",
    "with",
    "yield",
};

const python_keywords = [_][]const u8{
    "and",
    "as",
    "assert",
    "async",
    "await",
    "break",
    "class",
    "continue",
    "def",
    "del",
    "elif",
    "else",
    "except",
    "finally",
    "for",
    "from",
    "global",
    "if",
    "import",
    "in",
    "is",
    "lambda",
    "nonlocal",
    "not",
    "or",
    "pass",
    "raise",
    "return",
    "try",
    "while",
    "with",
    "yield",
};

pub fn run(context: *const Context, sink: *Sink) void {
    const skipped: SkippedLines = .{
        .encoding = python_encoding_line(context),
        .license = leading_license_range(context),
        .manifest = zig_test_manifest_line(context),
    };

    var fence: Fence = .{};
    var opens = true;
    var pending: ?CommentLine = null;

    for (context.tokens, 0..) |token, index| {
        if (token.kind != .comment) {
            fence.pass(context, @intCast(index));

            continue;
        }

        var current = comment_line_of(context, token) orelse continue;
        if (skipped.contains(current.line)) continue;

        if (current.trailing) {
            comment_space_check(context, sink, &current);

            continue;
        }

        const readable = fence.reads(context, &current);

        current.prose = current.prose and readable;
        current.bridged_url = current.bridged_url and readable;

        var previous = pending orelse {
            opens = true;

            if (current.prose) {
                current.paren_depth = paren_depth_after(0, context.span_text(current.body));
            }

            pending = current;

            continue;
        };

        opens = step_comment_pair(context, sink, &.{
            .current = &current,
            .next = next_comment_line_after(context, @intCast(index)),
            .opens = opens,
            .previous = &previous,
            .readable = readable,
        });

        pending = current;
    }

    if (pending) |previous| {
        assert(!previous.trailing);

        comment_check(context, sink, &previous, .{ .closes = true, .opens = opens });
    }
}

fn next_comment_line_after(context: *const Context, index: u32) ?CommentLine {
    assert(index < context.tokens.len);

    for (context.tokens[index + 1 ..]) |token| {
        if (token.kind == .newline) continue;
        if (token.kind != .comment) return null;
        return comment_line_of(context, token);
    }

    return null;
}

fn leading_license_range(context: *const Context) ?LineRange {
    assert(context.line_count() > 0);
    assert(context.source.len <= std.math.maxInt(u32));

    var block_end: u32 = 0;
    var block_has_notice = false;
    var block_previous: ?CommentLine = null;
    var block_start: u32 = 0;

    for (context.tokens) |token| {
        if (token.kind == .newline) continue;
        if (token.kind != .comment) break;

        const current = comment_line_of(context, token) orelse continue;
        if (current.trailing) continue;

        const same_block = if (block_previous) |*previous|
            continues(context, .{ .earlier = previous, .later = &current })
        else
            false;

        if (!same_block) {
            if (block_has_notice) return .{ .end = block_end, .start = block_start };

            block_start = current.line;
            block_has_notice = false;
        }

        block_end = current.line;
        block_previous = current;

        if (is_license_notice_line(context, &current)) block_has_notice = true;
    }

    if (block_has_notice) return .{ .end = block_end, .start = block_start };
    return null;
}

fn is_license_notice_line(context: *const Context, comment: *const CommentLine) bool {
    assert(!comment.trailing);
    assert(comment.body.end() <= context.source.len);

    const stripped = std.mem.trimStart(u8, context.span_text(comment.body), ascii_whitespace);
    if (stripped.len == 0) return false;
    return opens_with_a_directive(stripped, &license_notice_prefixes);
}

fn zig_test_manifest_line(context: *const Context) ?u32 {
    assert(context.line_count() > 0);
    assert(context.source.len <= std.math.maxInt(u32));

    if (context.front.language != .zig) return null;

    var last = context.line_count();

    while (last > 0) {
        last -= 1;

        if (scan.trim_ascii(context.line_text(last)).len > 0) break;
    }

    if (!is_column_zero_plain_comment(context.line_text(last))) return null;

    var first = last;

    while (first > 0) {
        if (!is_column_zero_plain_comment(context.line_text(first - 1))) break;

        first -= 1;
    }

    if (!is_zig_test_manifest(context, .{ .first = first, .last = last })) return null;
    assert(first <= last);

    return first;
}

fn is_column_zero_plain_comment(line: []const u8) bool {
    assert(line.len <= std.math.maxInt(u32));

    if (!std.mem.startsWith(u8, line, "//")) return false;
    if (line.len == 2) return true;
    return line[2] != '/' and line[2] != '!';
}

fn is_zig_test_manifest(context: *const Context, pair: struct { first: u32, last: u32 }) bool {
    assert(pair.first <= pair.last);
    assert(pair.last < context.line_count());

    const head = scan.trim_ascii(context.line_text(pair.first)[2..]);
    if (!scan.word_in(&zig_manifest_types, head)) return false;
    if (pair.first == pair.last) return false;

    var has_config = false;

    for (pair.first + 1..pair.last + 1) |line_index| {
        const body = scan.trim_ascii(context.line_text(@intCast(line_index))[2..]);
        if (body.len == 0) return true;
        if (!is_zig_manifest_entry(body)) return false;

        has_config = true;
    }

    return has_config;
}

fn is_zig_manifest_entry(body: []const u8) bool {
    assert(body.len > 0);
    assert(!scan.is_ascii_whitespace(body[0]));

    const equals = std.mem.findScalar(u8, body, '=') orelse return false;
    if (equals == 0) return false;
    if (equals + 1 >= body.len) return false;
    return scan.word_in(&zig_manifest_keys, body[0..equals]);
}

fn opens_go_example_output(context: *const Context, comment: *const CommentLine) bool {
    assert(!comment.trailing);
    assert(context.front.language == .go);

    const stripped = std.mem.trimStart(u8, context.span_text(comment.body), ascii_whitespace);
    if (!starts_with_go_output_marker(stripped)) return false;
    return in_go_example_function(context, comment.start);
}

fn starts_with_go_output_marker(stripped: []const u8) bool {
    assert(stripped.len <= std.math.maxInt(u32));

    if (stripped.len < go_output_marker.len) return false;
    if (std.ascii.startsWithIgnoreCase(stripped, go_output_marker)) return true;
    return std.ascii.startsWithIgnoreCase(stripped, go_unordered_output_marker);
}

fn in_go_example_function(context: *const Context, offset: u32) bool {
    assert(context.front.language == .go);
    assert(offset <= context.source.len);

    const function = context.function_at(offset) orelse return false;
    if (function.go.kind() != .func_decl) return false;

    const parsed = function.go.as_function() orelse return false;
    if (parsed.receiver() != null) return false;

    const name_token = parsed.name_token() orelse return false;
    const name = context.front_text(name_token);
    if (!std.mem.startsWith(u8, name, go_example_prefix)) return false;
    if (name.len == go_example_prefix.len) return true;
    return !std.ascii.isLower(name[go_example_prefix.len]);
}

fn python_encoding_line(context: *const Context) ?u32 {
    assert(context.source.len <= std.math.maxInt(u32));
    assert(context.line_count() > 0);

    if (context.front.language != .python) return null;

    const declared = scylla.python.encoding.declaration(context.source);
    if (declared.name.length == 0) return null;

    const line = context.line_of(declared.name.offset);

    assert(line <= 1);

    return line;
}

fn step_comment_pair(
    context: *const Context,
    sink: *Sink,
    options: *const struct {
        current: *CommentLine,
        next: ?CommentLine,
        opens: bool,
        previous: *CommentLine,
        readable: bool,
    },
) bool {
    assert(options.previous.line < options.current.line);
    assert(!options.current.trailing);

    const previous = options.previous;
    const current = options.current;
    const adjacent = continues(context, .{ .earlier = previous, .later = current });

    const continued = continues_a_list_item(context, .{
        .current = current,
        .previous = previous,
    });

    if (continued) {
        current.listed = true;
        current.aligned = 0;
    }

    continue_aligned_item(context, previous, current);

    current.bridged_url = current.bridged_url and options.readable;
    current.prose = current.prose and options.readable;

    if (rejoins_comma_word(context, &.{
        .adjacent = adjacent,
        .current = current,
        .previous = previous,
        .readable = options.readable,
    })) {
        previous.prose = true;
    }

    const mid_sentence = adjacent and previous.prose and !ends_a_sentence(context, previous) and
        !ends_with_colon(context, previous);

    const continues_prose = mid_sentence and options.readable and !current.prose;

    if (continues_prose) {
        const next = if (options.next) |*held| held else null;

        continue_mid_sentence(context, previous, current, next);
    }

    const introduces_list = adjacent and options.readable and !previous.listed and
        opens_a_bullet_item(context, current);

    const joined = (adjacent and current.prose) or introduces_list;

    if (current.prose) {
        const start_depth: u32 = if (mid_sentence) previous.paren_depth else 0;

        current.paren_depth = paren_depth_after(start_depth, context.span_text(current.body));
    }

    comment_check(context, sink, previous, .{ .closes = !joined, .opens = options.opens });

    if (continued) return previous.prose and ends_a_sentence(context, previous);
    return !joined or !previous.prose or ends_a_sentence(context, previous);
}

fn opens_a_bullet_item(context: *const Context, comment: *const CommentLine) bool {
    assert(!comment.trailing);
    assert(comment.body.end() <= context.source.len);

    const stripped = std.mem.trimStart(u8, context.span_text(comment.body), ascii_whitespace);
    if (stripped.len == 0) return false;
    return starts_with_any(stripped, &bullet_item_prefixes);
}

fn comment_line_of(context: *const Context, token: Token) ?CommentLine {
    assert(token.kind == .comment);

    const line = context.line_of(token.offset);
    const last = token.offset + @max(token.length, 1) - 1;
    if (context.line_of(last) != line) return null;

    const span = context.line_span(line);

    assert(span.offset <= token.offset);

    const before = context.source[span.offset..token.offset];
    const after = context.source[@min(token.end(), span.end())..span.end()];
    const trailing = std.mem.findNone(u8, before, ascii_whitespace) != null;
    const shared = std.mem.findNone(u8, after, ascii_whitespace) != null;
    const trimmed = std.mem.trimEnd(u8, context.text(token), ascii_whitespace);
    const column = token.offset - span.offset;

    if (block_body(context, trimmed)) |body| {
        const marker: u32 = @intCast(context.grammar.comment_block_open.len);
        const classified = classify_prose(context, body);

        return .{
            .aligned = hanging_item_column(body),
            .body = .{ .offset = token.offset + marker, .length = @intCast(body.len) },
            .bridged_url = classified == .bridged_url,
            .column = column,
            .line = line,
            .listed = opens_a_list_item(body),
            .marker = marker,
            .paren_depth = 0,
            .prose = classified != .code,
            .shared = shared,
            .start = token.offset,
            .trailing = trailing,
        };
    }

    const prefix = context.grammar.comment_prefix;
    if (!std.mem.startsWith(u8, trimmed, prefix)) return null;

    const body = doc_body(context, trimmed[prefix.len..]) orelse return null;
    const marker: u32 = @intCast(trimmed.len - body.len);
    const classified = classify_prose(context, body);

    assert(marker >= prefix.len);

    return .{
        .aligned = hanging_item_column(body),
        .body = .{ .offset = token.offset + marker, .length = @intCast(body.len) },
        .bridged_url = classified == .bridged_url,
        .column = column,
        .line = line,
        .listed = opens_a_list_item(body),
        .marker = marker,
        .paren_depth = 0,
        .prose = classified != .code,
        .shared = shared,
        .start = token.offset,
        .trailing = trailing,
    };
}

fn hanging_item_column(body: []const u8) u32 {
    assert(body.len <= std.math.maxInt(u32));

    const ordered = ordered_item_column(body);
    if (ordered > 0) return ordered;

    const labelled = label_item_column(body);
    if (labelled > 0) return labelled;

    const termed = term_item_column(body);

    assert(termed <= body.len);

    return termed;
}

fn term_item_column(body: []const u8) u32 {
    assert(body.len <= std.math.maxInt(u32));

    if (opens_a_list_item(body)) return 0;

    const start = std.mem.findNonePos(u8, body, 0, " ") orelse return 0;
    if (start >= code_indent_min) return 0;

    if (bracketed_term_column(body, start)) |column| {
        if (has_column_gap(body[column..])) return 0;
        return column;
    }

    const end = std.mem.findPos(u8, body, start, sentence_gap) orelse return 0;

    assert(end > start);

    if (std.mem.findScalar(u8, sentence_ends, body[end - 1]) != null) return 0;

    const text = std.mem.findNonePos(u8, body, end, " ") orelse return 0;
    if (has_column_gap(body[text..])) return 0;

    assert(text > end + 1);
    assert(text < body.len);

    return @intCast(text);
}

fn has_column_gap(text: []const u8) bool {
    assert(text.len <= std.math.maxInt(u32));
    assert(column_gap.len > sentence_gap.len);

    return std.mem.find(u8, text, column_gap) != null;
}

fn bracketed_term_column(body: []const u8, start: usize) ?u32 {
    assert(start < body.len);
    assert(body[start] != ' ');

    const close_byte: u8 = switch (body[start]) {
        '{' => '}',
        '[' => ']',
        '<' => '>',
        '(' => ')',
        else => return null,
    };

    const close = std.mem.findScalarPos(u8, body, start + 1, close_byte) orelse return null;
    const after = close + 1;
    if (after >= body.len) return null;
    if (body[after] != ' ') return null;

    const text = std.mem.findNonePos(u8, body, after, " ") orelse return null;
    const gap = text - after;

    assert(text > after);

    if (gap >= 2) return @intCast(text);
    if (has_unicode_letter(body[start + 1 .. close])) return null;
    return @intCast(text);
}

fn label_item_column(body: []const u8) u32 {
    assert(body.len <= std.math.maxInt(u32));

    const start = std.mem.findNonePos(u8, body, 0, " ") orelse return 0;
    if (start >= code_indent_min) return 0;
    if (!std.ascii.isAlphabetic(body[start])) return 0;

    var cursor = start + 1;

    while (cursor < body.len) : (cursor += 1) {
        const byte = body[cursor];
        if (scan.is_identifier_part(byte)) continue;
        if (byte == '-') continue;
        break;
    }

    if (cursor < body.len) {
        if (body[cursor] == parenthetical_open) {
            const close = std.mem.findScalarPos(u8, body, cursor + 1, parenthetical_close) orelse
                return 0;

            cursor = close + 1;
        }
    }

    if (cursor + 1 >= body.len) return 0;
    if (body[cursor] != ':') return 0;
    if (body[cursor + 1] != ' ') return 0;

    const text = std.mem.findNonePos(u8, body, cursor + 1, " ") orelse return 0;

    assert(text > cursor + 1);
    assert(text < body.len);

    return @intCast(text);
}

fn opens_a_list_item(body: []const u8) bool {
    assert(body.len <= std.math.maxInt(u32));

    const stripped = std.mem.trimStart(u8, body, ascii_whitespace);

    assert(stripped.len <= body.len);

    if (stripped.len == 0) return false;
    return starts_with_any(stripped, &list_item_prefixes);
}

fn ordered_item_column(body: []const u8) u32 {
    assert(body.len <= std.math.maxInt(u32));

    const digits = std.mem.findNonePos(u8, body, 0, " ") orelse return 0;
    if (digits >= code_indent_min) return 0;

    const mark = std.mem.findNonePos(u8, body, digits, ordered_digits) orelse return 0;
    if (mark == digits) return 0;
    if (mark - digits > ordered_digit_count_max) return 0;
    if (std.mem.findScalar(u8, ordered_marks, body[mark]) == null) return 0;
    if (mark + 1 >= body.len) return 0;
    if (body[mark + 1] != ' ') return 0;

    const text = std.mem.findNonePos(u8, body, mark + 1, " ") orelse return 0;

    assert(text > mark + 1);
    assert(text < body.len);

    return @intCast(text);
}

fn continues_an_aligned_item(
    context: *const Context,
    options: struct { current: *const CommentLine, previous: *const CommentLine },
) bool {
    assert(options.previous.line < options.current.line);

    if (options.previous.aligned == 0) return false;
    if (!options.previous.prose) return false;

    if (!continues(context, .{
        .earlier = options.previous,
        .later = options.current,
    })) return false;

    const body = context.span_text(options.current.body);
    const indent = std.mem.findNone(u8, body, " ") orelse return false;
    if (indent < options.previous.aligned) return false;

    assert(indent < body.len);

    return ordered_item_column(body[options.previous.aligned..]) == 0;
}

fn attribute_end_at(context: *const Context, index: u32) ?u32 {
    assert(index < context.tokens.len);

    if (!std.mem.eql(u8, context.text(context.tokens[index]), attribute_mark)) return null;

    const next = context.significant_after(index) orelse return null;
    const inner = std.mem.eql(u8, context.text(context.tokens[next]), attribute_inner_mark);
    const open = if (inner) context.significant_after(next) orelse return null else next;
    if (!context.tokens[open].is_punctuation(.bracket_open)) return null;

    const close = context.pairs.partner_of(open) orelse return null;
    if (close < open) return null;

    assert(open > index);
    assert(close > index);

    return close + 1;
}

fn continues_a_list_item(
    context: *const Context,
    options: struct { current: *const CommentLine, previous: *const CommentLine },
) bool {
    assert(options.previous.line < options.current.line);

    if (!options.previous.listed) return false;

    if (!continues(context, .{
        .earlier = options.previous,
        .later = options.current,
    })) return false;

    const body = context.span_text(options.current.body);
    const indent = body.len - std.mem.trimStart(u8, body, " ").len;

    assert(indent <= body.len);

    return indent >= list_continuation_indent_min;
}

fn block_body(context: *const Context, trimmed: []const u8) ?[]const u8 {
    const open = context.grammar.comment_block_open;
    const close = context.grammar.comment_block_close;

    assert((open.len == 0) == (close.len == 0));

    if (open.len == 0) return null;
    if (!std.mem.startsWith(u8, trimmed, open)) return null;

    const rest = trimmed[open.len..];
    if (!std.mem.endsWith(u8, rest, close)) return null;

    const body = std.mem.trimEnd(u8, rest[0 .. rest.len - close.len], ascii_whitespace);

    assert(body.len + open.len + close.len <= trimmed.len);

    if (body.len == 0) return body;
    if (body[0] == '*') return null;
    if (body[0] == '!') return null;
    return body;
}

fn doc_body(context: *const Context, after_prefix: []const u8) ?[]const u8 {
    assert(after_prefix.len <= context.source.len);

    const conventions = context.conventions;

    if (conventions.comment_docs_read) assert(conventions.comment_doc_markers.len > 0);

    for (conventions.comment_doc_markers) |marker| {
        if (!std.mem.startsWith(u8, after_prefix, marker)) continue;

        const rest = after_prefix[marker.len..];
        if (std.mem.startsWith(u8, rest, marker)) return after_prefix;
        if (!conventions.comment_docs_read) return null;

        assert(rest.len < after_prefix.len);

        return rest;
    }

    return after_prefix;
}

fn classify_prose(context: *const Context, body: []const u8) ProseClass {
    assert(body.len <= context.source.len);

    const stripped = std.mem.trimStart(u8, body, ascii_whitespace);

    assert(stripped.len <= body.len);

    if (stripped.len == 0) return .code;
    if (body.len - stripped.len >= code_indent_min) return .code;
    if (!has_alphanumeric(stripped)) return .code;
    if (is_skipped_directive(context, &.{ .body = body, .stripped = stripped })) return .code;

    if (scan.find(&.{ .haystack = stripped, .needle = url_scheme_mark }) != null) {
        if (carries_a_bare_url(stripped)) {
            if (prose_around_url(stripped)) return .bridged_url;
            return .code;
        }
    }

    if (starts_with_any(stripped, &list_item_prefixes)) return .code;
    if (opens_a_heading(stripped)) return .code;
    if (std.mem.startsWith(u8, stripped, "..")) return .code;
    if (std.mem.startsWith(u8, stripped, fence_mark)) return .code;

    if (is_a_marker(stripped)) {
        if (!closes_with_a_link(stripped)) return .code;
    }

    if (defines_a_link(stripped)) return .code;

    if (context.front.language == .python) {
        if (python_looks_like_code(stripped)) return .code;
    }

    if (context.front.language == .zig) {
        if (zig_looks_like_code_element(stripped)) return .code;
    }

    const last = closing_byte(context, stripped);

    assert(!scan.is_ascii_whitespace(last));

    if (std.mem.findScalar(u8, code_terminators, last) == null) return .prose;
    if (opens_a_code_span(stripped)) return .prose;
    if (std.mem.endsWith(u8, stripped, code_link_close)) return .prose;
    if (closes_a_parenthetical(stripped)) return .prose;

    if (last == ';') {
        if (prose_clause_semicolon(context, stripped)) return .prose;
    }

    if (last == parenthetical_close) {
        if (prose_ending_in_call(stripped)) return .prose;
    }

    return .code;
}

fn is_skipped_directive(
    context: *const Context,
    options: *const struct { body: []const u8, stripped: []const u8 },
) bool {
    assert(options.stripped.len > 0);
    assert(options.stripped.len <= options.body.len);

    if (opens_with_a_directive(options.stripped, &universal_directives)) return true;
    if (opens_with_a_scanner_directive(options.stripped)) return true;

    if (opens_with_a_directive(options.stripped, context.conventions.comment_directives)) {
        return true;
    }

    if (opens_with_a_directive(options.body, context.conventions.comment_directives_attached)) {
        return true;
    }

    if (opens_with_a_directive(options.stripped, context.conventions.suppression_markers)) {
        return true;
    }

    if (context.front.language == .python) {
        if (opens_with_a_directive(options.stripped, &python_extra_directives)) return true;
    }

    const scripted = context.front.language == .javascript or context.front.language == .typescript;

    if (scripted) {
        if (opens_with_a_directive(options.stripped, &javascript_extra_directives)) return true;
        if (is_typescript_triple_slash(options.body)) return true;
    }

    if (context.conventions.comment_tool_directives_attached) {
        if (opens_with_a_tool_directive(options.body)) return true;
    }

    for (directives) |marker| {
        if (contains_ignore_case(&.{ .haystack = options.stripped, .needle = marker })) return true;
    }

    return false;
}

fn contains_ignore_case(options: *const struct { haystack: []const u8, needle: []const u8 }) bool {
    assert(options.needle.len > 0);
    assert(options.haystack.len <= std.math.maxInt(u32));

    if (options.haystack.len < options.needle.len) return false;

    const limit = options.haystack.len - options.needle.len + 1;

    for (0..limit) |offset| {
        if (std.ascii.startsWithIgnoreCase(options.haystack[offset..], options.needle)) return true;
    }

    return false;
}

fn continue_aligned_item(
    context: *const Context,
    previous: *const CommentLine,
    current: *CommentLine,
) void {
    assert(previous.line < current.line);
    assert(!current.trailing);

    if (!continues_an_aligned_item(context, .{ .current = current, .previous = previous })) return;

    const text = context.span_text(current.body)[previous.aligned..];
    const classified = classify_prose(context, text);

    current.aligned = previous.aligned;
    current.bridged_url = classified == .bridged_url;
    current.prose = classified != .code;

    if (!current.prose) return;
    if (!ends_a_sentence(context, previous)) return;
    if (is_code_statement(scan.trim_ascii(text))) current.prose = false;
}

fn is_code_statement(text: []const u8) bool {
    assert(text.len <= std.math.maxInt(u32));

    if (text.len == 0) return false;
    if (std.mem.findScalar(u8, sentence_ends, text[text.len - 1]) != null) return false;
    if (is_assignment_statement(text)) return true;

    const first = word_first_of(text);

    if (first.len == text.len) {
        if (scan.word_in(&code_jump_words, first)) return true;
        return std.mem.endsWith(u8, first, "++") or std.mem.endsWith(u8, first, "--");
    }

    if (!scan.word_in(&code_operand_words, first)) return false;
    return is_operand_list(std.mem.trimStart(u8, text[first.len..], ascii_whitespace));
}

fn is_assignment_statement(text: []const u8) bool {
    assert(text.len > 0);
    assert(!scan.is_ascii_whitespace(text[0]));

    var words = std.mem.tokenizeAny(u8, text, ascii_whitespace);
    var bound: u32 = 0;
    var declared = false;
    var typed = false;

    for (0..text.len) |position| {
        const word = words.next() orelse return false;

        if (scan.word_in(&code_assignment_operators, word)) {
            if (words.peek() == null) return false;
            if (typed) return declared;
            return bound == 1;
        }

        if (scan.word_in(&code_declaration_words, word)) {
            declared = true;

            continue;
        }

        if (!is_name_shaped(std.mem.trimEnd(u8, word, ",:"))) return false;

        if (word[word.len - 1] == ':') {
            typed = true;
            declared = declared or position == 0;
        }

        if (word[word.len - 1] != ',') bound += 1;
        if (bound == 2) typed = typed or declared;
        if (bound > 2) return false;
    }

    return false;
}

fn is_operand_list(text: []const u8) bool {
    assert(text.len > 0);
    assert(!scan.is_ascii_whitespace(text[0]));

    var words = std.mem.tokenizeAny(u8, text, ascii_whitespace);
    var after_operand = false;

    for (0..text.len) |_| {
        const word = words.next() orelse return after_operand;
        const last = word[word.len - 1];
        const operand = scan.is_identifier_part(last) or
            std.mem.findScalar(u8, "\"'`)]", last) != null;

        const joins = !operand or scan.word_in(&code_operator_words, word);

        if (!joins) {
            if (after_operand) return false;
        }

        after_operand = !joins;
    }

    return after_operand;
}

fn is_name_shaped(word: []const u8) bool {
    assert(word.len <= std.math.maxInt(u32));

    if (word.len == 0) return false;

    for (word) |byte| {
        if (scan.is_identifier_part(byte)) continue;
        if (byte >= 0x80) continue;
        if (std.mem.findScalar(u8, "$&()*.?@[]", byte) == null) return false;
    }

    return true;
}

fn continue_mid_sentence(
    context: *const Context,
    previous: *const CommentLine,
    current: *CommentLine,
    next: ?*const CommentLine,
) void {
    assert(previous.prose);
    assert(!current.prose);
    if (next) |following| assert(following.body.offset >= current.body.end());

    const raw = context.span_text(current.body);
    const body = if (current.aligned <= raw.len) raw[current.aligned..] else raw;
    const stripped = std.mem.trimStart(u8, body, ascii_whitespace);

    if (stripped.len == 0) {
        if (bridges_empty_to_url(context, current, next)) {
            current.prose = true;
            current.bridged_url = true;
        }

        return;
    }

    if (is_standalone_bare_url(stripped)) {
        current.prose = true;
        current.bridged_url = true;

        return;
    }

    if (body.len - stripped.len >= code_indent_min) return;
    if (!has_alphanumeric(stripped)) return;
    if (is_skipped_directive(context, &.{ .body = body, .stripped = stripped })) return;
    if (starts_with_any(stripped, &list_item_prefixes)) return;
    if (opens_a_heading(stripped)) return;
    if (std.mem.startsWith(u8, stripped, "..")) return;
    if (std.mem.startsWith(u8, stripped, fence_mark)) return;
    if (defines_a_link(stripped)) return;

    if (is_a_marker_closing_colon(stripped)) {
        current.prose = true;

        return;
    }

    if (is_plain_word_comma_text(stripped)) {
        current.prose = continues_in_lower_case(context, current, next);

        return;
    }

    if (previous.paren_depth == 0) return;
    if (!closes_earlier_parenthetical(previous.paren_depth, stripped)) return;

    if (context.front.language == .python) {
        if (python_looks_like_code(stripped)) return;
    }

    current.prose = true;
}

fn bridges_empty_to_url(
    context: *const Context,
    current: *const CommentLine,
    next: ?*const CommentLine,
) bool {
    assert(!current.trailing);
    assert(current.body.end() <= context.source.len);
    if (next) |following| assert(following.body.offset >= current.body.end());

    const following = next orelse return false;
    if (following.trailing) return false;
    if (!continues(context, .{ .earlier = current, .later = following })) return false;

    const raw = context.span_text(following.body);
    const stripped = std.mem.trimStart(u8, raw, ascii_whitespace);
    if (stripped.len == 0) return false;
    return is_standalone_bare_url(stripped);
}

fn is_standalone_bare_url(stripped: []const u8) bool {
    assert(stripped.len > 0);
    assert(!scan.is_ascii_whitespace(stripped[0]));

    if (scan.find(&.{ .haystack = stripped, .needle = url_scheme_mark }) == null) return false;
    if (!carries_a_bare_url(stripped)) return false;
    return !prose_around_url(stripped);
}

fn rejoins_comma_word(
    context: *const Context,
    options: *const struct {
        adjacent: bool,
        current: *const CommentLine,
        previous: *const CommentLine,
        readable: bool,
    },
) bool {
    assert(options.previous.line < options.current.line);
    assert(!options.current.trailing);

    if (!options.adjacent) return false;
    if (!options.readable) return false;
    if (options.previous.prose) return false;
    if (!options.current.prose) return false;

    const raw_previous = context.span_text(options.previous.body);
    const body_previous = if (options.previous.aligned <= raw_previous.len)
        raw_previous[options.previous.aligned..]
    else
        raw_previous;

    const stripped_previous = std.mem.trimStart(u8, body_previous, ascii_whitespace);
    if (body_previous.len - stripped_previous.len >= code_indent_min) return false;
    if (!is_plain_word_comma_text(stripped_previous)) return false;

    const raw_current = context.span_text(options.current.body);
    const body_current = if (options.current.aligned <= raw_current.len)
        raw_current[options.current.aligned..]
    else
        raw_current;

    const stripped_current = std.mem.trimStart(u8, body_current, ascii_whitespace);
    if (stripped_current.len == 0) return false;

    const lead = unicode.decode(stripped_current, 0) orelse return false;

    return naming.is_unicode_lower(lead.value);
}

fn continues_in_lower_case(
    context: *const Context,
    current: *const CommentLine,
    next: ?*const CommentLine,
) bool {
    assert(!current.trailing);
    assert(next == null or next.?.start >= current.start);

    var earlier = current.*;
    var pending: ?CommentLine = if (next) |held| held.* else null;

    earlier.prose = true;

    for (0..comma_word_run_max) |_| {
        var following = pending orelse return false;
        if (following.trailing) return false;
        if (!continues(context, .{ .earlier = &earlier, .later = &following })) return false;

        continue_aligned_item(context, &earlier, &following);

        const raw = context.span_text(following.body);
        const body = if (following.aligned <= raw.len) raw[following.aligned..] else raw;
        const text = std.mem.trimStart(u8, body, ascii_whitespace);
        if (body.len - text.len >= code_indent_min) return false;

        const lead = unicode.decode(text, 0) orelse return false;
        if (!naming.is_unicode_lower(lead.value)) return false;
        if (!is_plain_word_comma_text(text)) return following.prose;

        const index = context.lexer_index_at(following.start) orelse return false;

        earlier = following;
        earlier.prose = true;
        pending = next_comment_line_after(context, index);
    }

    return false;
}

fn is_plain_word_comma_text(stripped: []const u8) bool {
    assert(stripped.len <= std.math.maxInt(u32));

    if (stripped.len < 2) return false;
    if (stripped[stripped.len - 1] != ',') return false;

    const word = stripped[0 .. stripped.len - 1];

    assert(word.len > 0);

    return is_plain_word(word);
}

fn has_alphanumeric(text: []const u8) bool {
    assert(text.len > 0);
    assert(text.len <= std.math.maxInt(u32));

    var offset: u32 = 0;

    for (0..text.len) |_| {
        if (offset >= text.len) break;

        if (unicode.decode(text, offset)) |scalar| {
            if (unicode.is_alphanumeric(scalar.value)) return true;

            offset += scalar.width;
        } else {
            offset += 1;
        }
    }

    return false;
}

fn has_unicode_letter(text: []const u8) bool {
    assert(text.len <= std.math.maxInt(u32));

    var offset: u32 = 0;

    for (0..text.len) |_| {
        if (offset >= text.len) break;

        if (unicode.decode(text, offset)) |scalar| {
            if (unicode.is_alphabetic(scalar.value)) return true;

            offset += scalar.width;
        } else {
            offset += 1;
        }
    }

    assert(offset == text.len);

    return false;
}

fn prose_around_url(stripped: []const u8) bool {
    assert(stripped.len >= url_scheme_mark.len);
    assert(scan.find(&.{ .haystack = stripped, .needle = url_scheme_mark }) != null);

    var index: usize = 0;

    while (index < stripped.len) {
        while (index < stripped.len) : (index += 1) {
            if (!scan.is_ascii_whitespace(stripped[index])) break;
        }

        const start = index;

        while (index < stripped.len) : (index += 1) {
            if (scan.is_ascii_whitespace(stripped[index])) break;
        }

        const word = stripped[start..index];
        if (word.len == 0) continue;
        if (scan.find(&.{ .haystack = word, .needle = url_scheme_mark }) != null) continue;

        if (has_unicode_letter(word)) return true;
    }

    return false;
}

fn paren_depth_after(start_depth: u32, text: []const u8) u32 {
    assert(text.len <= std.math.maxInt(u32));
    assert(start_depth <= std.math.maxInt(u32) - text.len);

    var depth = start_depth;
    var in_code = false;

    for (text) |byte| {
        if (byte == code_span_mark) {
            in_code = !in_code;

            continue;
        }

        if (in_code) continue;
        if (byte == parenthetical_open) depth += 1;
        if (byte == parenthetical_close) depth -|= 1;
    }

    assert(depth <= start_depth + text.len);

    return depth;
}

fn closes_earlier_parenthetical(start_depth: u32, stripped: []const u8) bool {
    assert(start_depth > 0);
    assert(stripped.len > 0);

    if (stripped[stripped.len - 1] != parenthetical_close) return false;
    if (std.mem.endsWith(u8, stripped, ellipsis_close)) return false;

    var depth = start_depth;
    var in_code = false;

    for (stripped[0 .. stripped.len - 1]) |byte| {
        if (byte == code_span_mark) {
            in_code = !in_code;

            continue;
        }

        if (in_code) continue;
        if (byte == parenthetical_open) depth += 1;
        if (byte == parenthetical_close) depth -|= 1;
    }

    return depth > 0;
}

fn prose_clause_semicolon(context: *const Context, stripped: []const u8) bool {
    assert(stripped.len > 0);
    assert(stripped[stripped.len - 1] == ';');

    const body = std.mem.trimEnd(u8, stripped[0 .. stripped.len - 1], ascii_whitespace);
    if (body.len == 0) return false;

    if (has_code_syntax_outside_spans(
        &.{ .singles = "={}", .text = body },
        &semicolon_code_pairs,
    )) return false;

    const is_script = context.front.language == .javascript or
        context.front.language == .typescript;

    if (is_script) {
        if (has_js_template_literal(body)) return false;
    }

    const first = word_first_of(body);

    if (first.len == body.len) {
        if (scan.word_in(&code_statement_words, first)) return false;
        return is_plain_word(first);
    }

    const declaration_words = [_][]const u8{
        "const",
        "defer",
        "errdefer",
        "fn",
        "pub",
        "struct",
        "typedef",
        "var",
    };

    if (scan.word_in(&declaration_words, first)) return false;

    const rest = std.mem.trimStart(u8, body[first.len..], ascii_whitespace);
    const second = word_first_of(rest);

    if (second.len == rest.len) {
        if (scan.word_in(&code_statement_words, first)) return false;
    }

    const last = body[body.len - 1];
    if (last == parenthetical_close) return prose_ending_in_call(body);
    if (last == ']') return false;
    return true;
}

fn has_js_template_literal(text: []const u8) bool {
    assert(text.len > 0);
    assert(text.len <= std.math.maxInt(u32));

    var cursor: u32 = 0;

    for (0..text.len) |_| {
        const open = std.mem.findScalarPos(u8, text, cursor, code_span_mark) orelse break;
        const ticks = backtick_run_length(text, open);

        if (ticks != 1) {
            cursor = @intCast(open + ticks);

            continue;
        }

        const close = std.mem.findScalarPos(u8, text, open + 1, code_span_mark) orelse break;
        if (is_js_template(text, .{ .close = close, .open = open })) return true;

        cursor = @intCast(close + 1);
    }

    return false;
}

fn is_js_template(text: []const u8, bounds: struct { close: usize, open: usize }) bool {
    assert(bounds.open < bounds.close);
    assert(bounds.close < text.len);

    if (bounds.open == 0) return false;

    const before = std.mem.trimEnd(u8, text[0..bounds.open], ascii_whitespace);
    if (before.len == 0) return false;

    const last = before[before.len - 1];

    if (before.len < bounds.open) {
        const head = std.mem.trimEnd(u8, before, "+?:|&=(");

        if (head.len < before.len) {
            return opens_with_statement(before) and ends_code(text, bounds.close);
        }

        return only_code_statement_words(before);
    }

    if (last == parenthetical_open) {
        const callee = before[0 .. before.len - 1];
        if (!opens_with_code_path(callee)) return false;

        const end = matching_paren_close(text, bounds.open - 1) orelse bounds.close;

        return ends_code(text, end);
    }

    if (std.mem.findScalar(u8, "$)]", last) == null) {
        if (!scan.is_identifier_part(last)) return false;
    }

    return opens_with_code_path(before) and ends_code(text, bounds.close);
}

fn opens_with_statement(text: []const u8) bool {
    assert(text.len > 0);
    assert(!scan.is_ascii_whitespace(text[0]));

    return scan.word_in(&code_statement_words, word_first_of(text));
}

fn opens_with_code_path(text: []const u8) bool {
    assert(text.len <= std.math.maxInt(u32));

    if (text.len == 0) return false;

    const space = space_top_level_last(text) orelse return is_name_shaped(text);
    if (!is_name_shaped(text[space + 1 ..])) return false;
    return only_code_statement_words(text[0..space]);
}

fn ends_code(text: []const u8, end: usize) bool {
    assert(end < text.len);
    assert(text.len <= std.math.maxInt(u32));

    const rest = std.mem.trimStart(u8, text[end + 1 ..], ascii_whitespace);
    if (rest.len == 0) return true;
    return !scan.is_identifier_part(rest[0]) and rest[0] < 0x80;
}

fn prose_ending_in_call(stripped: []const u8) bool {
    assert(stripped.len > 0);
    assert(stripped[stripped.len - 1] == parenthetical_close);

    const open = matching_call_open_backward(stripped) orelse return false;
    if (open == 0) return false;

    const before_open = stripped[0..open];
    const space = space_top_level_last(before_open) orelse return false;
    const head = std.mem.trimEnd(u8, before_open[0..space], ascii_whitespace);
    if (head.len == 0) return false;

    if (has_code_syntax_outside_spans(&.{ .singles = "={};", .text = head }, &call_code_pairs)) {
        return false;
    }

    if (opens_control_condition(head)) return false;
    return !only_code_statement_words(head);
}

fn matching_call_open_backward(stripped: []const u8) ?usize {
    assert(stripped.len > 0);
    assert(stripped[stripped.len - 1] == parenthetical_close);

    var depth: u32 = 0;
    var in_backtick = false;
    var cursor = stripped.len;

    for (0..stripped.len) |_| {
        cursor -= 1;

        const byte = stripped[cursor];

        if (byte == code_span_mark) {
            in_backtick = !in_backtick;

            continue;
        }

        if (in_backtick) continue;

        if (byte == parenthetical_close) {
            depth += 1;

            continue;
        }

        if (byte != parenthetical_open) continue;

        depth -= 1;

        if (depth == 0) {
            assert(cursor < stripped.len - 1);

            return cursor;
        }
    }

    return null;
}

fn space_top_level_last(text: []const u8) ?usize {
    assert(text.len > 0);
    assert(text.len <= std.math.maxInt(u32));

    var angle_depth: u32 = 0;
    var group_depth: u32 = 0;
    var in_backtick = false;
    var found: ?usize = null;

    for (text, 0..) |byte, index| {
        if (byte == code_span_mark) {
            in_backtick = !in_backtick;

            continue;
        }

        if (in_backtick) continue;

        switch (byte) {
            '(', '[', '{' => group_depth += 1,
            ')', ']', '}' => group_depth -|= 1,
            '<' => angle_depth += 1,
            '>' => angle_depth -|= 1,
            ' ' => {
                if (group_depth == 0) {
                    if (angle_depth == 0) found = index;
                }
            },
            else => {},
        }
    }

    return found;
}

fn opens_control_condition(head: []const u8) bool {
    assert(head.len > 0);
    assert(!scan.is_ascii_whitespace(head[0]));

    const control_words = [_][]const u8{ "catch", "for", "if", "switch", "while" };
    const first = word_first_of(head);
    if (!scan.word_in(&control_words, first)) return false;

    const rest = scan.trim_ascii(head[first.len..]);
    if (rest.len < 2) return false;
    return rest[0] == parenthetical_open and rest[rest.len - 1] == parenthetical_close;
}

fn holds_pair(pairs: []const [2]u8, pair: [2]u8) bool {
    assert(pairs.len <= std.math.maxInt(u32));

    for (pairs) |needle| {
        if (std.mem.eql(u8, &needle, &pair)) return true;
    }

    return false;
}

fn has_code_syntax_outside_spans(
    options: *const struct { singles: []const u8, text: []const u8 },
    pairs: []const [2]u8,
) bool {
    assert(pairs.len > 0);
    assert(options.text.len > 0);
    assert(options.text.len <= std.math.maxInt(u32));

    var cursor: usize = 0;
    var tick_run: u32 = 0;

    for (0..options.text.len) |_| {
        if (cursor >= options.text.len) break;

        if (options.text[cursor] == code_span_mark) {
            const ticks = backtick_run_length(options.text, cursor);

            if (tick_run == 0) {
                tick_run = ticks;
            } else if (ticks == tick_run) {
                tick_run = 0;
            } else {}

            cursor += ticks;

            continue;
        }

        if (tick_run == 0) {
            if (std.mem.findScalar(u8, options.singles, options.text[cursor]) != null) return true;

            if (cursor + 1 < options.text.len) {
                const pair = [2]u8{ options.text[cursor], options.text[cursor + 1] };
                if (holds_pair(pairs, pair)) return true;
            }
        }

        cursor += 1;
    }

    return false;
}

fn backtick_run_length(text: []const u8, start: usize) u32 {
    assert(start < text.len);
    assert(text[start] == code_span_mark);

    var end = start + 1;

    while (end < text.len) : (end += 1) {
        if (text[end] != code_span_mark) break;
    }

    assert(end > start);

    return @intCast(end - start);
}

fn only_code_statement_words(text: []const u8) bool {
    assert(text.len > 0);
    assert(!scan.is_ascii_whitespace(text[0]));

    var index: usize = 0;

    while (index < text.len) {
        while (index < text.len) : (index += 1) {
            if (!scan.is_ascii_whitespace(text[index])) break;
        }

        const start = index;

        while (index < text.len) : (index += 1) {
            if (scan.is_ascii_whitespace(text[index])) break;
        }

        const word = text[start..index];
        if (word.len == 0) continue;
        if (std.mem.eql(u8, word, "*")) continue;
        if (std.mem.eql(u8, word, "&")) continue;
        if (!scan.word_in(&code_statement_words, word)) return false;
    }

    return true;
}

fn word_first_of(text: []const u8) []const u8 {
    assert(text.len > 0);
    assert(!scan.is_ascii_whitespace(text[0]));

    const end = std.mem.findAny(u8, text, ascii_whitespace) orelse text.len;

    return text[0..end];
}

fn is_plain_word(word: []const u8) bool {
    assert(word.len > 0);
    assert(word.len <= std.math.maxInt(u32));

    var offset: u32 = 0;

    for (0..word.len) |_| {
        if (offset >= word.len) break;

        const scalar = unicode.decode(word, offset) orelse return false;
        if (!unicode.is_alphabetic(scalar.value)) return false;

        offset += scalar.width;
    }

    assert(offset == word.len);

    return true;
}

fn opens_script_metadata(text: []const u8) bool {
    assert(text.len <= std.math.maxInt(u32));

    const kind = std.mem.cutPrefix(u8, text, script_metadata_open) orelse return false;
    if (kind.len == 0) return false;

    for (kind) |byte| {
        if (std.ascii.isAlphanumeric(byte)) continue;
        if (byte != '-') return false;
    }

    return true;
}

fn is_script_metadata_mark(context: *const Context, comment: *const CommentLine) bool {
    assert(!comment.trailing);
    assert(context.front.language == .python);

    const stripped = scan.trim_ascii(context.span_text(comment.body));
    const kind = std.mem.cutPrefix(u8, stripped, script_metadata_mark) orelse return false;

    return std.mem.findAny(u8, scan.trim_ascii(kind), scan.ascii_whitespace) == null;
}

fn is_script_metadata_line(text: []const u8) bool {
    assert(text.len <= std.math.maxInt(u32));

    if (std.mem.eql(u8, text, "#")) return true;
    return std.mem.startsWith(u8, text, "# ");
}

fn ends_with_colon(context: *const Context, comment: *const CommentLine) bool {
    assert(!comment.trailing);
    assert(comment.body.end() <= context.source.len);

    const body = std.mem.trimEnd(u8, context.span_text(comment.body), ascii_whitespace);
    if (body.len == 0) return false;
    return closing_byte(context, body) == ':';
}

fn ends_with_abbreviation(body: []const u8) bool {
    assert(body.len > 0);
    assert(!scan.is_ascii_whitespace(body[body.len - 1]));

    for (non_ending_abbreviations) |abbreviation| {
        if (body.len < abbreviation.len) continue;
        if (!std.ascii.endsWithIgnoreCase(body, abbreviation)) continue;
        if (body.len == abbreviation.len) return true;
        if (!std.ascii.isAlphanumeric(body[body.len - abbreviation.len - 1])) return true;
    }

    return false;
}

fn opens_with_file_identifier(context: *const Context, stripped: []const u8) bool {
    assert(stripped.len > 0);
    assert(stripped.len <= std.math.maxInt(u32));

    const head_end = identifier_end(stripped, 0);
    const head = stripped[0..head_end];
    if (head.len == 0) return false;

    var end = head_end;
    var dotted = false;

    for (0..stripped.len) |_| {
        if (end + 1 >= stripped.len) break;
        if (stripped[end] != '.') break;

        const end_next = identifier_end(stripped, end + 1);
        if (end_next == end + 1) break;

        dotted = true;
        end = end_next;
    }

    if (dotted) {
        if (end < stripped.len) {
            if (stripped[end] == '.') {
                if (ends_with_abbreviation(stripped[0 .. end + 1])) return false;
            }
        }
    }

    var has_parens = false;

    if (end < stripped.len) {
        if (stripped[end] == parenthetical_open) {
            has_parens = matching_paren_close(stripped, end) != null;
        }
    }

    if (!dotted) {
        if (!has_parens) {
            if (!has_identifier_form(head)) return false;
        }
    }

    return file_holds_identifier(context, head);
}

fn identifier_end(text: []const u8, start: u32) u32 {
    assert(start <= text.len);
    assert(text.len <= std.math.maxInt(u32));

    var end = start;

    for (0..text.len - start) |_| {
        if (end >= text.len) break;

        const scalar = unicode.decode(text, end) orelse break;

        if (scalar.value != '_') {
            if (!unicode.is_xid_continue(scalar.value)) break;
        }

        end += scalar.width;
    }

    assert(end >= start);
    assert(end <= text.len);

    return end;
}

fn matching_paren_close(text: []const u8, open: usize) ?usize {
    assert(open < text.len);
    assert(text[open] == parenthetical_open);

    var depth: u32 = 0;

    for (text[open..], open..) |byte, index| {
        if (byte == parenthetical_open) {
            depth += 1;
        } else if (byte == parenthetical_close) {
            depth -= 1;

            if (depth == 0) return index;
        } else {}
    }

    return null;
}

fn has_identifier_form(name: []const u8) bool {
    assert(name.len > 0);
    assert(name.len <= std.math.maxInt(u32));

    var offset: u32 = 0;

    for (0..name.len) |_| {
        if (offset >= name.len) break;

        const scalar = unicode.decode(name, offset) orelse {
            offset += 1;

            continue;
        };

        if (scalar.value == '_') return true;

        if (scalar.value < 0x80) {
            if (std.ascii.isDigit(@intCast(scalar.value))) return true;
        } else {
            if (unicode.is_digit(scalar.value)) return true;
        }

        if (naming.is_unicode_upper(scalar.value)) return true;

        offset += scalar.width;
    }

    return false;
}

fn file_holds_identifier(context: *const Context, name: []const u8) bool {
    assert(name.len > 0);
    assert(name.len <= context.source.len);

    var spelled = context.identifiers_named(name);

    for (0..spelled.rows.len) |_| {
        const position = spelled.next() orelse break;
        if (token_is_identifier(context, context.tokens[position])) return true;
    }

    if (scan.word_listed(context.conventions.container_self_names, name)) {
        var words = context.listed(&.{ .name = name, .role = .self_word });

        for (0..words.remaining()) |_| {
            const token = context.tokens[words.next() orelse break];
            if (std.mem.eql(u8, context.text(token), name)) return true;
        }
    }

    const bindings = context.front.bindings();
    var namesakes = context.names().bindings_named(name);

    for (0..bindings.count()) |_| {
        const binding = bindings.at(namesakes.next() orelse return false);
        if (binding.name.length != name.len) continue;
        if (std.mem.eql(u8, context.span_text(binding.name), name)) return true;
    }

    return false;
}

fn token_is_identifier(context: *const Context, token: Token) bool {
    assert(token.end() <= context.source.len);

    if (token.kind == .identifier) return true;

    if (token.kind == .keyword) {
        const word = context.text(token);

        for (context.conventions.container_self_names) |self_name| {
            if (std.mem.eql(u8, word, self_name)) return true;
        }
    }

    if (!token.is_keyword(.assert)) return false;

    const identified = switch (context.front.language) {
        .python => token.exact_kind(PythonKind) == .identifier,
        .zig => token.exact_kind(ZigKind) == .identifier,
        else => true,
    };

    assert(token.length > 0);

    return identified;
}

fn python_looks_like_code(stripped: []const u8) bool {
    assert(stripped.len > 0);
    assert(!scan.is_ascii_whitespace(stripped[0]));

    var buffer: [python_token_count_max]PythonToken = undefined;
    const count = python_tokenize(stripped, &buffer) orelse return false;
    if (count == 0) return false;

    const tokens = buffer[0..count];
    if (python_is_decorator(tokens)) return true;
    if (python_is_block_header(tokens)) return true;
    if (python_is_header_with_body(tokens)) return true;
    if (python_is_element(tokens)) return true;
    return python_is_statements(tokens);
}

fn python_is_header_with_body(tokens: []const PythonToken) bool {
    assert(tokens.len > 0);
    assert(tokens.len <= python_token_count_max);

    if (tokens[0].kind != .keyword) return false;

    const colon = python_header_colon(tokens) orelse return false;
    if (colon + 1 >= tokens.len) return false;
    if (!python_is_block_header(tokens[0 .. colon + 1])) return false;
    return python_is_statements(tokens[colon + 1 ..]);
}

fn python_header_colon(tokens: []const PythonToken) ?usize {
    assert(tokens.len > 0);
    assert(tokens.len <= python_token_count_max);

    var depth: u32 = 0;
    var lambda_count: u32 = 0;

    for (tokens, 0..) |*token, index| {
        if (token.kind == .open) depth += 1;
        if (token.kind == .close) depth -|= 1;
        if (depth > 0) continue;
        if (python_token_is_keyword(token, "lambda")) lambda_count += 1;
        if (token.kind != .colon) continue;
        if (lambda_count == 0) return index;

        lambda_count -= 1;
    }

    return null;
}

fn python_is_statements(tokens: []const PythonToken) bool {
    assert(tokens.len > 0);
    assert(tokens.len <= python_token_count_max);

    var start: usize = 0;

    for (tokens, 0..) |token, index| {
        if (token.kind != .semicolon) continue;
        if (start == index) return false;
        if (!python_is_statement(tokens[start..index])) return false;

        start = index + 1;
    }

    if (start == tokens.len) return !python_is_expression(tokens[0 .. tokens.len - 1], true);
    return python_is_statement(tokens[start..]);
}

fn python_is_statement(tokens: []const PythonToken) bool {
    assert(tokens.len > 0);
    assert(tokens.len <= python_token_count_max);

    if (python_is_import(tokens)) return true;
    if (python_is_keyword_statement(tokens)) return true;
    if (python_is_type_alias(tokens)) return true;
    if (python_is_assignment(tokens)) return true;

    const is_lambda = python_token_is_keyword(&tokens[0], "lambda");

    return python_is_expression(tokens, !is_lambda);
}

fn python_is_type_alias(tokens: []const PythonToken) bool {
    assert(tokens.len > 0);
    assert(tokens.len <= python_token_count_max);

    if (tokens.len < 4) return false;
    if (tokens[0].kind != .identifier) return false;
    if (tokens[1].kind != .identifier) return false;
    if (!std.mem.eql(u8, tokens[0].text, "type")) return false;

    var cursor: usize = 2;

    if (python_token_opens(&tokens[cursor], '[')) {
        cursor = (python_matching_close(tokens, cursor) orelse return false) + 1;
    }

    if (cursor >= tokens.len) return false;
    if (tokens[cursor].kind != .assign) return false;
    if (!std.mem.eql(u8, tokens[cursor].text, "=")) return false;
    return python_is_expression(tokens[cursor + 1 ..], false);
}

fn python_is_element(tokens: []const PythonToken) bool {
    assert(tokens.len > 0);
    assert(tokens.len <= python_token_count_max);

    if (tokens.len < 2) return false;
    if (tokens[tokens.len - 1].kind != .comma) return false;

    const item = tokens[0 .. tokens.len - 1];
    if (python_has_top_level_comma(item)) return false;

    if (python_top_level_colon(item)) |colon| {
        if (colon == 0) return false;
        if (colon + 1 >= item.len) return false;

        const key = item[0..colon];
        const value = item[colon + 1 ..];
        if (python_has_top_level_word_operator(key)) return false;
        if (python_has_top_level_word_operator(value)) return false;
        if (!python_is_expression(key, false)) return false;
        return python_is_expression(value, false);
    }

    if (python_has_top_level_word_operator(item)) return false;
    return python_is_expression(item, false);
}

fn python_has_top_level_comma(tokens: []const PythonToken) bool {
    assert(tokens.len > 0);
    assert(tokens.len <= python_token_count_max);

    var depth: u32 = 0;

    for (tokens) |token| {
        if (token.kind == .open) depth += 1;
        if (token.kind == .close) depth -|= 1;

        if (depth == 0) {
            if (token.kind == .comma) return true;
        }
    }

    return false;
}

fn python_top_level_colon(tokens: []const PythonToken) ?usize {
    assert(tokens.len > 0);
    assert(tokens.len <= python_token_count_max);

    var depth: u32 = 0;

    for (tokens, 0..) |token, index| {
        if (token.kind == .open) depth += 1;
        if (token.kind == .close) depth -|= 1;

        if (depth == 0) {
            if (token.kind == .colon) return index;
        }
    }

    return null;
}

fn python_has_top_level_word_operator(tokens: []const PythonToken) bool {
    assert(tokens.len <= python_token_count_max);

    const words = [_][]const u8{ "and", "else", "if", "in", "is", "not", "or" };
    var depth: u32 = 0;

    for (tokens) |token| {
        if (token.kind == .open) depth += 1;
        if (token.kind == .close) depth -|= 1;

        if (depth == 0) {
            if (token.kind == .keyword) {
                if (scan.word_in(&words, token.text)) return true;
            }
        }
    }

    assert(depth <= tokens.len);

    return false;
}

fn zig_looks_like_code_element(stripped: []const u8) bool {
    assert(stripped.len > 0);
    assert(!scan.is_ascii_whitespace(stripped[0]));

    var buffer: [zig_token_count_max]ZigToken = undefined;
    const count = zig_tokenize(stripped, &buffer) orelse return false;
    if (count == 0) return false;
    return zig_is_element(buffer[0..count]);
}

fn zig_tokenize(text: []const u8, out: *[zig_token_count_max]ZigToken) ?u32 {
    assert(text.len > 0);
    assert(text.len <= std.math.maxInt(u32));

    var cursor: u32 = 0;
    var count: u32 = 0;

    for (0..text.len + 1) |_| {
        while (cursor < text.len) : (cursor += 1) {
            if (!scan.is_ascii_whitespace(text[cursor])) break;
        }

        if (cursor >= text.len) return count;

        if (std.mem.startsWith(u8, text[cursor..], "//")) {
            if (count == 0) return null;
            return count;
        }

        if (count == zig_token_count_max) return null;

        const scanned = zig_scan_token(text, cursor) orelse return null;

        out[count] = scanned.token;
        count += 1;
        cursor = scanned.next;
    }

    return null;
}

fn zig_scan_token(text: []const u8, start: u32) ?ZigScanned {
    assert(start < text.len);
    assert(!scan.is_ascii_whitespace(text[start]));

    const byte = text[start];
    if (byte == 0) return null;

    if (byte == '"') {
        const end = zig_scan_quoted(text, start, '"') orelse return null;

        return .{ .next = end, .token = .{ .kind = .string, .text = text[start..end] } };
    }

    if (byte == '\'') {
        const end = zig_scan_quoted(text, start, '\'') orelse return null;
        if (end - start < 3) return null;

        return .{ .next = end, .token = .{ .kind = .string, .text = text[start..end] } };
    }

    if (byte == '@') return zig_scan_at_token(text, start);

    if (python_is_word_start(byte)) {
        var end = start + 1;

        while (end < text.len) : (end += 1) {
            if (!scan.is_identifier_part(text[end])) break;
        }

        const word = text[start..end];
        const kind = zig_word_kind(word);

        return .{ .next = end, .token = .{ .kind = kind, .text = word } };
    }

    if (std.ascii.isDigit(byte)) {
        const end = zig_scan_number(text, start);

        return .{ .next = end, .token = .{ .kind = .number, .text = text[start..end] } };
    }

    return zig_scan_punctuation(text, start);
}

fn zig_scan_at_token(text: []const u8, start: u32) ?ZigScanned {
    assert(start < text.len);
    assert(text[start] == '@');

    if (start + 1 >= text.len) return null;

    const next = text[start + 1];

    if (next == '"') {
        const end = zig_scan_quoted(text, start + 1, '"') orelse return null;

        return .{ .next = end, .token = .{ .kind = .identifier, .text = text[start..end] } };
    }

    if (next == 0) return null;
    if (scan.is_ascii_whitespace(next)) return null;
    if (!python_is_word_start(next)) return null;

    var end = start + 2;

    while (end < text.len) : (end += 1) {
        if (!scan.is_identifier_part(text[end])) break;
    }

    return .{ .next = end, .token = .{ .kind = .identifier, .text = text[start..end] } };
}

fn zig_scan_quoted(text: []const u8, start: u32, quote: u8) ?u32 {
    assert(start < text.len);
    assert(text[start] == quote);

    var cursor = start + 1;

    while (cursor < text.len) {
        if (text[cursor] == '\\') {
            if (cursor + 1 >= text.len) return null;

            cursor += 2;

            continue;
        }

        if (text[cursor] == quote) {
            const end = cursor + 1;

            assert(end > start);
            assert(end <= text.len);

            return end;
        }

        cursor += 1;
    }

    return null;
}

fn zig_word_kind(word: []const u8) ZigToken.Kind {
    assert(word.len > 0);
    assert(python_is_word_start(word[0]));

    if (scan.word_in(&zig_prefix_words, word)) return .prefix;
    if (scan.word_in(&zig_word_operators, word)) return .operator;
    return .identifier;
}

fn zig_scan_number(text: []const u8, start: u32) u32 {
    assert(start < text.len);
    assert(std.ascii.isDigit(text[start]));

    var cursor = start + 1;

    while (cursor < text.len) : (cursor += 1) {
        const byte = text[cursor];
        if (std.ascii.isAlphanumeric(byte)) continue;
        if (byte == '_') continue;
        if (byte == '.') continue;
        if (zig_is_exponent_sign(text, .{ .cursor = cursor, .start = start })) continue;
        break;
    }

    assert(cursor > start);
    assert(cursor <= text.len);

    return cursor;
}

fn zig_is_exponent_sign(text: []const u8, options: struct { cursor: u32, start: u32 }) bool {
    assert(options.start < options.cursor);
    assert(options.cursor < text.len);

    const byte = text[options.cursor];

    if (byte != '+') {
        if (byte != '-') return false;
    }

    return switch (text[options.cursor - 1]) {
        'e', 'E', 'p', 'P' => true,
        else => false,
    };
}

fn zig_scan_punctuation(text: []const u8, start: u32) ?ZigScanned {
    assert(start < text.len);
    assert(!scan.is_ascii_whitespace(text[start]));

    const rest = text[start..];
    const three_operators = [_][]const u8{ "...", "<<|" };

    for (three_operators) |operator| {
        if (std.mem.startsWith(u8, rest, operator)) {
            return .{ .next = start + 3, .token = .{ .kind = .operator, .text = rest[0..3] } };
        }
    }

    if (std.mem.startsWith(u8, rest, "=>")) {
        return .{ .next = start + 2, .token = .{ .kind = .arrow, .text = rest[0..2] } };
    }

    if (std.mem.startsWith(u8, rest, ".*")) {
        return .{ .next = start + 2, .token = .{ .kind = .dot_star, .text = rest[0..2] } };
    }

    const two_operators = [_][]const u8{
        "!=",
        "%=",
        "*%",
        "**",
        "*|",
        "+%",
        "++",
        "+|",
        "-%",
        "-|",
        "..",
        "<<",
        "<=",
        "==",
        ">=",
        ">>",
        "||",
    };

    for (two_operators) |operator| {
        if (std.mem.startsWith(u8, rest, operator)) {
            return .{ .next = start + 2, .token = .{ .kind = .operator, .text = rest[0..2] } };
        }
    }

    const kind: ZigToken.Kind = switch (rest[0]) {
        '(', '[', '{' => .open,
        ')', ']', '}' => .close,
        ':' => .colon,
        ',' => .comma,
        '.' => .dot,
        '=' => .assign,
        '&', '*', '?', '!', '+', '-', '/', '%', '|', '^', '~', '<', '>' => .operator,
        else => return null,
    };

    return .{ .next = start + 1, .token = .{ .kind = kind, .text = rest[0..1] } };
}

fn zig_is_element(tokens: []const ZigToken) bool {
    assert(tokens.len > 0);
    assert(tokens.len <= zig_token_count_max);

    if (tokens.len < 2) return false;
    if (tokens[tokens.len - 1].kind != .comma) return false;

    const item = tokens[0 .. tokens.len - 1];
    if (zig_has_top_level_comma(item)) return false;

    if (zig_top_level_arrow(item)) |arrow| return zig_is_switch_prong(item, arrow);

    if (item.len >= 3) {
        if (item[0].kind == .dot) {
            if (item[1].kind == .identifier) {
                if (item[2].kind == .assign) return zig_is_expression(item[3..]);
            }
        }

        if (item[0].kind == .identifier) {
            if (item[1].kind == .assign) return zig_is_expression(item[2..]);
            if (item[1].kind == .colon) return zig_is_field_declaration(item[2..]);
        }
    }

    return zig_is_expression(item);
}

fn zig_has_top_level_comma(tokens: []const ZigToken) bool {
    assert(tokens.len > 0);
    assert(tokens.len <= zig_token_count_max);

    var depth: u32 = 0;

    for (tokens) |token| {
        if (token.kind == .open) depth += 1;
        if (token.kind == .close) depth -|= 1;

        if (depth == 0) {
            if (token.kind == .comma) return true;
        }
    }

    return false;
}

fn zig_top_level_arrow(tokens: []const ZigToken) ?usize {
    assert(tokens.len > 0);
    assert(tokens.len <= zig_token_count_max);

    var depth: u32 = 0;

    for (tokens, 0..) |token, index| {
        if (token.kind == .open) depth += 1;
        if (token.kind == .close) depth -|= 1;

        if (depth == 0) {
            if (token.kind == .arrow) return index;
        }
    }

    return null;
}

fn zig_is_field_declaration(tokens: []const ZigToken) bool {
    assert(tokens.len <= zig_token_count_max);

    if (tokens.len == 0) return false;

    var depth: u32 = 0;

    for (tokens, 0..) |token, index| {
        if (token.kind == .open) depth += 1;
        if (token.kind == .close) depth -|= 1;

        if (depth == 0) {
            if (token.kind == .assign) {
                if (index == 0) return false;
                if (index + 1 >= tokens.len) return false;
                if (!zig_is_expression(tokens[0..index])) return false;
                return zig_is_expression(tokens[index + 1 ..]);
            }
        }
    }

    assert(depth <= tokens.len);

    return zig_is_expression(tokens);
}

fn zig_is_switch_prong(item: []const ZigToken, arrow: usize) bool {
    assert(arrow < item.len);
    assert(item[arrow].kind == .arrow);

    if (arrow == 0) return false;
    if (arrow + 1 >= item.len) return false;
    if (!zig_is_expression(item[0..arrow])) return false;

    const rhs = zig_strip_capture_prefix(item[arrow + 1 ..]);
    return zig_is_expression(rhs);
}

fn zig_strip_capture_prefix(tokens: []const ZigToken) []const ZigToken {
    assert(tokens.len <= zig_token_count_max);

    if (tokens.len < 3) return tokens;
    if (tokens[0].kind != .operator) return tokens;
    if (!std.mem.eql(u8, tokens[0].text, "|")) return tokens;

    var cursor: usize = 1;

    if (tokens[cursor].kind == .operator) {
        if (std.mem.eql(u8, tokens[cursor].text, "*")) cursor += 1;
    }

    if (cursor + 1 >= tokens.len) return tokens;
    if (tokens[cursor].kind != .identifier) return tokens;
    if (tokens[cursor + 1].kind != .operator) return tokens;
    if (!std.mem.eql(u8, tokens[cursor + 1].text, "|")) return tokens;

    const rest = tokens[cursor + 2 ..];

    assert(rest.len < tokens.len);

    return rest;
}

fn zig_is_expression(tokens: []const ZigToken) bool {
    assert(tokens.len <= zig_token_count_max);

    if (tokens.len == 0) return false;

    var state: ZigExpressionState = .{};

    for (0..tokens.len + 1) |_| {
        if (state.cursor >= tokens.len) break;

        if (state.expecting) {
            if (!zig_expression_expect_value(tokens, &state)) return false;
        } else {
            if (!zig_expression_after_value(tokens, &state)) return false;
        }
    }

    assert(state.cursor == tokens.len);

    if (state.depth != 0) return false;
    return !state.expecting;
}

fn zig_expression_expect_value(tokens: []const ZigToken, state: *ZigExpressionState) bool {
    assert(state.cursor < tokens.len);
    assert(state.expecting);

    const token = tokens[state.cursor];

    switch (token.kind) {
        .identifier, .number, .string => {
            state.expecting = false;
            state.cursor += 1;

            return true;
        },
        .dot => return zig_expression_leading_dot(tokens, state),
        .open => return zig_expression_push_bracket(state, token.text[0]),
        .close => return zig_expression_close_empty(tokens, state, token.text[0]),
        .prefix => {
            state.cursor += 1;

            return true;
        },
        .operator => {
            const unary = [_][]const u8{ "!", "&", "*", "-", "-%", "?", "~" };
            if (!scan.word_in(&unary, token.text)) return false;

            state.cursor += 1;

            return true;
        },
        .arrow, .assign, .colon, .comma, .dot_star => return false,
    }
}

fn zig_expression_leading_dot(tokens: []const ZigToken, state: *ZigExpressionState) bool {
    assert(state.cursor < tokens.len);
    assert(tokens[state.cursor].kind == .dot);

    if (state.cursor + 1 >= tokens.len) return false;

    const next = tokens[state.cursor + 1];

    if (next.kind == .open) {
        if (next.text[0] != '{') return false;

        state.cursor += 1;

        return zig_expression_push_bracket(state, '{');
    }

    if (next.kind != .identifier) return false;

    if (state.depth > 0) {
        if (state.brackets[state.depth - 1] == '{') {
            if (state.cursor + 2 < tokens.len) {
                if (tokens[state.cursor + 2].kind == .assign) {
                    state.cursor += 3;

                    return true;
                }
            }
        }
    }

    state.expecting = false;
    state.cursor += 2;

    return true;
}

fn zig_expression_push_bracket(state: *ZigExpressionState, bracket: u8) bool {
    assert(state.depth <= zig_bracket_depth_max);
    assert(bracket == '(' or bracket == '[' or bracket == '{');

    if (state.depth == zig_bracket_depth_max) return false;

    state.brackets[state.depth] = bracket;
    state.depth += 1;
    state.cursor += 1;

    return true;
}

fn zig_expression_close_empty(
    tokens: []const ZigToken,
    state: *ZigExpressionState,
    bracket: u8,
) bool {
    assert(state.cursor < tokens.len);
    assert(bracket == ')' or bracket == ']' or bracket == '}');

    if (state.depth == 0) return false;

    const open = state.brackets[state.depth - 1];
    if (!brackets_match(.{ .close = bracket, .open = open })) return false;
    if (state.cursor == 0) return false;

    switch (tokens[state.cursor - 1].kind) {
        .comma, .open => {},
        else => return false,
    }

    state.depth -= 1;
    state.expecting = false;
    state.cursor += 1;

    return true;
}

fn zig_expression_after_value(tokens: []const ZigToken, state: *ZigExpressionState) bool {
    assert(state.cursor < tokens.len);
    assert(!state.expecting);

    const token = tokens[state.cursor];

    switch (token.kind) {
        .dot => return zig_expression_member(tokens, state),
        .dot_star => {
            state.cursor += 1;

            return true;
        },
        .open => {
            if (token.text[0] == '(') {
                if (zig_preceded_by_bracket_close(tokens, state.cursor)) return false;
            }

            state.expecting = true;

            return zig_expression_push_bracket(state, token.text[0]);
        },
        .close => {
            if (state.depth == 0) return false;

            const open = state.brackets[state.depth - 1];
            if (!brackets_match(.{ .close = token.text[0], .open = open })) return false;

            state.depth -= 1;
            state.cursor += 1;

            return true;
        },
        .comma => {
            if (state.depth == 0) return false;

            state.expecting = true;
            state.cursor += 1;

            return true;
        },
        .colon => {
            if (state.depth == 0) return false;
            if (state.brackets[state.depth - 1] != '[') return false;

            state.expecting = true;
            state.cursor += 1;

            return true;
        },
        .operator => {
            state.expecting = true;
            state.cursor += 1;

            return true;
        },
        .prefix, .identifier => {
            if (!zig_preceded_by_bracket_close(tokens, state.cursor)) return false;
            if (token.kind == .prefix) state.expecting = true;

            state.cursor += 1;

            return true;
        },
        .arrow, .assign, .number, .string => return false,
    }
}

fn zig_expression_member(tokens: []const ZigToken, state: *ZigExpressionState) bool {
    assert(state.cursor < tokens.len);
    assert(tokens[state.cursor].kind == .dot);

    if (state.cursor + 1 >= tokens.len) return false;

    const next = tokens[state.cursor + 1];

    if (next.kind == .identifier) {
        state.cursor += 2;

        return true;
    }

    if (next.kind == .operator) {
        if (std.mem.eql(u8, next.text, "?")) {
            state.cursor += 2;

            return true;
        }
    }

    return false;
}

fn zig_preceded_by_bracket_close(tokens: []const ZigToken, cursor: usize) bool {
    assert(cursor < tokens.len);
    assert(tokens.len <= zig_token_count_max);

    if (cursor == 0) return false;
    if (tokens[cursor - 1].kind != .close) return false;
    return tokens[cursor - 1].text[0] == ']';
}

fn python_tokenize(text: []const u8, out: *[python_token_count_max]PythonToken) ?u32 {
    assert(text.len > 0);
    assert(text.len <= std.math.maxInt(u32));

    var cursor: u32 = 0;
    var count: u32 = 0;

    for (0..text.len + 1) |_| {
        while (cursor < text.len) : (cursor += 1) {
            if (!scan.is_ascii_whitespace(text[cursor])) break;
        }

        if (cursor >= text.len) return count;

        if (text[cursor] == '#') {
            if (count == 0) return null;
            return count;
        }

        if (count == python_token_count_max) return null;

        const scanned = python_scan_token(text, cursor) orelse return null;

        out[count] = scanned.token;
        count += 1;
        cursor = scanned.next;
    }

    return null;
}

fn python_scan_token(text: []const u8, start: u32) ?PythonScanned {
    assert(start < text.len);
    assert(!scan.is_ascii_whitespace(text[start]));

    if (python_scan_string(text, start)) |end| {
        return .{ .next = end, .token = .{ .kind = .string, .text = text[start..end] } };
    }

    const byte = text[start];
    if (byte == 0) return null;

    if (python_is_word_start(byte)) {
        var end = start + 1;

        while (end < text.len) : (end += 1) {
            if (!scan.is_identifier_part(text[end])) break;
        }

        const word = text[start..end];
        const kind = python_word_kind(word);

        return .{ .next = end, .token = .{ .kind = kind, .text = word } };
    }

    if (std.ascii.isDigit(byte)) {
        const end = python_scan_number(text, start);

        return .{ .next = end, .token = .{ .kind = .number, .text = text[start..end] } };
    }

    return python_scan_punctuation(text, start);
}

fn python_is_word_start(byte: u8) bool {
    assert(byte != 0);
    assert(!scan.is_ascii_whitespace(byte));

    if (std.ascii.isAlphabetic(byte)) return true;
    return byte == '_';
}

fn python_word_kind(word: []const u8) PythonToken.Kind {
    assert(word.len > 0);
    assert(python_is_word_start(word[0]));

    if (scan.word_in(&python_literal_words, word)) return .literal;
    if (scan.word_in(&python_keywords, word)) return .keyword;
    return .identifier;
}

fn python_scan_string(text: []const u8, start: u32) ?u32 {
    assert(start < text.len);
    assert(!scan.is_ascii_whitespace(text[start]));

    var cursor = start;

    for (0..2) |_| {
        if (cursor >= text.len) return null;
        if (std.mem.findScalar(u8, "bBfFrRtTuU", text[cursor]) == null) break;

        cursor += 1;
    }

    if (cursor >= text.len) return null;

    const quote = text[cursor];

    switch (quote) {
        '\'', '"' => {},
        else => return null,
    }

    const triple = python_has_triple_quote(text, cursor, quote);

    cursor += if (triple) 3 else 1;

    while (cursor < text.len) {
        if (text[cursor] == '\\') {
            if (cursor + 1 >= text.len) return null;

            cursor += 2;

            continue;
        }

        if (triple) {
            if (python_has_triple_quote(text, cursor, quote)) {
                const end = cursor + 3;

                assert(end > start);
                assert(end <= text.len);

                return end;
            }
        } else {
            if (text[cursor] == quote) {
                const end = cursor + 1;

                assert(end > start);
                assert(end <= text.len);

                return end;
            }
        }

        cursor += 1;
    }

    return null;
}

fn python_has_triple_quote(text: []const u8, cursor: u32, quote: u8) bool {
    assert(cursor < text.len);
    assert(quote == '\'' or quote == '"');

    if (text.len - cursor < 3) return false;
    if (text[cursor] != quote) return false;
    if (text[cursor + 1] != quote) return false;
    return text[cursor + 2] == quote;
}

fn python_scan_number(text: []const u8, start: u32) u32 {
    assert(start < text.len);
    assert(std.ascii.isDigit(text[start]));

    var cursor = start + 1;

    while (cursor < text.len) : (cursor += 1) {
        const byte = text[cursor];
        if (std.ascii.isAlphanumeric(byte)) continue;
        if (byte == '_') continue;
        if (byte == '.') continue;

        if (python_is_exponent_sign(text, .{ .cursor = cursor, .start = start })) continue;

        break;
    }

    assert(cursor > start);
    assert(cursor <= text.len);

    return cursor;
}

fn python_is_exponent_sign(text: []const u8, options: struct { cursor: u32, start: u32 }) bool {
    assert(options.start < options.cursor);
    assert(options.cursor < text.len);

    const byte = text[options.cursor];
    if (byte != '+') {
        if (byte != '-') return false;
    }

    const before = text[options.cursor - 1];
    if (before == 'e') return true;
    return before == 'E';
}

fn python_scan_punctuation(text: []const u8, start: u32) ?PythonScanned {
    assert(start < text.len);
    assert(!scan.is_ascii_whitespace(text[start]));

    const rest = text[start..];
    const three_assign = [_][]const u8{ "**=", "//=", "<<=", ">>=" };

    for (three_assign) |operator| {
        if (std.mem.startsWith(u8, rest, operator)) {
            return .{ .next = start + 3, .token = .{ .kind = .assign, .text = rest[0..3] } };
        }
    }

    if (std.mem.startsWith(u8, rest, "...")) {
        return .{ .next = start + 3, .token = .{ .kind = .literal, .text = rest[0..3] } };
    }

    const two_assign = [_][]const u8{ "+=", "-=", "*=", "/=", "%=", "&=", "|=", "^=", "@=" };

    for (two_assign) |operator| {
        if (std.mem.startsWith(u8, rest, operator)) {
            return .{ .next = start + 2, .token = .{ .kind = .assign, .text = rest[0..2] } };
        }
    }

    if (std.mem.startsWith(u8, rest, "->")) {
        return .{ .next = start + 2, .token = .{ .kind = .arrow, .text = rest[0..2] } };
    }

    const two_operators = [_][]const u8{ "==", "!=", "<=", ">=", ":=", "**", "//", "<<", ">>" };

    for (two_operators) |operator| {
        if (std.mem.startsWith(u8, rest, operator)) {
            return .{ .next = start + 2, .token = .{ .kind = .operator, .text = rest[0..2] } };
        }
    }

    const kind: PythonToken.Kind = switch (rest[0]) {
        '(', '[', '{' => .open,
        ')', ']', '}' => .close,
        ':' => .colon,
        ',' => .comma,
        '.' => .dot,
        '=' => .assign,
        '@' => .at,
        ';' => .semicolon,
        '*' => .star,
        '+', '-', '/', '%', '&', '|', '^', '~', '<', '>' => .operator,
        else => return null,
    };

    return .{ .next = start + 1, .token = .{ .kind = kind, .text = rest[0..1] } };
}

fn python_token_is_keyword(token: *const PythonToken, word: []const u8) bool {
    assert(token.text.len > 0);
    assert(word.len > 0);

    if (token.kind != .keyword) return false;
    return std.mem.eql(u8, token.text, word);
}

fn python_token_opens(token: *const PythonToken, byte: u8) bool {
    assert(token.text.len > 0);
    assert(byte == '(' or byte == '[' or byte == '{');

    if (token.kind != .open) return false;
    return token.text[0] == byte;
}

fn python_token_closes(token: *const PythonToken, byte: u8) bool {
    assert(token.text.len > 0);
    assert(byte == ')' or byte == ']' or byte == '}');

    if (token.kind != .close) return false;
    return token.text[0] == byte;
}

fn python_is_decorator(tokens: []const PythonToken) bool {
    assert(tokens.len > 0);
    assert(tokens.len <= python_token_count_max);

    if (tokens[0].kind != .at) return false;
    if (tokens.len < 2) return false;
    return python_is_expression(tokens[1..], false);
}

fn python_is_import(tokens: []const PythonToken) bool {
    assert(tokens.len > 0);
    assert(tokens.len <= python_token_count_max);

    if (python_token_is_keyword(&tokens[0], "import")) {
        return python_is_import_names(tokens[1..], true);
    }

    if (!python_token_is_keyword(&tokens[0], "from")) return false;

    var cursor: usize = 1;

    while (cursor < tokens.len) : (cursor += 1) {
        if (tokens[cursor].kind == .dot) continue;
        if (std.mem.eql(u8, tokens[cursor].text, "...")) continue;
        break;
    }

    const module_start = cursor;

    while (cursor < tokens.len) : (cursor += 1) {
        if (python_token_is_keyword(&tokens[cursor], "import")) break;
    }

    if (cursor >= tokens.len) return false;
    if (cursor == 1) return false;

    if (cursor > module_start) {
        if (!python_is_dotted_name(tokens[module_start..cursor])) return false;
    }

    const after = tokens[cursor + 1 ..];
    if (after.len == 0) return false;

    if (after.len == 1) {
        if (after[0].kind == .star) return true;
    }

    if (python_token_opens(&after[0], '(')) {
        if (!python_token_closes(&after[after.len - 1], ')')) return false;
        return python_is_import_names(after[1 .. after.len - 1], false);
    }

    return python_is_import_names(after, false);
}

fn python_is_import_names(tokens: []const PythonToken, allow_dots: bool) bool {
    assert(tokens.len <= python_token_count_max);

    if (tokens.len == 0) return false;

    assert(tokens[0].text.len > 0);

    var cursor: usize = 0;

    while (cursor < tokens.len) {
        if (tokens[cursor].kind != .identifier) return false;

        cursor += 1;

        if (allow_dots) {
            while (cursor + 1 < tokens.len) {
                if (tokens[cursor].kind != .dot) break;
                if (tokens[cursor + 1].kind != .identifier) return false;

                cursor += 2;
            }
        }

        if (cursor < tokens.len) {
            if (python_token_is_keyword(&tokens[cursor], "as")) {
                if (cursor + 1 >= tokens.len) return false;
                if (tokens[cursor + 1].kind != .identifier) return false;

                cursor += 2;
            }
        }

        if (cursor == tokens.len) return true;
        if (tokens[cursor].kind != .comma) return false;

        cursor += 1;

        if (cursor == tokens.len) return true;
    }

    return true;
}

fn python_is_dotted_name(tokens: []const PythonToken) bool {
    assert(tokens.len > 0);
    assert(tokens.len <= python_token_count_max);

    if (tokens.len % 2 == 0) return false;

    for (tokens, 0..) |token, index| {
        if (index % 2 == 0) {
            if (token.kind != .identifier) return false;
        } else {
            if (token.kind != .dot) return false;
        }
    }

    return true;
}

fn python_is_block_header(tokens: []const PythonToken) bool {
    assert(tokens.len > 0);
    assert(tokens.len <= python_token_count_max);

    if (tokens.len < 2) return false;
    if (tokens[tokens.len - 1].kind != .colon) return false;

    const head = tokens[0].text;
    const inner = tokens[1 .. tokens.len - 1];

    if (python_token_is_keyword(&tokens[0], "async")) {
        if (tokens.len < 3) return false;

        const async_inner = tokens[2 .. tokens.len - 1];
        if (std.mem.eql(u8, tokens[1].text, "def")) return python_is_def_header(async_inner);
        if (std.mem.eql(u8, tokens[1].text, "for")) return python_is_for_header(async_inner);
        if (std.mem.eql(u8, tokens[1].text, "with")) return python_is_with_header(async_inner);
        return false;
    }

    if (std.mem.eql(u8, head, "def")) return python_is_def_header(inner);
    if (std.mem.eql(u8, head, "class")) return python_is_class_header(inner);
    if (std.mem.eql(u8, head, "else")) return inner.len == 0;
    if (std.mem.eql(u8, head, "try")) return inner.len == 0;
    if (std.mem.eql(u8, head, "finally")) return inner.len == 0;
    if (std.mem.eql(u8, head, "except")) return python_is_except_header(inner);
    if (std.mem.eql(u8, head, "for")) return python_is_for_header(inner);
    if (std.mem.eql(u8, head, "with")) return python_is_with_header(inner);
    if (std.mem.eql(u8, head, "if")) return python_is_expression(inner, false);
    if (std.mem.eql(u8, head, "elif")) return python_is_expression(inner, false);
    if (std.mem.eql(u8, head, "while")) return python_is_expression(inner, false);
    if (std.mem.eql(u8, head, "match")) return python_is_expression(inner, false);
    if (std.mem.eql(u8, head, "case")) return python_is_case_header(inner);
    return false;
}

fn python_is_def_header(tokens: []const PythonToken) bool {
    assert(tokens.len <= python_token_count_max);

    if (tokens.len < 3) return false;
    if (tokens[0].kind != .identifier) return false;

    assert(tokens[0].text.len > 0);

    var cursor: usize = 1;

    if (python_token_opens(&tokens[cursor], '[')) {
        cursor = python_matching_close(tokens, cursor) orelse return false;
        cursor += 1;
    }

    if (cursor >= tokens.len) return false;
    if (!python_token_opens(&tokens[cursor], '(')) return false;

    const close = python_matching_close(tokens, cursor) orelse return false;
    const after = close + 1;
    if (after == tokens.len) return true;
    if (tokens[after].kind != .arrow) return false;
    return python_is_expression(tokens[after + 1 ..], false);
}

fn python_is_class_header(tokens: []const PythonToken) bool {
    assert(tokens.len <= python_token_count_max);

    if (tokens.len == 0) return false;
    if (tokens[0].kind != .identifier) return false;

    var cursor: usize = 1;

    if (cursor < tokens.len) {
        if (python_token_opens(&tokens[cursor], '[')) {
            cursor = (python_matching_close(tokens, cursor) orelse return false) + 1;
        }
    }

    if (cursor < tokens.len) {
        if (python_token_opens(&tokens[cursor], '(')) {
            cursor = (python_matching_close(tokens, cursor) orelse return false) + 1;
        }
    }

    assert(cursor <= tokens.len);

    return cursor == tokens.len;
}

fn python_is_except_header(tokens: []const PythonToken) bool {
    assert(tokens.len <= python_token_count_max);

    if (tokens.len == 0) return true;

    var start: usize = 0;
    if (tokens[0].kind == .star) start = 1;

    const rest = tokens[start..];
    if (rest.len == 0) return false;

    var end = rest.len;

    if (rest.len >= 3) {
        if (python_token_is_keyword(&rest[rest.len - 2], "as")) {
            if (rest[rest.len - 1].kind != .identifier) return false;

            end = rest.len - 2;
        }
    }

    assert(end <= rest.len);

    return python_is_expression(rest[0..end], false);
}

fn python_is_for_header(tokens: []const PythonToken) bool {
    assert(tokens.len <= python_token_count_max);

    const split = python_top_level_keyword(tokens, "in") orelse return false;

    assert(split < tokens.len);

    if (!python_is_targets(tokens[0..split])) return false;
    return python_is_expression(tokens[split + 1 ..], false);
}

fn python_is_with_header(tokens: []const PythonToken) bool {
    assert(tokens.len <= python_token_count_max);

    if (tokens.len == 0) return false;

    var start: usize = 0;
    var depth: u32 = 0;

    for (tokens, 0..) |token, index| {
        if (token.kind == .open) depth += 1;
        if (token.kind == .close) depth -|= 1;

        if (depth == 0) {
            if (token.kind == .comma) {
                if (!python_is_with_item(tokens[start..index])) return false;

                start = index + 1;
            }
        }
    }

    assert(start <= tokens.len);

    if (depth != 0) return false;
    return python_is_with_item(tokens[start..]);
}

fn python_is_with_item(tokens: []const PythonToken) bool {
    assert(tokens.len <= python_token_count_max);

    if (tokens.len == 0) return false;

    if (python_top_level_keyword(tokens, "as")) |split| {
        assert(split < tokens.len);

        if (!python_is_expression(tokens[0..split], false)) return false;
        return python_is_targets(tokens[split + 1 ..]);
    }

    return python_is_expression(tokens, false);
}

fn python_is_case_header(tokens: []const PythonToken) bool {
    assert(tokens.len <= python_token_count_max);

    if (tokens.len == 0) return false;

    var pattern = tokens;

    if (python_top_level_keyword(tokens, "if")) |guard| {
        assert(guard < tokens.len);

        if (!python_is_expression(tokens[guard + 1 ..], false)) return false;

        pattern = tokens[0..guard];
    }

    if (python_top_level_keyword(pattern, "as")) |alias| {
        if (alias + 2 != pattern.len) return false;
        if (pattern[alias + 1].kind != .identifier) return false;

        pattern = pattern[0..alias];
    }

    return python_is_expression(pattern, false);
}

fn python_is_keyword_statement(tokens: []const PythonToken) bool {
    assert(tokens.len > 0);
    assert(tokens.len <= python_token_count_max);

    if (tokens[0].kind != .keyword) return false;

    const head = tokens[0].text;
    const rest = tokens[1..];

    if (std.mem.eql(u8, head, "pass")) return rest.len == 0;
    if (std.mem.eql(u8, head, "break")) return rest.len == 0;
    if (std.mem.eql(u8, head, "continue")) return rest.len == 0;
    if (std.mem.eql(u8, head, "return")) return rest.len == 0 or python_is_expression(rest, false);
    if (std.mem.eql(u8, head, "del")) return python_is_targets(rest);
    if (std.mem.eql(u8, head, "await")) return python_is_expression(rest, false);
    if (std.mem.eql(u8, head, "global")) return python_is_import_names(rest, false);
    if (std.mem.eql(u8, head, "nonlocal")) return python_is_import_names(rest, false);
    if (std.mem.eql(u8, head, "assert")) return python_is_expression(rest, false);

    if (std.mem.eql(u8, head, "yield")) {
        if (rest.len == 0) return true;

        if (python_token_is_keyword(&rest[0], "from")) {
            return python_is_expression(rest[1..], false);
        }

        return python_is_expression(rest, false);
    }

    if (std.mem.eql(u8, head, "raise")) {
        if (rest.len == 0) return true;

        if (python_top_level_keyword(rest, "from")) |split| {
            return python_is_expression(rest[0..split], false) and
                python_is_expression(rest[split + 1 ..], false);
        }

        return python_is_expression(rest, false);
    }

    return false;
}

fn python_is_assignment(tokens: []const PythonToken) bool {
    assert(tokens.len > 0);
    assert(tokens.len <= python_token_count_max);

    var depth: u32 = 0;
    var assign_first: ?usize = null;

    for (tokens, 0..) |token, index| {
        if (token.kind == .open) depth += 1;
        if (token.kind == .close) depth -|= 1;

        if (depth == 0) {
            if (token.kind == .assign) {
                assign_first = index;

                break;
            }
        }
    }

    const eq = assign_first orelse return false;
    if (eq == 0) return false;
    if (eq + 1 >= tokens.len) return false;

    const plain = std.mem.eql(u8, tokens[eq].text, "=");
    if (!python_is_assignment_lhs(tokens[0..eq], plain)) return false;

    if (!plain) return python_is_expression(tokens[eq + 1 ..], false);

    var start = eq + 1;
    depth = 0;

    for (tokens[start..], start..) |token, index| {
        if (token.kind == .open) depth += 1;
        if (token.kind == .close) depth -|= 1;

        if (depth == 0) {
            if (token.kind == .assign) {
                if (!std.mem.eql(u8, token.text, "=")) return false;
                if (!python_is_targets(tokens[start..index])) return false;

                start = index + 1;
            }
        }
    }

    return python_is_expression(tokens[start..], false);
}

fn python_is_assignment_lhs(tokens: []const PythonToken, allow_annotation: bool) bool {
    assert(tokens.len > 0);
    assert(tokens.len <= python_token_count_max);

    if (python_is_targets(tokens)) return true;
    if (!allow_annotation) return false;

    var depth: u32 = 0;

    for (tokens, 0..) |token, index| {
        if (token.kind == .open) depth += 1;
        if (token.kind == .close) depth -|= 1;

        if (depth == 0) {
            if (token.kind == .colon) {
                if (index == 0) return false;
                if (index + 1 >= tokens.len) return false;
                if (!python_is_targets(tokens[0..index])) return false;
                return python_is_expression(tokens[index + 1 ..], false);
            }
        }
    }

    return false;
}

fn python_is_targets(tokens: []const PythonToken) bool {
    assert(tokens.len <= python_token_count_max);

    if (tokens.len == 0) return false;

    assert(tokens[0].text.len > 0);

    var state: TargetState = .{};

    for (0..tokens.len + 1) |_| {
        if (state.cursor >= tokens.len) {
            if (state.depth != 0) return false;
            return !state.expecting or tokens[tokens.len - 1].kind == .comma;
        }

        if (!python_target_step(tokens, &state)) return false;
    }

    return false;
}

fn python_target_opens(token: *const PythonToken) bool {
    assert(token.text.len > 0);

    if (python_token_opens(token, '(')) return true;
    return python_token_opens(token, '[');
}

fn python_target_closes(token: *const PythonToken) bool {
    assert(token.text.len > 0);

    if (python_token_closes(token, ')')) return true;
    return python_token_closes(token, ']');
}

fn python_target_step(tokens: []const PythonToken, state: *TargetState) bool {
    assert(state.cursor < tokens.len);
    assert(tokens.len <= python_token_count_max);

    const token = &tokens[state.cursor];

    if (state.expecting) {
        if (token.kind == .star) {
            state.cursor += 1;

            return true;
        }

        if (python_target_opens(token)) {
            state.depth += 1;
            state.cursor += 1;

            return true;
        }

        if (token.kind != .identifier) return false;

        state.expecting = false;
        state.cursor += 1;

        return true;
    }

    if (token.kind == .dot) {
        if (state.cursor + 1 >= tokens.len) return false;
        if (tokens[state.cursor + 1].kind != .identifier) return false;

        state.cursor += 2;

        return true;
    }

    if (python_token_opens(token, '[')) {
        const close = python_matching_close(tokens, state.cursor) orelse return false;
        if (close <= state.cursor + 1) return false;

        state.cursor = close + 1;

        return true;
    }

    if (python_target_closes(token)) {
        if (state.depth == 0) return false;

        state.depth -= 1;
        state.cursor += 1;

        return true;
    }

    if (token.kind == .comma) {
        state.expecting = true;
        state.cursor += 1;

        return true;
    }

    return false;
}

fn python_is_expression(tokens: []const PythonToken, require_call: bool) bool {
    assert(tokens.len <= python_token_count_max);

    if (tokens.len == 0) return false;

    var state: ExpressionState = .{};

    for (0..tokens.len + 1) |_| {
        if (state.cursor >= tokens.len) break;

        if (state.expecting) {
            if (!python_expression_expect_value(tokens, &state)) return false;
        } else {
            if (!python_expression_after_value(tokens, &state)) return false;
        }
    }

    assert(state.cursor == tokens.len);

    if (state.depth != 0) return false;
    if (state.ternary_pending != 0) return false;

    if (require_call) {
        if (!state.saw_call) return false;
    }

    return !state.expecting or tokens[tokens.len - 1].kind == .comma;
}

fn python_expression_expect_value(tokens: []const PythonToken, state: *ExpressionState) bool {
    assert(state.cursor < tokens.len);
    assert(state.expecting);

    const token = tokens[state.cursor];

    switch (token.kind) {
        .identifier, .literal, .number, .string => {
            state.expecting = false;
            state.cursor += 1;

            return true;
        },
        .open => return python_expression_push_bracket(state, token.text[0]),
        .close => return python_expression_close_empty(tokens, state, token.text[0]),
        .colon => {
            if (state.depth == 0) return false;
            if (state.brackets[state.depth - 1] != '[') return false;

            state.cursor += 1;

            return true;
        },
        .star => {
            state.cursor += 1;

            return true;
        },
        .operator => {
            const unary = [_][]const u8{ "**", "+", "-", "~" };
            if (!scan.word_in(&unary, token.text)) return false;

            state.cursor += 1;

            return true;
        },
        .keyword => {
            const prefix = [_][]const u8{ "await", "not" };

            if (scan.word_in(&prefix, token.text)) {
                state.cursor += 1;

                return true;
            }

            if (std.mem.eql(u8, token.text, "lambda")) {
                return python_skip_lambda_parameters(tokens, state);
            }

            return false;
        },
        .arrow, .assign, .at, .comma, .dot, .semicolon => return false,
    }
}

fn python_expression_push_bracket(state: *ExpressionState, bracket: u8) bool {
    assert(state.depth <= python_bracket_depth_max);
    assert(bracket == '(' or bracket == '[' or bracket == '{');

    if (state.depth == python_bracket_depth_max) return false;

    state.brackets[state.depth] = bracket;
    state.depth += 1;
    state.cursor += 1;

    return true;
}

fn python_expression_close_empty(
    tokens: []const PythonToken,
    state: *ExpressionState,
    bracket: u8,
) bool {
    assert(state.cursor < tokens.len);
    assert(bracket == ')' or bracket == ']' or bracket == '}');

    if (state.depth == 0) return false;

    const open = state.brackets[state.depth - 1];
    if (!brackets_match(.{ .close = bracket, .open = open })) return false;
    if (state.cursor == 0) return false;

    switch (tokens[state.cursor - 1].kind) {
        .colon, .comma, .open => {},
        else => return false,
    }

    state.depth -= 1;
    state.expecting = false;
    state.cursor += 1;

    return true;
}

fn python_expression_after_value(tokens: []const PythonToken, state: *ExpressionState) bool {
    assert(state.cursor < tokens.len);
    assert(!state.expecting);

    const token = tokens[state.cursor];

    switch (token.kind) {
        .dot => {
            if (state.cursor + 1 >= tokens.len) return false;
            if (tokens[state.cursor + 1].kind != .identifier) return false;

            state.cursor += 2;

            return true;
        },
        .open => {
            if (token.text[0] == '{') return false;
            if (token.text[0] == '(') state.saw_call = true;

            state.expecting = true;

            return python_expression_push_bracket(state, token.text[0]);
        },
        .close => {
            if (state.depth == 0) return false;

            const open = state.brackets[state.depth - 1];
            if (!brackets_match(.{ .close = token.text[0], .open = open })) return false;

            state.depth -= 1;
            state.cursor += 1;

            return true;
        },
        .comma, .operator, .star, .at => {
            state.expecting = true;
            state.cursor += 1;

            return true;
        },
        .colon => {
            if (state.depth == 0) return false;

            state.expecting = true;
            state.cursor += 1;

            return true;
        },
        .assign => return python_expression_keyword_assign(tokens, state, token.text),
        .string => {
            if (state.cursor == 0) return false;
            if (tokens[state.cursor - 1].kind != .string) return false;

            state.cursor += 1;

            return true;
        },
        .keyword => return python_expression_after_keyword(tokens, state),
        .arrow, .identifier, .literal, .number, .semicolon => return false,
    }
}

fn python_expression_keyword_assign(
    tokens: []const PythonToken,
    state: *ExpressionState,
    operator: []const u8,
) bool {
    assert(state.cursor < tokens.len);
    assert(operator.len > 0);

    if (state.depth == 0) return false;
    if (state.brackets[state.depth - 1] != '(') return false;
    if (!std.mem.eql(u8, operator, "=")) return false;
    if (state.cursor == 0) return false;
    if (tokens[state.cursor - 1].kind != .identifier) return false;

    state.expecting = true;
    state.cursor += 1;

    return true;
}

fn python_expression_after_keyword(tokens: []const PythonToken, state: *ExpressionState) bool {
    assert(state.cursor < tokens.len);
    assert(tokens[state.cursor].kind == .keyword);

    const word = tokens[state.cursor].text;
    const binary = [_][]const u8{ "and", "in", "is", "or" };

    if (scan.word_in(&binary, word)) {
        state.expecting = true;
        state.cursor += 1;

        return true;
    }

    if (std.mem.eql(u8, word, "not")) {
        if (state.cursor + 1 >= tokens.len) return false;
        if (!python_token_is_keyword(&tokens[state.cursor + 1], "in")) return false;

        state.expecting = true;
        state.cursor += 2;

        return true;
    }

    if (std.mem.eql(u8, word, "if")) {
        if (state.depth == 0) state.ternary_pending += 1;

        state.expecting = true;
        state.cursor += 1;

        return true;
    }

    if (std.mem.eql(u8, word, "else")) {
        if (state.depth == 0) {
            if (state.ternary_pending == 0) return false;

            state.ternary_pending -= 1;
        }

        state.expecting = true;
        state.cursor += 1;

        return true;
    }

    if (state.depth == 0) return false;

    if (std.mem.eql(u8, word, "for")) {
        state.expecting = true;
        state.cursor += 1;

        return true;
    }

    if (std.mem.eql(u8, word, "async")) {
        if (state.cursor + 1 >= tokens.len) return false;
        if (!python_token_is_keyword(&tokens[state.cursor + 1], "for")) return false;

        state.expecting = true;
        state.cursor += 2;

        return true;
    }

    return false;
}

fn python_skip_lambda_parameters(tokens: []const PythonToken, state: *ExpressionState) bool {
    assert(state.cursor < tokens.len);
    assert(python_token_is_keyword(&tokens[state.cursor], "lambda"));

    const start = state.cursor + 1;
    var depth: u32 = 0;

    for (tokens[start..], start..) |token, index| {
        if (token.kind == .open) depth += 1;
        if (token.kind == .close) depth -|= 1;

        if (depth == 0) {
            if (token.kind == .colon) {
                state.cursor = index + 1;

                return true;
            }
        }
    }

    return false;
}

fn python_matching_close(tokens: []const PythonToken, open: usize) ?usize {
    assert(open < tokens.len);
    assert(tokens[open].kind == .open);

    var depth: u32 = 0;

    for (tokens[open..], open..) |token, index| {
        if (token.kind == .open) depth += 1;

        if (token.kind == .close) {
            depth -|= 1;

            if (depth == 0) return index;
        }
    }

    return null;
}

fn python_top_level_keyword(tokens: []const PythonToken, word: []const u8) ?usize {
    assert(word.len > 0);
    assert(tokens.len <= python_token_count_max);

    var depth: u32 = 0;

    for (tokens, 0..) |*token, index| {
        if (token.kind == .open) depth += 1;
        if (token.kind == .close) depth -|= 1;

        if (depth == 0) {
            if (python_token_is_keyword(token, word)) return index;
        }
    }

    return null;
}

fn brackets_match(options: struct { close: u8, open: u8 }) bool {
    assert(options.open == '(' or options.open == '[' or options.open == '{');
    assert(options.close == ')' or options.close == ']' or options.close == '}');

    return (options.open == '(' and options.close == ')') or
        (options.open == '[' and options.close == ']') or
        (options.open == '{' and options.close == '}');
}

fn carries_a_bare_url(stripped: []const u8) bool {
    assert(stripped.len >= url_scheme_mark.len);

    var rest = stripped;

    for (0..stripped.len) |_| {
        const at = scan.find(&.{ .haystack = rest, .needle = url_scheme_mark }) orelse return false;
        const target = std.mem.findLast(u8, rest[0..at], link_target_open) orelse return true;
        const between = rest[target + link_target_open.len .. at];

        assert(target < at);

        if (std.mem.findAny(u8, between, ") ") != null) return true;

        rest = rest[at + url_scheme_mark.len ..];
    }

    return false;
}

fn opens_a_code_span(stripped: []const u8) bool {
    assert(stripped.len > 0);

    return std.mem.countScalar(u8, stripped, code_span_mark) % 2 == 1;
}

fn closes_a_parenthetical(stripped: []const u8) bool {
    assert(stripped.len > 0);

    if (stripped[stripped.len - 1] != parenthetical_close) return false;

    var depth: u32 = 0;
    var cursor = stripped.len;

    for (0..stripped.len) |_| {
        cursor -= 1;

        if (stripped[cursor] == parenthetical_close) depth += 1;
        if (stripped[cursor] != parenthetical_open) continue;

        depth -= 1;

        if (depth == 0) break;
    }

    if (depth != 0) return false;
    if (cursor == 0) return false;
    if (stripped[cursor - 1] == link_label_close[0]) return true;
    return scan.is_ascii_whitespace(stripped[cursor - 1]);
}

fn opens_a_heading(stripped: []const u8) bool {
    assert(stripped.len > 0);

    const level = std.mem.findNone(u8, stripped, heading_marks) orelse return false;
    if (level == 0) return false;
    if (level > heading_level_max) return false;
    return stripped[level] == ' ';
}

fn defines_a_link(stripped: []const u8) bool {
    assert(stripped.len > 0);

    if (stripped[0] != link_label_open) return false;

    const close = std.mem.findScalar(u8, stripped, link_label_close[0]) orelse return false;

    assert(close > 0);

    return std.mem.startsWith(u8, stripped[close..], link_label_close);
}

fn closing_byte(context: *const Context, text: []const u8) u8 {
    assert(text.len > 0);

    const last = text[text.len - 1];

    assert(!scan.is_ascii_whitespace(last));

    if (stop_within_marks(context, text)) |stop| return stop;
    if (last != parenthetical_close) return last;
    if (text.len < 2) return last;

    const before = text[text.len - 2];
    if (std.mem.findScalar(u8, sentence_ends, before) == null) return last;
    if (std.mem.endsWith(u8, text, ellipsis_close)) return last;

    assert(before != parenthetical_close);

    return before;
}

fn stop_within_marks(context: *const Context, text: []const u8) ?u8 {
    assert(text.len > 0);
    assert(text.len <= context.source.len);

    const marks = closing_marks(context.front.language);
    const sentence = std.mem.trimEnd(u8, text, marks);
    if (sentence.len == text.len) return null;
    if (sentence.len < 2) return null;

    const stop = sentence[sentence.len - 1];
    if (std.mem.findScalar(u8, sentence_ends, stop) == null) return null;

    if (text[sentence.len] == code_span_mark) {
        if (stop != full_stop) return null;
    }

    const before = sentence[sentence.len - 2];

    assert(!scan.is_ascii_whitespace(stop));

    if (std.ascii.isAlphanumeric(before)) return stop;
    if (std.mem.findScalar(u8, closers, before) != null) return stop;
    return null;
}

fn closing_marks(language: scylla.Language) []const u8 {
    assert(languages.linted_set.contains(language));

    return switch (language) {
        .css, .go, .javascript, .markup, .odin, .python, .rust, .typescript => "\"'`*_",
        .zig => "\"'`_",
    };
}

fn opens_with_a_directive(text: []const u8, prefixes: []const []const u8) bool {
    assert(text.len > 0);
    assert(prefixes.len <= std.math.maxInt(u32));

    for (prefixes) |directive| {
        assert(directive.len > 0);

        if (!std.mem.startsWith(u8, text, directive)) continue;
        if (text.len == directive.len) return true;
        if (!scan.is_identifier_part(directive[directive.len - 1])) return true;
        if (!scan.is_identifier_part(text[directive.len])) return true;
    }

    return false;
}

fn opens_with_a_scanner_directive(text: []const u8) bool {
    assert(text.len > 0);
    assert(text.len <= std.math.maxInt(u32));

    for (scanner_directives) |directive| {
        if (!std.ascii.startsWithIgnoreCase(text, directive)) continue;
        if (text.len == directive.len) return true;
        if (!scan.is_identifier_part(directive[directive.len - 1])) return true;
        if (!scan.is_identifier_part(text[directive.len])) return true;
    }

    return false;
}

fn opens_with_a_tool_directive(body: []const u8) bool {
    assert(body.len > 0);

    const colon = std.mem.findScalar(u8, body, tool_directive_separator) orelse return false;
    if (colon == 0) return false;
    if (colon + 1 >= body.len) return false;

    for (body[0 .. colon + 2], 0..) |byte, at| {
        if (at == colon) continue;
        if (std.ascii.isLower(byte)) continue;
        if (std.ascii.isDigit(byte)) continue;
        return false;
    }

    return true;
}

fn is_typescript_triple_slash(body: []const u8) bool {
    assert(body.len > 0);

    if (body[0] != '/') return false;

    const rest = std.mem.trimStart(u8, body[1..], ascii_whitespace);
    if (rest.len == 0) return false;

    assert(rest.len < body.len);

    return opens_with_a_directive(rest, &typescript_triple_slash_tags);
}

fn starts_with_any(text: []const u8, prefixes: []const []const u8) bool {
    assert(text.len > 0);
    assert(prefixes.len <= std.math.maxInt(u32));

    for (prefixes) |prefix| {
        assert(prefix.len > 0);

        if (std.mem.startsWith(u8, text, prefix)) return true;
    }

    return false;
}

fn is_a_marker(stripped: []const u8) bool {
    assert(stripped.len > 0);
    assert(!scan.is_ascii_whitespace(stripped[0]));

    if (std.mem.findAny(u8, stripped, ascii_whitespace) != null) return false;

    const body = if (stripped[stripped.len - 1] == ':')
        stripped[0 .. stripped.len - 1]
    else
        stripped;

    if (body.len == 0) return false;
    return std.mem.findAny(u8, body, ":/_-") != null;
}

fn is_a_marker_closing_colon(stripped: []const u8) bool {
    assert(stripped.len > 0);
    assert(!scan.is_ascii_whitespace(stripped[0]));

    if (!is_a_marker(stripped)) return false;

    const colon = std.mem.findScalar(u8, stripped, ':') orelse return false;

    return colon + 1 == stripped.len;
}

fn closes_with_a_link(stripped: []const u8) bool {
    assert(stripped.len > 0);

    if (stripped[0] == link_label_open) return true;
    return std.mem.findScalar(u8, sentence_ends, stripped[stripped.len - 1]) != null;
}

fn fences(context: *const Context, comment: *const CommentLine) bool {
    assert(!comment.trailing);

    const body = std.mem.trimStart(u8, context.span_text(comment.body), ascii_whitespace);

    assert(body.len <= comment.body.length);

    return std.mem.startsWith(u8, body, fence_mark);
}

fn continues(
    context: *const Context,
    options: struct { earlier: *const CommentLine, later: *const CommentLine },
) bool {
    assert(options.earlier.line < options.later.line);
    assert(!options.later.trailing);

    if (options.earlier.line + 1 != options.later.line) return false;
    if (options.earlier.column != options.later.column) return false;

    const earlier = marker_of(context, options.earlier);
    const later = marker_of(context, options.later);

    return std.mem.eql(u8, earlier, later);
}

fn marker_of(context: *const Context, comment: *const CommentLine) []const u8 {
    assert(comment.marker > 0);
    assert(comment.body.offset == comment.start + comment.marker);

    const marker = context.source[comment.start..comment.body.offset];

    assert(marker.len == comment.marker);

    return marker;
}

fn ends_a_sentence(context: *const Context, comment: *const CommentLine) bool {
    assert(!comment.trailing);

    const raw = std.mem.trimEnd(u8, context.span_text(comment.body), ascii_whitespace);

    assert(raw.len <= comment.body.length);

    const body = if (embedded_directive_start(context, raw)) |at|
        std.mem.trimEnd(u8, raw[0..at], ascii_whitespace)
    else
        raw;

    if (body.len == 0) return false;
    if (ends_with_abbreviation(body)) return false;
    return std.mem.findScalar(u8, sentence_ends, closing_byte(context, body)) != null;
}

fn embedded_directive_start(context: *const Context, text: []const u8) ?usize {
    assert(text.len <= context.source.len);

    if (context.front.language != .python) return null;

    for (text, 0..) |byte, index| {
        if (byte != '#') continue;
        if (index == 0) continue;
        if (!scan.is_ascii_whitespace(text[index - 1])) continue;

        const tail = std.mem.trimStart(u8, text[index + 1 ..], ascii_whitespace);
        if (tail.len == 0) continue;
        if (is_embedded_python_directive(context, tail)) return index;
    }

    assert(context.front.language == .python);

    return null;
}

fn is_embedded_python_directive(context: *const Context, tail: []const u8) bool {
    assert(tail.len > 0);
    assert(context.front.language == .python);

    if (opens_with_word_ignore_case(&.{ .text = tail, .word = "noqa" })) return true;
    if (opens_with_a_directive(tail, context.conventions.comment_directives)) return true;
    if (opens_with_a_directive(tail, context.conventions.suppression_markers)) return true;

    for (directives) |marker| {
        if (contains_ignore_case(&.{ .haystack = tail, .needle = marker })) return true;
    }

    return false;
}

fn opens_with_word_ignore_case(options: *const struct { text: []const u8, word: []const u8 }) bool {
    assert(options.text.len > 0);
    assert(options.word.len > 0);

    if (options.text.len < options.word.len) return false;
    if (!std.ascii.eqlIgnoreCase(options.text[0..options.word.len], options.word)) return false;
    if (options.text.len == options.word.len) return true;
    return !scan.is_identifier_part(options.text[options.word.len]);
}

fn comment_check(
    context: *const Context,
    sink: *Sink,
    comment: *const CommentLine,
    place: Place,
) void {
    if (!comment.prose) return;
    if (comment.bridged_url) return;

    const body = context.span_text(comment.body);
    const stripped = std.mem.trimStart(u8, body, ascii_whitespace);
    const ends = comment.start + comment.marker + comment.body.length;

    assert(stripped.len > 0);
    assert(ends == comment.body.end());

    if (!has_unicode_letter(stripped)) return;

    comment_space(sink, comment, body);

    if (comment.shared) return;

    if (place.opens) {
        if (unicode.decode(stripped, 0)) |lead| {
            if (naming.is_unicode_lower(lead.value)) {
                if (!opens_with_file_identifier(context, stripped)) {
                    comment_capital(sink, comment, stripped, lead);
                }
            }
        }
    }

    if (!place.closes) return;
    if (embedded_directive_start(context, stripped) != null) return;

    const last = closing_byte(context, stripped);

    if (std.mem.findScalar(u8, terminators, last) == null) comment_stop(sink, comment, last);
    if (last != ':') return;
    if (followed(context, comment)) return;

    sink.report(.{ .offset = ends - 1, .length = 1 }, message_colon);
}

fn comment_space_check(context: *const Context, sink: *Sink, comment: *const CommentLine) void {
    assert(comment.trailing);
    assert(comment.body.offset == comment.start + comment.marker);

    if (!comment.prose) return;
    if (comment.bridged_url) return;

    const body = context.span_text(comment.body);
    if (!has_unicode_letter(body)) return;

    comment_space(sink, comment, body);
}

fn followed(context: *const Context, comment: *const CommentLine) bool {
    assert(comment.line < context.line_count());

    const next = line_after_directives(context, comment.line);
    if (next >= context.line_count()) return false;

    const text = context.line_text(next);
    const trimmed = scan.trim_ascii(text);

    assert(trimmed.len <= text.len);

    if (trimmed.len == 0) return false;
    if (std.mem.findScalar(u8, closers, trimmed[0]) != null) return false;

    const indent = scan.indent_width(context.line_text(comment.line));

    return scan.indent_width(text) >= indent;
}

fn line_after_directives(context: *const Context, line: u32) u32 {
    assert(line < context.line_count());

    for (line + 1..context.line_count()) |next| {
        const text = scan.trim_ascii(context.line_text(@intCast(next)));
        if (!is_directive_line(context, text)) return @intCast(next);
    }

    return context.line_count();
}

fn is_directive_line(context: *const Context, text: []const u8) bool {
    assert(text.len <= context.source.len);

    const block = context.grammar.comment_block_open;
    const lines = std.mem.startsWith(u8, text, context.grammar.comment_prefix);
    const blocks = block.len > 0 and std.mem.startsWith(u8, text, block);
    const opened = lines or blocks;
    if (!opened) return false;

    for (directives) |marker| {
        if (contains_ignore_case(&.{ .haystack = text, .needle = marker })) return true;
    }

    return false;
}

fn comment_space(sink: *Sink, comment: *const CommentLine, body: []const u8) void {
    assert(body.len > 0);
    assert(body.len == comment.body.length);

    if (body[0] == ' ') return;

    const at: Span = .{ .offset = comment.start + comment.marker, .length = 0 };

    assert(at.offset == comment.body.offset);

    sink.fix_begin("Insert a space", .safe, comment.line);
    sink.fix_edit(at, " ");
    sink.report_fixed(at, message_space);
}

fn comment_capital(
    sink: *Sink,
    comment: *const CommentLine,
    stripped: []const u8,
    lead: unicode.Scalar,
) void {
    assert(stripped.len <= comment.body.length);
    assert(naming.is_unicode_lower(lead.value));

    const offset = comment.body.end() - @as(u32, @intCast(stripped.len));
    const at: Span = .{ .offset = offset, .length = lead.width };

    if (lead.width == 1) {
        const upper = [1]u8{std.ascii.toUpper(stripped[0])};

        sink.fix_begin("Capitalize the first word", .safe, comment.line);
        sink.fix_edit(at, &upper);
        sink.report_fixed(at, message_capital);

        return;
    }

    sink.report(at, message_capital);
}

fn comment_stop(sink: *Sink, comment: *const CommentLine, last: u8) void {
    assert(comment.prose);
    assert(std.mem.findScalar(u8, terminators, last) == null);

    const at: Span = .{ .offset = comment.body.end(), .length = 0 };

    if (std.mem.findScalar(u8, separators, last) != null) {
        sink.report(at, message_stop);

        return;
    }

    sink.fix_begin("Append a full stop", .safe, comment.line);
    sink.fix_edit(at, ".");
    sink.report_fixed(at, message_stop);
}

fn expect_count(language: scylla.Language, source: []const u8, expected: u32) !void {
    assert(languages.linted_set.contains(language));
    assert(source.len > 0);

    var findings = try testing.analyze(@This(), language, source);
    defer findings.deinit();

    if (findings.count() != expected) findings.print();

    try std.testing.expectEqual(expected, findings.count());
}

fn expect_mentions(source: []const u8, expected: []const []const u8) !void {
    assert(source.len > 0);
    assert(expected.len > 0);

    var findings = try testing.analyze(@This(), .rust, source);
    defer findings.deinit();

    if (findings.count() != expected.len) findings.print();

    try std.testing.expectEqual(expected.len, findings.count());

    for (expected, 0..) |text, index| {
        try std.testing.expect(std.mem.find(u8, findings.message(@intCast(index)), text) != null);
    }
}

test "a block comment on one line is a comment" {
    const source = "package main\n\n/* lowercase without a stop */\nfunc run() {}\n";

    try expect_count(.go, source, 2);
}

test "a block comment run joins at one column" {
    const source = "package main\n\nfunc run() {\n\t/* one line without a stop */\n" ++
        "\t/* And a second. */\n\twork()\n}\n";

    try expect_count(.go, source, 1);
}

test "a block comment run at two indents does not join" {
    const source = "package main\n\nfunc run() {\n\t/* one line without a stop */\n" ++
        "\t\t/* And a second. */\n\twork()\n}\n";

    try expect_count(.go, source, 2);
}

test "a well formed block comment is quiet" {
    try testing.expect_quiet(@This(), .go, "package main\n\n/* Proper form. */\nfunc run() {}\n");
}

test "a block doc comment stays out of the walk" {
    const source = "package main\n\n/** lowercase without a stop */\nfunc run() {}\n";

    try testing.expect_quiet(@This(), .go, source);
}

test "a comment with no space is reported" {
    try expect_mentions("//This is a note.\nfn f() {}\n", &.{"space"});
}

test "a windows comment takes its space before the carriage return" {
    const source = "//This is a note.\r\nfn f() {}\r\n";

    try testing.expect_fixed(
        @This(),
        .rust,
        &.{
            .expected = "// This is a note.\r\nfn f() {}\r\n",
            .source = source,
        },
        .safe,
    );
}

test "a suppression marker is a directive rather than prose" {
    try testing.expect_quiet(@This(), .go, "fn f() {\n    // go:nosplit\n}\n");
    try expect_count(.go, "fn f() {\n    // go nosplit\n}\n", 2);
}

test "the three comment fixes converge one row at a time" {
    const source = "//this is a note\nfn f() {}\n";

    try testing.expect_fixed(
        @This(),
        .rust,
        &.{
            .expected = "// This is a note.\nfn f() {}\n",
            .source = source,
        },
        .safe,
    );
}

test "a python comment gains its space" {
    const source = "#a note here.\nvalue = 1\n";

    try testing.expect_fixed(
        @This(),
        .python,
        &.{ .expected = "# A note here.\nvalue = 1\n", .source = source },
        .safe,
    );
}

test "a lower case comment is reported" {
    try expect_count(.rust, "// this is a note.\nfn f() {}\n", 1);
}

test "an unterminated comment is reported" {
    try expect_count(.python, "# This is a longer note\ndef f():\n    pass\n", 1);
}

test "a well formed comment is quiet" {
    try testing.expect_quiet(@This(), .rust, "// This is a note.\nfn f() {}\n");
}

test "a comment run reports one capital and one stop" {
    const source = "// this comment wraps\n// across two lines\nfn f() {}\n";

    try expect_mentions(source, &.{ "lower case", "full stop" });
}

test "a byte order mark does not break the run it opens" {
    const plain = "// This comment wraps\n// across two lines.\nfn f() {}\n";
    const marked = "\xef\xbb\xbf// This comment wraps\n// across two lines.\nfn f() {}\n";

    try testing.expect_quiet(@This(), .rust, plain);
    try testing.expect_quiet(@This(), .rust, marked);
}

test "a run breaks where the column moves" {
    try expect_count(.rust, "// one wrapped note\n    // two wrapped note\nfn f() {}\n", 4);
}

test "commented out code is not prose" {
    try testing.expect_quiet(@This(), .rust, "//     let value = 1;\nfn f() {}\n");
}

test "a line closing on a code link carries its sentence" {
    const source = "/// The mesh must be a [`TriangleList`]\n/// and must carry a [`Position`]\n" ++
        "/// attribute.\nfn f() {}\n";

    const alone = "/// See [`TriangleList`]\nfn f() {}\n/// the mesh holds a position\nfn g() {}\n";

    try testing.expect_quiet(@This(), .rust, source);
    try expect_count(.rust, alone, 3);
}

test "a list item is not prose" {
    try testing.expect_quiet(@This(), .rust, "// - one item\n// - two item\nfn f() {}\n");
}

test "a line indented under a list item continues the item's sentence" {
    const continued = "/// Two cases follow:\n/// - Let `A` be the maximum count\n" ++
        "///   due to appends. (In other words, `A` counts appends.)\n" ++
        "/// - Let `B` be the minimum count.\nfn f() {}\n";

    const unstopped = "/// - Let `A` be the maximum count\n///   due to appends\n" ++
        "/// - Let `B` be the minimum count.\nfn f() {}\n";

    const outdented = "/// - Let `A` be the maximum count\n/// due to appends.\nfn f() {}\n";

    try testing.expect_quiet(@This(), .rust, continued);
    try expect_mentions(unstopped, &.{"full stop"});
    try expect_mentions(outdented, &.{"lower case"});
}

test "a language directive is not prose" {
    try testing.expect_quiet(@This(), .rust, "// clippy::all is off here\nfn f() {}\n");
    try testing.expect_quiet(@This(), .go, "//go:generate stringer -type=Kind\nfunc f() {}\n");
    try testing.expect_quiet(@This(), .python, "# type: ignore\ndef f():\n    pass\n");
}

test "a doc comment is a comment in rust and zig" {
    try expect_count(.rust, "/// a doc note\nfn f() {}\n", 2);
    try expect_count(.zig, "/// a doc note\nfn f() void {}\n", 2);
}

test "a markdown heading of any level is not prose" {
    const headings = "//! ## Design\n//!\n//! ### Data formats\n//!\n//! Serde is a framework.\n" ++
        "fn f() {}\n";

    try testing.expect_quiet(@This(), .rust, headings);
    try expect_mentions("/// ##Design\nfn f() {}\n", &.{"full stop"});
}

test "a markdown heading and a fenced block are not prose" {
    const source = "/// # Examples\n///\n/// ```\n/// let held = f();\n/// ```\n/// Runs.\n" ++
        "fn f() {}\n";

    try testing.expect_quiet(@This(), .rust, source);
}

test "a run breaks at a full stop so each sentence is checked" {
    const source = "// First.\n// second no capital\n// Third no stop\n// Fourth.\nfn f() {}\n";

    try expect_mentions(source, &.{"lower case"});
}

test "a colon wants something to follow" {
    try expect_mentions("fn f() {\n    let a = 1;\n    // Then this:\n}\n", &.{"colon"});
    try expect_count(.rust, "fn f() {\n    // Then this:\n\n    let a = 1;\n}\n", 1);
    try testing.expect_quiet(@This(), .rust, "fn f() {\n    // Then this:\n    let a = 1;\n}\n");
}

test "a block comment that code follows on its line shares the line" {
    const source = "package p\n\nVALUES :: [2]u64{\n\t/* seeded value */ 0x2ce57620,\n" ++
        "\t/* plain value */ 0x997f,\n}\n\n/* a lower case comment */\n";

    try expect_count(.odin, source, 2);
}

test "a trailing comment wants its space but no punctuation" {
    try testing.expect_quiet(@This(), .rust, "fn f() {} // a note here\n");
    try expect_mentions("fn f() {} //a note here\n", &.{"space"});
}

test "a sentence closing inside a parenthesis closes with its full stop" {
    const closed = "// The second example costs more for large files. (Of course, chunks may\n" ++
        "// be needed for very large files.)\nfn f() {}\n";

    const open = "// The second example costs more for large files. (Of course, chunks may\n" ++
        "// be needed for very large files)\nfn f() {}\n";

    const variadic = "/// Matches the C declaration:\n/// int foo(int bar, ...)\nfn f() {}\n";

    try testing.expect_quiet(@This(), .rust, closed);
    try testing.expect_quiet(@This(), .rust, variadic);
    try expect_mentions(open, &.{"full stop"});
}

test "a stop inside a closing mark closes the sentence" {
    const quoted = "// The text reads \"less than zero if neither is NaN, and the first\n" ++
        "// is strictly less than the second.\"\nfn f() {}\n";

    const emphasised = "/// **Use this only where the types are unknown at compile time.**\n" ++
        "fn f() {}\n";

    const spanned = "/// After a flush, every call results in `error.WriteFailed.`\nfn f() {}\n";
    const literal = "// Skip each name that starts with `.`\nfn f() {}\n";
    const named = "// This is clearer than a call to `panic!`\nfn f() {}\n";
    const elided = "// The last value adds \"...\"\nfn f() {}\n";
    const dereferenced = "// The loop reads through held.*\nconst a = 1;\n";

    try testing.expect_quiet(@This(), .rust, quoted);
    try testing.expect_quiet(@This(), .rust, emphasised);
    try testing.expect_quiet(@This(), .rust, spanned);
    try expect_mentions(literal, &.{"full stop"});
    try expect_mentions(named, &.{"full stop"});
    try expect_mentions(elided, &.{"full stop"});
    try expect_count(.zig, dereferenced, 1);
}

test "a code fence ends with the comment that holds it" {
    const unclosed = "/// ```\n/// let held = f();\nfn f() {}\n\n" ++
        "/// ```\n/// let held = g();\n/// ```\n/// opens in lower case.\nfn g() {}\n";

    const split = "//! Runs the example.\n//! ```rust\n#![doc = include_str!(\"held.rs\")]\n" ++
        "//! // reads the file\n//! ```\n//! opens in lower case.\n";

    try testing.expect_anchors(@This(), .rust, unclosed, &.{.{ 8, 5 }});
    try testing.expect_anchors(@This(), .rust, split, &.{.{ 6, 5 }});
}

test "a line indented under an ordered item continues the item's sentence" {
    const continued = "/// 3. Move parts of the pass into the build. If the pass has\n" ++
        "///    fewer states to read, then it runs faster.\n" ++
        "/// 10. Move the rest, which the\n///     build reads.\nfn f() {}\n";

    const unstopped = "/// 1. Move parts of the pass\n///    into the build\nfn f() {}\n";
    const code = "/// 1. Call the build.\n///         let held = build()\nfn f() {}\n";

    const nested = "/// 1. Move the parts in two steps.\n///    1. first the states\n" ++
        "/// 2. Read them.\nfn f() {}\n";

    try testing.expect_quiet(@This(), .rust, continued);
    try testing.expect_quiet(@This(), .rust, code);
    try testing.expect_quiet(@This(), .rust, nested);
    try testing.expect_anchors(@This(), .rust, unstopped, &.{.{ 2, 22 }});
}

test "a link reference definition is data rather than prose" {
    const definition = "/// See [the module docs] for cancellation.\n///\n" ++
        "/// [the module docs]: crate::task#cancellation\nfn f() {}\n";

    const sentence = "/// [The module docs] describe cancellation\nfn f() {}\n";

    try testing.expect_quiet(@This(), .rust, definition);
    try expect_mentions(sentence, &.{"full stop"});
}

test "a short comment still wants its full stop" {
    try expect_mentions("// MIT\nfn f() {}\n", &.{"full stop"});
}

test "a directive comment is quiet" {
    try testing.expect_quiet(@This(), .rust, "// tigerstyle-ignore: TS002\nfn f() {}\n");
}

test "an indented comment body is code rather than prose" {
    const code = "fn helper() {\n    //     note here\n    let a = 1;\n}\n";
    const prose = "fn helper() {\n    // note here\n    let a = 1;\n}\n";

    try testing.expect_quiet(@This(), .rust, code);

    var findings = try testing.analyze(@This(), .rust, prose);
    defer findings.deinit();

    try std.testing.expect(!findings.empty());
}

test "a markdown link target is prose rather than a bare url" {
    const linked = "/// Alternatively, consider using\n" ++
        "/// [`lazy_static`](https://crates.io/crates/lazy_static)\n/// or\n" ++
        "/// [`once_cell`](https://crates.io/crates/once_cell),\n" ++
        "/// which will guarantee safety for you.\nfn f() {}\n";

    const wrapped = "/// See the spec at\n/// https://example.com/spec\n" ++
        "/// for details.\nfn f() {}\n";

    const standalone = "/// https://example.com/spec\nfn f() {}\n";

    try testing.expect_quiet(@This(), .rust, linked);
    try testing.expect_quiet(@This(), .rust, wrapped);
    try testing.expect_quiet(@This(), .rust, standalone);
}

test "a link that closes a sentence is no marker" {
    const source = "/// Returns a manually set prefilter, if one was set by\n" ++
        "/// [`Config::prefilter`].\nfn f() {}\n";

    try testing.expect_quiet(@This(), .rust, source);
    try testing.expect_quiet(@This(), .rust, "// TODO:refactor\nfn f() {}\n");
}

test "a code span or a parenthetical that runs to the end of a line is prose" {
    const span = "/// This may panic when `at > haystack.len()`. Note that `at ==\n" ++
        "/// haystack.len()` is legal and guaranteed not to panic.\nfn f() {}\n";

    const parenthetical = "/// They get popped after an inductive (i.e., recursive)\n" ++
        "/// step is complete.\nfn f() {}\n";

    const call = "/// Matches the C declaration:\n/// int foo(int bar)\nfn f() {}\n";

    try testing.expect_quiet(@This(), .rust, span);
    try testing.expect_quiet(@This(), .rust, parenthetical);
    try testing.expect_quiet(@This(), .rust, call);
}

test "a zig comment that opens with the letters zig is prose" {
    const zigzag = "// zigzag patterns need no stop\nconst a = 1;\n";
    const command = "// zig builds this file without a stop\nconst a = 1;\n";
    const capital = "// Zig builds this file without a stop\nconst a = 1;\n";

    try testing.expect_findings(@This(), .zig, zigzag, &.{ message_capital, message_stop });
    try testing.expect_findings(@This(), .zig, command, &.{ message_capital, message_stop });
    try testing.expect_findings(@This(), .zig, capital, &.{message_stop});
    try testing.expect_quiet(@This(), .zig, "// zig fmt: off\nconst a = 1;\n");
}

test "a python tool directive is not prose" {
    const sources = [_][]const u8{
        "# pragma: no cover\nvalue = 1\n",
        "# pytype: disable=attribute-error\nvalue = 1\n",
        "# yapf: disable\nvalue = 1\n",
        "# flake8: noqa\nvalue = 1\n",
        "# autopep8: off\nvalue = 1\n",
        "# pyre-strict\nvalue = 1\n",
        "# pyrefly: ignore[bad-return]\nvalue = 1\n",
        "# ty: ignore[invalid-argument-type]\nvalue = 1\n",
    };

    const prose = "# pragmatic note without a stop\nvalue = 1\n";

    for (sources) |source| try testing.expect_quiet(@This(), .python, source);

    try testing.expect_findings(@This(), .python, prose, &.{ message_capital, message_stop });
}

test "a comment and a doc comment do not join into one sentence" {
    const plain = "// Plain note without a stop\n/// documents the constant.\nconst x = 1;\n";
    const apart = "// Plain note without a stop\n\n/// documents the constant.\nconst x = 1;\n";
    const container = "//! Container note without a stop\n/// documents the constant.\n" ++
        "const x = 1;\n";

    const attribute = "# Plain note without a stop\n#: documents the attribute.\nvalue = 1\n";
    const expected = [_][]const u8{ message_stop, message_capital };

    try testing.expect_findings(@This(), .zig, apart, &expected);
    try testing.expect_findings(@This(), .zig, plain, &expected);
    try testing.expect_findings(@This(), .zig, container, &expected);
    try testing.expect_findings(@This(), .rust, plain, &expected);
    try testing.expect_findings(@This(), .python, attribute, &expected);
}

test "a sentence opening inside a line is not checked for its capital" {
    const inside = "// Sentence one. sentence two lower.\nconst a = 1;\n";
    const opening = "// sentence two lower.\nconst a = 1;\n";

    try testing.expect_quiet(@This(), .zig, inside);
    try testing.expect_findings(@This(), .zig, opening, &.{message_capital});
}

test "a markdown link to a url leaves its line checked" {
    const linked = "// see the [docs](https://example.com) for the format\nconst b = 2;\n";
    const plain = "// see the docs for the format\nconst b = 2;\n";

    try testing.expect_findings(@This(), .zig, linked, &.{ message_capital, message_stop });
    try testing.expect_findings(@This(), .zig, plain, &.{ message_capital, message_stop });
}

test "a line ending in a parenthetical, a code link, or an open code span is checked" {
    const parenthetical = "// parse the seed (32 bytes)\nconst b = 2;\n";
    const link = "/// See [`TriangleList`]\nfn f() {}\n";
    const span = "// note that `at ==\nconst b = 2;\n";

    try testing.expect_findings(@This(), .zig, parenthetical, &.{ message_capital, message_stop });
    try testing.expect_findings(@This(), .rust, link, &.{message_stop});
    try testing.expect_findings(@This(), .zig, span, &.{ message_capital, message_stop });

    try testing.expect_fixed(
        @This(),
        .zig,
        &.{ .expected = "// Parse the seed (32 bytes).\nconst b = 2;\n", .source = parenthetical },
        .safe,
    );
}

test "a directive prefix ends where its word ends" {
    const globally = "// globally unique names need no stop\nconst a = 1;\n";
    const globals = "/* globals baz */\nvar bar = baz;\n";
    const exported = "/* exported foo, bar */\nvar foo = 1;\n";
    const clippy = "// clippyish heuristics need no stop\nfn f() {}\n";
    const nolint = "package main\n\n// nolintable code needs no stop\nfunc f() {}\n";
    const reported = &.{ message_capital, message_stop };

    try testing.expect_findings(@This(), .javascript, globally, reported);
    try testing.expect_quiet(@This(), .javascript, globals);
    try testing.expect_quiet(@This(), .javascript, exported);
    try testing.expect_findings(@This(), .rust, clippy, reported);
    try testing.expect_findings(@This(), .go, nolint, reported);
}

test "a go directive that touches its marker is not prose" {
    const exported = "package main\n\nimport \"C\"\n\n//export Answer\nfunc Answer() int {\n" ++
        "\treturn 42\n}\n";

    const line = "package main\n\n//line answer.go:10\nfunc f() {}\n";
    const external = "package main\n\n//extern puts\nfunc puts() {}\n";
    const binding = "package main\n\n//cgo:type Small C.SmallStruct\nfunc f() {}\n";
    const spaced = "package main\n\n// line up the columns\nfunc f() {}\n";

    try testing.expect_quiet(@This(), .go, exported);
    try testing.expect_quiet(@This(), .go, line);
    try testing.expect_quiet(@This(), .go, external);
    try testing.expect_quiet(@This(), .go, binding);
    try testing.expect_findings(@This(), .go, spaced, &.{ message_capital, message_stop });
}

test "commented out python code is not prose" {
    const code = [_][]const u8{
        "# def load(path: str) -> str:\nvalue = 1\n",
        "# async def fetch(url: str) -> bytes:\nvalue = 1\n",
        "# class Order(Model):\nvalue = 1\n",
        "# import json\nvalue = 1\n",
        "# from app import storage\nvalue = 1\n",
        "# from . import utils as u\nvalue = 1\n",
        "# count = 1\nvalue = 1\n",
        "# count: int = 1\nvalue = 1\n",
        "# self.items[0] += 1\nvalue = 1\n",
        "# a, b = 1, 2\nvalue = 1\n",
        "# assert count > 0\nvalue = 1\n",
        "# return count\nvalue = 1\n",
        "# raise ValueError(\"bad\")\nvalue = 1\n",
        "# del items[0]\nvalue = 1\n",
        "# for item in items:\nvalue = 1\n",
        "# if count > 0:\nvalue = 1\n",
        "# with open(path) as handle:\nvalue = 1\n",
        "# @dataclass\nvalue = 1\n",
        "# pass\nvalue = 1\n",
        "# foo(a).bar\nvalue = 1\n",
        "# count = 1  # old\nvalue = 1\n",
    };

    const prose = [_][]const u8{
        "# if the flag is set\nvalue = 1\n",
        "# for each item in the cache\nvalue = 1\n",
        "# return the cached count\nvalue = 1\n",
        "# assert that x is positive\nvalue = 1\n",
        "# pass the buffer directly\nvalue = 1\n",
        "# import rules apply here\nvalue = 1\n",
        "# from the upstream spec\nvalue = 1\n",
        "# note that a = 1\nvalue = 1\n",
    };

    for (code) |source| try testing.expect_quiet(@This(), .python, source);

    for (prose) |source| {
        try testing.expect_findings(@This(), .python, source, &.{ message_capital, message_stop });
    }
}

test "a wrapped sentence does not split on semicolon, call, parenthetical, abbreviation, or url" {
    const semicolon = "# The queue keeps every message until it is\n" ++
        "# acknowledged by the reader;\n" ++
        "# a second read returns the same message.\nvalue = 1\n";

    const leading_semicolon = "# The queue keeps every message until it is read;\n" ++
        "# a second read returns the same message.\nvalue = 1\n";

    const call = "# The reader waits until the writer calls flush()\n" ++
        "# before reading the next frame.\nvalue = 1\n";

    const wrapped_parens = "# The queue keeps every item (until the consumer\n" ++
        "# acknowledges it)\n# before removing it from disk.\nvalue = 1\n";

    const abbreviations = "# Check the fields, e.g.\n# name and count.\n" ++
        "# Keep the order, i.e.\n# ascending by key.\n" ++
        "# Compare read vs.\n# write throughput.\nvalue = 1\n";

    const url_line = "# Read the wire format at https://example.com/spec\n" ++
        "# before changing the header.\nvalue = 1\n";

    const real_split = "# Check the pie.\n# lower case next sentence.\nvalue = 1\n";

    try testing.expect_quiet(@This(), .python, semicolon);
    try testing.expect_quiet(@This(), .python, leading_semicolon);
    try testing.expect_quiet(@This(), .python, call);
    try testing.expect_quiet(@This(), .python, wrapped_parens);
    try testing.expect_quiet(@This(), .python, abbreviations);
    try testing.expect_quiet(@This(), .python, url_line);
    try testing.expect_findings(@This(), .python, real_split, &.{message_capital});
}

test "an aligned continuation under a label continues its sentence" {
    const wrapped = "# TODO: Drop the second cursor once the reader keeps\n" ++
        "#       its own position.\nvalue = 1\n";

    const paren_label = "# NOTE(alice): Drop the second cursor once the reader keeps\n" ++
        "#              its own position.\nvalue = 1\n";

    const unstopped = "# TODO: Drop the second cursor once the reader keeps\n" ++
        "#       its own position\nvalue = 1\n";

    const zig_todo = "// TODO: Drop the second cursor once the reader keeps\n" ++
        "//       its own position.\nconst a = 1;\n";

    const code_below = "# TODO: Drop the second cursor.\n" ++
        "#           x = 1\nvalue = 1\n";

    try testing.expect_quiet(@This(), .python, wrapped);
    try testing.expect_quiet(@This(), .python, paren_label);
    try testing.expect_quiet(@This(), .zig, zig_todo);
    try testing.expect_quiet(@This(), .python, code_below);
    try testing.expect_anchors(@This(), .python, unstopped, &.{.{ 2, 25 }});
}

test "a python script metadata block is skipped as a whole" {
    const metadata = "# /// script\n" ++
        "# requires-python = \">=3.13\"\n" ++
        "# dependencies = [\n" ++
        "#     \"httpx\",\n" ++
        "# ]\n" ++
        "# [tool.uv]\n" ++
        "# prerelease = \"allow\"\n" ++
        "# ///\n" ++
        "import httpx\n";

    const after = metadata ++ "# lower case prose after metadata\nvalue = 1\n";

    const unclosed = "# /// script\n# requires-python = \">=3.13\"\nimport os\n" ++
        "# lower case prose\nvalue = 1\n";

    try testing.expect_quiet(@This(), .python, metadata);
    try testing.expect_findings(@This(), .python, after, &.{ message_capital, message_stop });
    try testing.expect_findings(
        @This(),
        .python,
        unclosed,
        &.{ message_capital, message_stop, message_capital, message_stop },
    );
}

test "TIGER-1733 only a closed script metadata block at column zero is skipped" {
    const indented = "def run():\n    # /// script\n    # this line is prose without a stop\n" ++
        "    # ///\n    return 1\n";
    const unclosed = "# /// script\n# dependencies = [\"rich\"]\n\n" ++
        "# this line is prose\nimport rich\n";

    const spaced = "# ///  script\n# this line is prose\n# ///\nimport rich\n";
    const empty = "# /// script\n# ///\n# this line is prose\nimport rich\n";
    const inner = "# /// script\n# lower one\n# ///\n# lower two\n# ///\nimport rich\n";

    for ([_][]const u8{ indented, unclosed, spaced, empty }) |source| {
        try testing.expect_findings(
            @This(),
            .python,
            source,
            &.{ message_capital, message_stop },
        );
    }

    try testing.expect_quiet(@This(), .python, inner);
}

test "TIGER-377 commented-out python on one line is code" {
    for ([_][]const u8{
        "if x: return y",
        "for item in items: print(item)",
        "while count: count -= 1",
        "with open(path) as handle: handle.read()",
        "try: import json",
        "except ValueError: pass",
        "else: return x",
        "def load(path: str) -> str: return path",
        "class Order: pass",
        "async for row in rows: work(row)",
        "if (lambda x: x)(y): return y",
        "if first: count = 1; return count",
        "type Alias = int",
        "type Pair[T] = tuple[T, T]",
        "lambda x: x + 1",
        "x = 1; y = 2",
        "import pdb; pdb.set_trace()",
    }) |code| {
        try expect_comment_quiet(code);
    }

    for ([_][]const u8{
        "if the flag is set: the reader waits",
        "for each item: read it once",
        "with care: the reader waits",
        "try: again later",
        "else: nothing happens",
        "type of the value = its class",
        "lambda functions: they capture names",
        "first half; second half",
        "return the value; then stop",
    }) |prose| {
        var buffer: [256]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buffer);

        try writer.print("# {s}\nvalue = 1\n", .{prose});

        const source = writer.buffered();

        try testing.expect_findings(
            @This(),
            .python,
            source,
            &.{ message_capital, message_stop },
        );
    }
}

test "a full stop is not appended to a comment that ends in a comma or a semicolon" {
    const source = "# The first part of it,\nvalue = 1\n# The second part of it;\nother = 2\n" ++
        "# The whole of it\nthird = 3\n";

    const fixed = "# The first part of it,\nvalue = 1\n# The second part of it;\nother = 2\n" ++
        "# The whole of it.\nthird = 3\n";

    try testing.expect_findings(
        @This(),
        .python,
        source,
        &.{ message_stop, message_stop, message_stop },
    );

    try testing.expect_fixed(
        @This(),
        .python,
        &.{ .expected = fixed, .source = source },
        .safe,
    );
}

test "TIGER-730 a lone name and its comma continue the text of a definition" {
    const source = "# name: [string of chars for which it is defined,\n" ++
        "#        string of characters using the interface,\n#        identity,\n" ++
        "#        docstring,\n#        output specification (optional)\n#        ]\nvalue = 1\n";

    const indented = "# The reader keeps the first,\n# second,\n#       third,\n" ++
        "# and the last one.\nvalue = 1\n";

    try testing.expect_anchors(@This(), .python, source, &.{ .{ 1, 3 }, .{ 5, 41 } });
    try testing.expect_findings(@This(), .python, indented, &.{ message_stop, message_capital });
}

test "TIGER-730 a lone name and its comma continue a sentence only where one follows" {
    try testing.expect_findings(
        @This(),
        .python,
        "names = [\n    first,\n    # this entry stays disabled until the reader is fixed\n" ++
            "    # second,\n]\n",
        &.{ message_capital, message_stop },
    );

    try testing.expect_findings(
        @This(),
        .zig,
        "const Register = enum {\n    a,\n    // This register is read only through the API\n" ++
            "    // fcsr,\n    b,\n};\n",
        &.{message_stop},
    );

    try testing.expect_quiet(
        @This(),
        .python,
        "# The list is sorted by the first column and then by the\n# second,\n" ++
            "# so the order is stable.\nvalue = 1\n",
    );

    try testing.expect_quiet(
        @This(),
        .python,
        "# The entry holds the signature,\n# identity,\n# docstring,\n" ++
            "# and the output specification.\nvalue = 1\n",
    );

    try testing.expect_quiet(
        @This(),
        .python,
        "# The builders raise mixed types for\n" ++
            "# values (e.g. store.lib.ArrowInvalid, decimal.InvalidOperation);\n" ++
            "# any failure means the type cannot hold them.\nvalue = 1\n",
    );

    try testing.expect_findings(
        @This(),
        .python,
        "names = [\n    # Both stay disabled for now\n    # second,\n    # third,\n]\n",
        &.{message_stop},
    );
}

fn expect_comment_quiet(code: []const u8) !void {
    assert(code.len > 0);
    assert(code.len < 200);

    var buffer: [256]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);

    try writer.print("# {s}\nvalue = 1\n", .{code});

    const source = writer.buffered();

    try testing.expect_quiet(@This(), .python, source);
}

test "a sentence opening with a file identifier keeps its case" {
    const zig_camel = "// queueDrain empties the queue and keeps its cursor.\n" ++
        "fn queueDrain() void {}\n";

    const zig_snake = "// size_disk relies on information that was stored on disk.\n" ++
        "const Header = struct { size_disk: u64 };\n";

    const python_call = "# queue_drain() empties the queue.\ndef queue_drain():\n    pass\n";
    const missing_stop = "// queueDrain empties the queue\nfn queueDrain() void {}\n";
    const absent = "// queue_drain empties the queue.\nfn other() void {}\n";
    const plain_word = "// value is kept across calls.\nconst value: u32 = 1;\n";

    try testing.expect_quiet(@This(), .zig, zig_camel);
    try testing.expect_quiet(@This(), .zig, zig_snake);
    try testing.expect_quiet(@This(), .python, python_call);
    try testing.expect_findings(@This(), .zig, missing_stop, &.{message_stop});
    try testing.expect_findings(@This(), .zig, absent, &.{message_capital});
    try testing.expect_findings(@This(), .zig, plain_word, &.{message_capital});
}

test "a ruler of hash characters is not prose" {
    const ruler = "##########\n# Section.\n##########\nvalue = 1\n";
    const dashes = "#---------\n#=========\nvalue = 1\n";
    const missing_space = "#no space here.\nvalue = 1\n";

    try testing.expect_quiet(@This(), .python, ruler);
    try testing.expect_quiet(@This(), .python, dashes);
    try testing.expect_findings(@This(), .python, missing_space, &.{
        message_space,
        message_capital,
    });
}

test "spdx tags, coding equals, and editor language markers are directives" {
    const python = "# coding=latin1\n# SPDX-License-Identifier: MIT\n" ++
        "# language=json\nvalue = \"{}\"\n";

    const zig = "// SPDX-License-Identifier: Apache-2.0\n// language=sql\nconst a = 1;\n";
    const prose = "# coding standards apply here\n# language features matter\nvalue = 1\n";

    try testing.expect_quiet(@This(), .python, python);
    try testing.expect_quiet(@This(), .zig, zig);
    try expect_count(.python, prose, 2);
}

test "a commented out python or zig element ending in a comma is not prose" {
    const python_code = [_][]const u8{
        "INSTALLED_APPS = [\n    \"django.contrib.admin\",\n    # \"django.contrib.sites\",\n]\n",
        "ITEMS = {\n    \"a\": 1,\n    # \"b\": 2,\n}\n",
        "PAIRS = [\n    # (\"b\", 2),\n    # [\"b\", 2],\n    # {\"a\": 1},\n]\n",
        "NAMES = [\n    first,\n    # second,\n    # obj.attr,\n    # 123,\n]\n",
        "ROUTES = [\n    # path(\"b/\", second),\n    # second=2,\n]\n",
    };

    const python_prose = "# When a request fails,\n# retry it once.\nvalue = 1\n";
    const python_word_lead = "# However,\n# the caller owns the buffer.\nvalue = 1\n";
    const python_mid_word = "# The queue keeps\n# entries,\n# and drops old ones.\nvalue = 1\n";
    const python_unclosed = "# When a request fails,\nvalue = 1\n";

    const zig_code = [_][]const u8{
        "const config = Config{\n    // .simd = false,\n    // .{ .x = 1 },\n};\n",
        "const flags = .{\n    // .flag,\n    // \"entry\",\n    // value,\n};\n",
        "const Mode = enum {\n    // triangle_fan = c.GL_TRIANGLE_FAN,\n};\n",
    };

    const zig_prose = "// When the queue is full,\n// drop the oldest item.\nconst a = 1;\n";
    const zig_word_lead = "// However,\n// the caller owns the buffer.\nconst a = 1;\n";
    const zig_unclosed = "// When the queue is full,\nconst a = 1;\n";

    for (python_code) |source| try testing.expect_quiet(@This(), .python, source);

    try testing.expect_quiet(@This(), .python, python_prose);
    try testing.expect_quiet(@This(), .python, python_word_lead);
    try testing.expect_quiet(@This(), .python, python_mid_word);
    try testing.expect_findings(@This(), .python, python_unclosed, &.{message_stop});

    for (zig_code) |source| try testing.expect_quiet(@This(), .zig, source);

    try testing.expect_quiet(@This(), .zig, zig_prose);
    try testing.expect_quiet(@This(), .zig, zig_word_lead);
    try testing.expect_findings(@This(), .zig, zig_unclosed, &.{message_stop});
    try testing.expect_findings(
        @This(),
        .zig,
        "// Any glyph at 12pt @ 96 DPI is a bitmap\nconst a = 1;\n",
        &.{message_stop},
    );
}

test "python pep 263 encoding declarations on line 1 or 2 are skipped" {
    const quiet = [_][]const u8{
        "# encoding: utf-8\nvalue = 1\n",
        "#encoding: utf-8\nvalue = 1\n",
        "# vim: set fileencoding=utf-8 :\nvalue = 1\n",
        "# This Python file uses the following encoding: utf-8\nvalue = 1\n",
        "#!/usr/bin/env python3\n# encoding: utf-8\nvalue = 1\n",
        "#!/usr/bin/env python3\n# vim: set fileencoding=utf-8 :\nvalue = 1\n",
        "#!/usr/bin/env python3\n" ++
            "# This Python file uses the following encoding: utf-8\nvalue = 1\n",
        "\n# encoding: utf-8\nvalue = 1\n",
        "\n# vim: set fileencoding=utf-8 :\nvalue = 1\n",
        "\n# This Python file uses the following encoding: utf-8\nvalue = 1\n",
    };

    for (quiet) |source| try testing.expect_quiet(@This(), .python, source);

    const late_sentence = "# First sentence.\n# Second sentence.\n" ++
        "# This Python file uses the following encoding: utf-8\nvalue = 1\n";

    const late_encoding = "value = 1\n# encoding: utf-8\nother = 2\n";

    const followed_by_prose = "# This Python file uses the following encoding: utf-8\n" ++
        "# lower case prose\nvalue = 1\n";

    try testing.expect_findings(@This(), .python, late_sentence, &.{message_stop});

    try testing.expect_findings(
        @This(),
        .python,
        late_encoding,
        &.{ message_capital, message_stop },
    );

    try testing.expect_findings(
        @This(),
        .python,
        followed_by_prose,
        &.{ message_capital, message_stop },
    );
}

test "python embedded noqa directive skips the full stop and leaves the directive intact" {
    const with_noqa = "# The reader waits for the writer  # noqa: E501\nvalue = 1\n";
    const with_stop = "# The reader waits for the writer.  # noqa: E501\nvalue = 1\n";
    const with_upper = "# The reader waits for the writer  # NOQA: E501\nvalue = 1\n";
    const with_flake8 = "# The reader waits for the writer  # flake8: noqa\nvalue = 1\n";
    const lower_noqa = "# the reader waits for the writer  # noqa: E501\nvalue = 1\n";
    const lower_fixed = "# The reader waits for the writer  # noqa: E501\nvalue = 1\n";
    const followed_run = "# The reader waits.  # noqa: E501\n# next sentence.\nvalue = 1\n";

    try testing.expect_quiet(@This(), .python, with_noqa);
    try testing.expect_quiet(@This(), .python, with_stop);
    try testing.expect_quiet(@This(), .python, with_upper);
    try testing.expect_quiet(@This(), .python, with_flake8);

    try testing.expect_fixed(
        @This(),
        .python,
        &.{ .expected = lower_fixed, .source = lower_noqa },
        .safe,
    );

    try testing.expect_findings(@This(), .python, followed_run, &.{message_capital});
}

test "python self assertion methods count as identifiers in the file" {
    const equal_case = "def test_one(self):\n    # assertEqual triggers resolution.\n" ++
        "    self.assertEqual(1, 1)\n";

    const true_case = "def test_two(self, flag):\n    # assertTrue checks truth.\n" ++
        "    self.assertTrue(flag)\n";

    const custom_case = "def test_three(self):\n    # assertFoo runs.\n" ++
        "    self.assertFoo()\n";

    const warns_case = "def test_four(self):\n    # assertWarnsMessage is not async.\n" ++
        "    self.assertWarnsMessage(Warning, \"x\")\n";

    try testing.expect_quiet(@This(), .python, equal_case);
    try testing.expect_quiet(@This(), .python, true_case);
    try testing.expect_quiet(@This(), .python, custom_case);
    try testing.expect_quiet(@This(), .python, warns_case);
}

test "sentence-opening file identifiers with spaced call arguments keep their case" {
    const compute_case = "def compute(a, b):\n    return a + b\n\n" ++
        "# compute(a, b) returns the sum.\nvalue = compute(1, 2)\n";

    const log_case = "def log10(value):\n    return value\n\n" ++
        "# log10(negative or infinity) raises an error here.\nvalue = log10(1)\n";

    const nested_case = "def compute(a, b):\n    return a + b\n\n" ++
        "# compute(f(a), b) returns the sum.\nvalue = compute(1, 2)\n";

    const absent_case = "def other(value):\n    return value\n\n" ++
        "# compute(a, b) returns the sum.\nvalue = other(1)\n";

    try testing.expect_quiet(@This(), .python, compute_case);
    try testing.expect_quiet(@This(), .python, log_case);
    try testing.expect_quiet(@This(), .python, nested_case);
    try testing.expect_findings(@This(), .python, absent_case, &.{message_capital});
}

test "unicode lowercase comment openings report without an ascii fix" {
    const german = "# \xc3\xbcber alles wird hier gesprochen.\nvalue = 1\n";
    const french = "# \xc3\xa9lan vital drives the loop.\nvalue = 1\n";
    const both = "# \xc3\xbcber\nvalue = 1\n";
    const greek = "# \xce\xb1\xce\xb2\nvalue = 1\n";
    const capitalized = "# \xc3\x9cber alles wird hier gesprochen.\nvalue = 1\n";
    const greek_cap = "# \xce\x91\xce\xb2.\nvalue = 1\n";

    try testing.expect_findings(@This(), .python, german, &.{message_capital});
    try testing.expect_findings(@This(), .python, french, &.{message_capital});
    try testing.expect_findings(@This(), .python, both, &.{ message_capital, message_stop });
    try testing.expect_findings(@This(), .python, greek, &.{ message_capital, message_stop });
    try testing.expect_quiet(@This(), .python, capitalized);
    try testing.expect_quiet(@This(), .python, greek_cap);

    try testing.expect_fixed(
        @This(),
        .python,
        &.{ .expected = german, .source = german },
        .safe,
    );
}

test "javascript and typescript tool directives and triple-slash references stay quiet" {
    const directives_source = "/// <reference types=\"node\" />\n" ++
        "///<reference path=\"./other.d.ts\" />\n" ++
        "/// <amd-module name=\"pkg\" />\n" ++
        "// @ts-check\n" ++
        "// @ts-expect-error the value is checked at runtime\n" ++
        "// @ts-ignore the overload differs\n" ++
        "// @ts-nocheck\n" ++
        "    /// @ts-ignore\n" ++
        "    /// @ts-expect-error the overload differs\n" ++
        "///@ts-ignore\n" ++
        "/// @ts-nocheck\n" ++
        "/// @ts-check\n" ++
        "// @flow\n" ++
        "// @flow strict\n" ++
        "// @noflow\n" ++
        "// @vitest-environment jsdom\n" ++
        "// @jest-environment node\n" ++
        "// @jsx createElement\n" ++
        "// @jsxImportSource preact\n" ++
        "// @jsxRuntime automatic\n" ++
        "// @jsx-runtime classic\n" ++
        "// @refresh reset\n" ++
        "// @license MIT\n" ++
        "//#region Helpers\n" ++
        "// #region Helpers\n" ++
        "// #endregion\n" ++
        "//#endregion\n" ++
        "/* istanbul ignore next */\n" ++
        "/* c8 ignore next 4 */\n" ++
        "/* v8 ignore start */\n" ++
        "// oxlint-disable-next-line no-unused-vars\n" ++
        "// deno-lint-ignore no-explicit-any\n" ++
        "// dprint-ignore\n" ++
        "// stylelint-disable-next-line\n" ++
        "// jscs:disable\n" ++
        "// noinspection JSUnusedLocalSymbols\n" ++
        "//# sourceMappingURL=index.js.map\n" ++
        "/* webpackChunkName: \"main\" */\n" ++
        "export const value = 1;\n";

    try testing.expect_quiet(@This(), .typescript, directives_source);
    try testing.expect_quiet(@This(), .javascript, directives_source);

    try expect_count(.javascript, "// v8 optimizes this loop\nexport const x = 1;\n", 2);
}

test "one-line javascript doc and banner block comments stay quiet while plain blocks report" {
    const doc_and_banner = "/** Copied from SourceCode constructor */\n" ++
        "/*! Copyright the authors */\nexport const x = 1;\n";

    const plain_block = "/* the width */\nexport const x = 1;\n";

    try testing.expect_quiet(@This(), .javascript, doc_and_banner);
    try expect_count(.javascript, plain_block, 2);
}

test "a one-word line whose only colon is its last byte stays prose" {
    const wrapped = "// We must validate the hash chain as far as possible, since the op may " ++
        "disclose a\n// fork:\nif (op > 0) {}\n";

    const dangling = "// We must validate the hash chain, since it may disclose a\n// fork:\n\n" ++
        "if (op > 0) {}\n";

    const standalone = "// fork:\nif (op > 0) {}\n";
    const standalone_fixed = "// Fork:\nif (op > 0) {}\n";

    try testing.expect_quiet(@This(), .zig, wrapped);
    try testing.expect_fixed(
        @This(),
        .zig,
        &.{ .expected = wrapped, .source = wrapped },
        .safe,
    );
    try testing.expect_findings(@This(), .zig, dangling, &.{message_colon});
    try testing.expect_findings(@This(), .zig, standalone, &.{message_capital});
    try testing.expect_fixed(
        @This(),
        .zig,
        &.{ .expected = standalone_fixed, .source = standalone },
        .safe,
    );
    try testing.expect_quiet(@This(), .zig, standalone_fixed);
    try testing.expect_quiet(@This(), .rust, "// noqa:E501\nfn f() {}\n");
}

test "a sentence opening with a dotted file identifier keeps its case" {
    const go_source = "package main\n\nimport (\n\t\"bytes\"\n\t\"math/big\"\n\t\"os\"\n)\n\n" ++
        "func f(value *bytes.Buffer) {\n" ++
        "\t// value.Bytes() returns the bytes.\n" ++
        "\t// big.Int bytes are big-endian so they are swapped here.\n" ++
        "\t// os.Getpid returns the process id.\n" ++
        "\t_ = value\n\t_ = os.Getpid()\n}\n";

    const py_source = "import os\n\nclass Counter:\n    def run(self):\n" ++
        "        # os.path joins the parts.\n" ++
        "        # self.count holds the total.\n" ++
        "        return os.path\n";

    const zig_source = "const std = @import(\"std\");\n\n" ++
        "// std.mem.copyForwards moves the bytes.\nconst x = std;\n";

    const rust_self = "struct Counter { count: u32 }\nimpl Counter {\n    fn run(&self) {\n" ++
        "        // self.count holds the total.\n    }\n}\n";

    const absent = "const x = 1;\n// other.field holds the total.\n";
    const abbrev = "const e = 1;\n// e.g. the count is zero.\n";
    const missing_stop = "import os\n# os.path joins the parts\n";

    try testing.expect_quiet(@This(), .go, go_source);
    try testing.expect_quiet(@This(), .python, py_source);
    try testing.expect_quiet(@This(), .zig, zig_source);
    try testing.expect_quiet(@This(), .rust, rust_self);
    try testing.expect_findings(@This(), .zig, absent, &.{message_capital});
    try testing.expect_findings(@This(), .zig, abbrev, &.{message_capital});
    try testing.expect_findings(@This(), .python, missing_stop, &.{message_stop});
}

test "go example output comments and zig compiler test manifests stay quiet" {
    const go_example = "package main\n\nimport \"fmt\"\n\n" ++
        "func Example_multi() {\n" ++
        "\tfmt.Println(\"first line\")\n" ++
        "\tfmt.Println(\"second line\")\n" ++
        "\t// Output: first line\n" ++
        "\t// second line\n" ++
        "}\n\n" ++
        "func ExampleUnordered() {\n" ++
        "\tfmt.Println(\"a\")\n" ++
        "\t// Unordered output:\n" ++
        "\t// a\n" ++
        "\t//\n" ++
        "\t// b\n" ++
        "}\n";

    const go_before = "package main\n\nimport \"fmt\"\n\n" ++
        "func Example_before() {\n" ++
        "\t// print the greeting\n" ++
        "\tfmt.Println(\"hello\")\n" ++
        "\t// Output:\n" ++
        "\t// hello\n" ++
        "}\n";

    const go_non_example = "package main\n\nfunc helper() {\n" ++
        "\t// Output: first line\n" ++
        "\t// second line\n" ++
        "}\n";

    const zig_error_case = "const resource = @embedFile(\"\");\n\n" ++
        "export fn entry() usize {\n" ++
        "    return @sizeOf(@TypeOf(resource));\n" ++
        "}\n\n" ++
        "// error\n" ++
        "//\n" ++
        "// :1:29: error: file path name cannot be empty\n";

    const zig_run_case = "pub fn main() void {}\n\n" ++
        "// run\n" ++
        "// target=x86_64-linux\n" ++
        "//\n" ++
        "// aaaaaaaa\n" ++
        "// deadbeef\n";

    const zig_non_manifest = "// error\nconst a = 1;\n";

    try testing.expect_quiet(@This(), .go, go_example);
    try testing.expect_fixed(
        @This(),
        .go,
        &.{ .expected = go_example, .source = go_example },
        .safe,
    );
    try testing.expect_findings(@This(), .go, go_before, &.{ message_capital, message_stop });
    try testing.expect_findings(@This(), .go, go_non_example, &.{message_stop});
    try testing.expect_quiet(@This(), .zig, zig_error_case);
    try testing.expect_fixed(
        @This(),
        .zig,
        &.{ .expected = zig_error_case, .source = zig_error_case },
        .safe,
    );
    try testing.expect_quiet(@This(), .zig, zig_run_case);
    try testing.expect_findings(@This(), .zig, zig_non_manifest, &.{
        message_capital,
        message_stop,
    });
}

test "javascript node coverage, flow, and preserve directives stay quiet" {
    const directives_source = "/* node:coverage disable */\n" ++
        "export const a = 1;\n" ++
        "/* node:coverage enable */\n" ++
        "/* node:coverage ignore next */\n" ++
        "export const b = 2;\n" ++
        "// $FlowFixMe\n" ++
        "// $FlowExpectedError[incompatible-type]\n" ++
        "// $FlowIgnore\n" ++
        "// $FlowIssue\n" ++
        "// @preserve\n" ++
        "/* @preserve Copyright the authors */\n" ++
        "export const c = 3;\n";

    const preserve_prose = "// @preserved values need no stop\nexport const x = 1;\n";
    const coverage_prose = "// node:coveragefoo needs no stop\nexport const x = 1;\n";

    try testing.expect_quiet(@This(), .javascript, directives_source);
    try testing.expect_quiet(@This(), .typescript, directives_source);
    try testing.expect_fixed(
        @This(),
        .javascript,
        &.{ .expected = directives_source, .source = directives_source },
        .safe,
    );
    try testing.expect_findings(@This(), .javascript, preserve_prose, &.{message_stop});
    try testing.expect_findings(
        @This(),
        .javascript,
        coverage_prose,
        &.{ message_capital, message_stop },
    );
}

test "leading license headers stay quiet and empty lines bridge to indented bare urls" {
    const apache = "// Copyright 2013-2023 The Cobra Authors\n" ++
        "//\n" ++
        "// Licensed under the Apache License, Version 2.0 (the \"License\");\n" ++
        "// you may not use this file except in compliance with the License.\n" ++
        "// You may obtain a copy of the License at\n" ++
        "//\n" ++
        "//      http://www.apache.org/licenses/LICENSE-2.0\n" ++
        "//\n" ++
        "// Unless required by applicable law or agreed to in writing, software\n" ++
        "// distributed under the License is distributed on an \"AS IS\" BASIS,\n" ++
        "// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.\n" ++
        "// See the License for the specific language governing permissions and\n" ++
        "// limitations under the License.\n\n" ++
        "package cobra\n";

    const after_license = apache ++ "\n// lower case note after license\nfunc f() {}\n";

    const bridged_url = "fn f() {\n" ++
        "    // You may obtain a copy of the specification at\n" ++
        "    //\n" ++
        "    //      https://example.com/spec\n" ++
        "    //\n" ++
        "    // Keep the wire format stable.\n" ++
        "}\n";

    const unbridged_paragraph = "fn f() {\n" ++
        "    // First paragraph without stop\n" ++
        "    //\n" ++
        "    // Second paragraph.\n" ++
        "}\n";

    const body_copyright = "fn f() {\n    // Copyright note without stop\n}\n";

    try testing.expect_quiet(@This(), .go, apache);
    try testing.expect_fixed(@This(), .go, &.{ .expected = apache, .source = apache }, .safe);
    try testing.expect_findings(@This(), .go, after_license, &.{ message_capital, message_stop });
    try testing.expect_quiet(@This(), .rust, bridged_url);
    try testing.expect_findings(@This(), .rust, unbridged_paragraph, &.{message_stop});
    try testing.expect_findings(@This(), .rust, body_copyright, &.{message_stop});
}

test "a line aligned under a definition-list term continues its sentence" {
    const flag = "package p\n\n" ++
        "//   -v  turns on verbose output, which prints every file that the command\n" ++
        "//       reads.\n" ++
        "func f() {}\n";

    const braces = "package p\n\n" ++
        "//   { } delimits a set of mutually exclusive arguments. If the arguments are\n" ++
        "//       optional, they are enclosed in brackets ([ ]).\n" ++
        "func f() {}\n";

    const unstopped = "package p\n\n" ++
        "//   -v  turns on verbose output, which prints every file that the command\n" ++
        "//       reads\n" ++
        "func f() {}\n";

    try testing.expect_quiet(@This(), .go, flag);
    try testing.expect_quiet(@This(), .go, braces);
    try testing.expect_anchors(@This(), .go, unstopped, &.{.{ 4, 15 }});
    try testing.expect_fixed(@This(), .go, &.{ .expected = flag, .source = unstopped }, .safe);
}

test "code syntax inside a backtick span does not mark a prose semicolon line as code" {
    const double_colon = "// The length field of `Shared::vec` is not used by the buffer;\n" ++
        "// instead we use the length field in the value itself.\nfn f() {}\n";

    const assignment = "// When `x = 1` the loop keeps its buffer;\n" ++
        "// otherwise it flushes immediately.\nfn f() {}\n";

    const call_span = "// When `x = 1` the writer calls flush()\n" ++
        "// before closing the stream.\nfn f() {}\n";

    const real_code = "// let x = 1;\n// instead this opens in lower case.\nfn f() {}\n";

    try testing.expect_quiet(@This(), .rust, double_colon);
    try testing.expect_quiet(@This(), .rust, assignment);
    try testing.expect_quiet(@This(), .rust, call_span);
    try testing.expect_findings(@This(), .rust, real_code, &.{message_capital});
}

test "a prose line introducing a bullet list continues into the list" {
    const bulleted = "/// The latest view where\n" ++
        "/// - the replica was a primary, or\n" ++
        "/// - the replica was a backup.\n" ++
        "const view: u32 = 0;\n";

    const starred = "/// The latest view where\n" ++
        "/// * the replica was a primary, or\n" ++
        "/// * the replica was a backup.\n" ++
        "const view: u32 = 0;\n";

    const lowercase_intro = "/// the latest view where\n" ++
        "/// - the replica was a primary.\n" ++
        "const view: u32 = 0;\n";

    const lowercase_intro_fixed = "/// The latest view where\n" ++
        "/// - the replica was a primary.\n" ++
        "const view: u32 = 0;\n";

    const heading_after = "/// A note without stop\n/// # Heading\nconst view: u32 = 0;\n";

    try testing.expect_quiet(@This(), .zig, bulleted);
    try testing.expect_fixed(
        @This(),
        .zig,
        &.{ .expected = bulleted, .source = bulleted },
        .safe,
    );
    try testing.expect_quiet(@This(), .zig, starred);
    try testing.expect_findings(@This(), .zig, lowercase_intro, &.{message_capital});
    try testing.expect_fixed(
        @This(),
        .zig,
        &.{ .expected = lowercase_intro_fixed, .source = lowercase_intro },
        .safe,
    );
    try testing.expect_quiet(@This(), .zig, lowercase_intro_fixed);
    try testing.expect_findings(@This(), .zig, heading_after, &.{message_stop});
}

test "uppercase and mixed case tigerstyle directives are skipped" {
    const python = "# TIGERSTYLE-IGNORE: TS015\n" ++
        "# Tigerstyle-File-Ignore: TS031\n" ++
        "# TIGERSTYLE-DISABLE: TS001\n" ++
        "# Tigerstyle-Enable: TS001\n" ++
        "# Keep this note.  # TIGERSTYLE-IGNORE: TS015\n" ++
        "value = 1\n";

    const rust = "// TIGERSTYLE-IGNORE: TS015\n" ++
        "// TIGERSTYLE-DISABLE: TS001\n" ++
        "// Tigerstyle-Enable: TS001\n" ++
        "fn run() {}\n";

    try testing.expect_quiet(@This(), .python, python);
    try testing.expect_quiet(@This(), .rust, rust);
}

test "commented-out javascript with template literals is skipped as code" {
    const template_code =
        \\export function run(file: string): string {
        \\    // await $`pnpm tsx ${file}`;
        \\    // lines.push(`export const ${file} = z.extend(${file}, {`);
        \\    // expectTypeOf<z.infer<typeof anyFiniteNumber>>().toEqualTypeOf<`${number}`>();
        \\    // if (args.offset) opts.push(`([+-]\\d{2}:\\d{2})`);
        \\    return file;
        \\}
        \\
    ;

    const prose_backtick =
        \\export function run(file: string): string {
        \\    // When `x = 1` the loop keeps its buffer;
        \\    // otherwise it flushes immediately.
        \\    return file;
        \\}
        \\
    ;

    try testing.expect_quiet(@This(), .typescript, template_code);
    try testing.expect_quiet(@This(), .javascript, template_code);
    try testing.expect_quiet(@This(), .typescript, prose_backtick);
}

test "tables and justified list items do not open sentences as definition terms" {
    const table =
        \\/// Sequence table.
        \\///
        \\/// open          seq      seq      seq
        \\///                                 a
        \\///               a                 a         Read quorum; verify 2/4 are valid.
        \\///               a        (a)      a         Repair any broken copies of `a`.
        \\pub const x = 1;
        \\
    ;

    const justified =
        \\/// Fails when either:
        \\/// *  the caller does not match the  owner
        \\///    of  the  file, and is not privileged (Linux: does not  have
        \\///    either  the  CAP_FOWNER  or the CAP_DAC_OVERRIDE capability);
        \\///    or,
        \\/// *  the file is marked immutable (see chattr(1)).
        \\pub const x = 1;
        \\
    ;

    const headed_table =
        \\/// Sequence table.
        \\///
        \\/// Open          seq      seq      seq.
        \\///                                 a
        \\///               a                 a         Read quorum; verify 2/4 are valid.
        \\///               a        (a)      a         Repair any broken copies of `a`.
        \\pub const x = 1;
        \\
    ;

    try testing.expect_anchors(@This(), .zig, table, &.{ .{ 3, 5 }, .{ 3, 40 } });
    try testing.expect_quiet(@This(), .zig, headed_table);
    try testing.expect_quiet(@This(), .zig, justified);
}

test "a name keeps its case whatever byte follows it" {
    const python =
        \\import sys
        \\
        \\
        \\def run(max_length, needs_masking, value):
        \\    # max_length=254 keeps the address short.
        \\    # needs_masking[i] holds one flag.
        \\    # sys.argv[0] is the program.
        \\    print(sys.argv, max_length, needs_masking, value)
        \\
    ;

    const plain =
        \\def run(value):
        \\    # value=3 keeps the count short.
        \\    # value[0] holds one flag.
        \\    # absent_name=3 is not in the file.
        \\    return value
        \\
    ;

    try testing.expect_quiet(@This(), .python, python);
    try testing.expect_anchors(@This(), .python, plain, &.{ .{ 2, 7 }, .{ 3, 7 }, .{ 4, 7 } });
}

test "a hyphenated or slashed word whose only colon is last closes a sentence" {
    const source =
        \\// The op may disclose a
        \\// fork-choice:
        \\const a: u32 = 0;
        \\
        \\// The buffer supports concurrent
        \\// sending/receiving:
        \\const b: u32 = 1;
        \\
        \\// key:value:
        \\const c: u32 = 2;
        \\
        \\// path/to/file
        \\const d: u32 = 3;
        \\
        \\// path/to/file:
        \\const e: u32 = 4;
        \\
    ;

    try testing.expect_quiet(@This(), .zig, source);
}

test "a definition term of several words opens its item" {
    const source =
        \\// Flags:
        \\//
        \\//   -o, --output  writes the result to the file that the
        \\//                 caller names.
        \\//   --depth N     limits the walk to the number of levels that the
        \\//                 caller passes.
        \\//   -v            turns on verbose output, which the
        \\//                 command  reads.
        \\const a: u32 = 0;
        \\
    ;

    try testing.expect_quiet(@This(), .zig, source);
}

test "two spaces between words do not cut a sentence short" {
    const source =
        \\// NOTE: Drop the second cursor once the reader keeps
        \\//       its own  position.
        \\const a: u32 = 0;
        \\
        \\/// Steps:
        \\/// 1. This can be used for
        \\///    various things after the compilation  has finished.
        \\const b: u32 = 1;
        \\
        \\// [ ] The first box, which the reader  fills
        \\//     with the  value it read.
        \\const c: u32 = 2;
        \\
        \\// name    kind    size
        \\//         text    12
        \\// other   number  4
        \\const d: u32 = 3;
        \\
    ;

    try testing.expect_anchors(@This(), .zig, source, &.{
        .{ 14, 4 },
        .{ 14, 24 },
        .{ 16, 4 },
        .{ 16, 21 },
    });
}

test "a statement aligned under a closed label is code" {
    const source =
        \\package main
        \\
        \\func run(value int, defaultValue int) int {
        \\    // TODO: Remove the old path.
        \\    //       return value
        \\    // NOTE: The fallback stays for one release.
        \\    //       fallback := defaultValue
        \\    // NOTE: The fallback stays for one release.
        \\    //       it goes away once the reader is gone.
        \\    return defaultValue
        \\}
        \\
    ;

    const zig =
        \\// 1. Remove the old path.
        \\//    return value
        \\const one: u32 = 1;
        \\
        \\// 2. The fallback is kept.
        \\//    const fallback = default_value
        \\const two: u32 = 2;
        \\
        \\// 3. The fallback is kept.
        \\//    return the value to the caller
        \\const three: u32 = 3;
        \\
    ;

    try testing.expect_anchors(@This(), .go, source, &.{.{ 9, 14 }});
    try testing.expect_anchors(@This(), .zig, zig, &.{ .{ 10, 7 }, .{ 10, 37 } });
}

test "a code span in prose is no template literal" {
    const prose =
        \\export function run(file) {
        \\    // When the flag (`x`) is set, the loop keeps its buffer;
        \\    // otherwise it flushes immediately.
        \\    // The keys [`a`, `b`] share one buffer;
        \\    // the caller closes it later.
        \\    // The helper (`open()`) runs before the reader starts;
        \\    // the caller closes it later.
        \\    return file;
        \\}
        \\
    ;

    const code =
        \\export function run(file) {
        \\    // await $`pnpm tsx ${file}`;
        \\    // lines.push(`export const ${file}`);
        \\    // const query = sql`select ${file}`;
        \\    // throw new Error(`bad ${file}`);
        \\    // file.name = `a ${file}`;
        \\    return file;
        \\}
        \\
    ;

    try testing.expect_quiet(@This(), .javascript, prose);
    try testing.expect_quiet(@This(), .javascript, code);
}

test "a directive under a colon is not what the colon announces" {
    const reported =
        \\def build(flag):
        \\    # It runs in two steps:
        \\    # tigerstyle-enable: TS031
        \\
        \\    return flag
        \\
    ;

    const quiet =
        \\def build(flag):
        \\    # It runs in two steps:
        \\    # tigerstyle-enable: TS031
        \\    return flag
        \\
    ;

    try testing.expect_anchors(@This(), .python, reported, &.{.{ 2, 27 }});
    try testing.expect_quiet(@This(), .python, quiet);
}
