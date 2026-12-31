const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const languages = @import("../../linter.zig").languages;
const safety = @import("../safety.zig");
const scan = scylla.scan;
const stream = scylla.stream;
const conditional_attributes = @import("conditional_attributes.zig");
const testing = @import("../testing.zig");
const Binding = scylla.Front.Bindings.Binding;
const Context = @import("../context.zig");
const Frame = @import("../frame.zig");
const GoDirectives = @import("go_directives.zig");
const Language = scylla.Language;
const removals = @import("../removals.zig");
const PythonView = scylla.python.View;
const PythonKind = scylla.python.Kind;
const Rule = scylla.Rule;
const Sink = scylla.rule.Sink;
const Span = scylla.Span;
const Token = scylla.Token;
const TokenBounds = conditional_attributes.TokenBounds;
const View = scylla.View;
const ZigSemantic = scylla.zig.semantic.Semantic;

const DottedPath = struct {
    head: Token,
    tail: []const u8,
};

const SafetyCounts = struct {
    op_count: *u32,
    value_count: *u32,
};

const SafetyOp = enum(u8) {
    paren = 0,
    logical_or = 1,
    logical_and = 2,
    logical_not = 3,
};

const Suppression = struct {
    alone: bool,
    arguments: ?TokenBounds = null,
    end: ?u32,
    span: Span,
    start: u32,
    text: []const u8,
};

const WarningFilterKind = enum {
    catch_warnings,
    filterwarnings,
    pytest_filterwarnings,
    simplefilter,
};

pub const rule: Rule = .{
    .citations = &.{
        .{
            .standard = "TigerStyle",
            .text = "\"Appreciate, from day one, all compiler warnings at the compiler's " ++
                "strictest setting.\"",
        },
        .{
            .standard = "NASA",
            .text = "NASA P10 Rule 10: \"All code must be compiled, from the first day of " ++
                "development, with all compiler warnings enabled at the compiler's most " ++
                "pedantic setting. All code must compile with these setting without any " ++
                "warnings.\"",
        },
    },
    .code = "TS020",
    .default_on = true,
    .description = "A warning is fixed rather than silenced, because the next reader cannot " ++
        "tell a silenced warning from a checked one.",
    .explanation = "",
    .fix_title = "",
    .fixable = .sometimes,
    .group = .stable,
    .name = "no-warning-suppression",
    .severity = .warning,
    .summary = "Fix the underlying issue rather than silencing the warning",
    .url = "",
};

const action_keyword = "action";
const alias_depth_max: u32 = 8;
const and_word = "and";
const codeql_marker = "codeql";
const colon_space = ": ";
const comment_opener_bytes = "!#*/@";
const comptime_word = "comptime";
const disabled_word = "false";
const empty_statement = "pass";
const enabled_word = "true";
const f401_code = "F401";
const filterwarnings_word = "filterwarnings";
const ignore_word = "ignore";
const import_path_max: u32 = 256;
const inline_whitespace = " \t";
const javascript_biome_markers = [_][]const u8{
    "biome-ignore",
    "biome-ignore-all",
    "biome-ignore-start",
};

const javascript_block_disable_markers = [_][]const u8{
    "eslint-disable",
    "eslint-disable-line",
    "eslint-disable-next-line",
    "oxlint-disable",
    "oxlint-disable-line",
    "oxlint-disable-next-line",
};

const javascript_deno_markers = [_][]const u8{ "deno-lint-ignore", "deno-lint-ignore-file" };

const javascript_flow_markers = [_][]const u8{
    "$FlowExpectedError",
    "$FlowFixMe",
    "$FlowIgnore",
    "$FlowIssue",
};

const javascript_line_disable_markers = [_][]const u8{
    "eslint-disable-line",
    "eslint-disable-next-line",
    "oxlint-disable",
    "oxlint-disable-line",
    "oxlint-disable-next-line",
};

const javascript_tslint_markers = [_][]const u8{
    "tslint:disable",
    "tslint:disable-file",
    "tslint:disable-line",
    "tslint:disable-next-line",
};

const lgtm_marker = "lgtm";
const mark_word = "mark";
const mypy_config_prefix = "# mypy:";
const no_type_check_word = "no_type_check";
const odin_check_markers = [_][]const u8{ "#no_bounds_check", "#no_type_assert" };
const odin_vet_prefix = "#+vet";
const odin_vet_separators = " ,\t\r";
const or_word = "or";
const pyright_config_prefix = "pyright:";
const pyright_ignore_marker = "pyright: ignore";
const pyright_off_values = [_][]const u8{ "false", "none" };
const pyright_relaxed_modes = [_][]const u8{ "basic", "standard" };
const pyright_strict_mode = "strict";
const pytype_commands = [_][]const u8{ "enable", "features", "pragma" };
const pytype_disable_word = "disable";
const pytype_skip_word = "skip-file";
const pytype_word = "pytype";
const python_comment_opener_bytes = "# \t";

const python_extra_markers = [_][]const u8{
    "pylint: skip-file",
    "ruff: disable",
    "ruff: ignore",
};

const python_f401_markers = [_][]const u8{ "flake8: noqa", "noqa", "ruff: noqa" };
const python_mypy_disable_keys = [_][]const u8{ "disable-error-code", "disable_error_code" };

const python_mypy_false_keys = [_][]const u8{
    "check-untyped-defs",
    "check_untyped_defs",
    "no-implicit-optional",
    "no_implicit_optional",
};

const python_mypy_no_keys = [_][]const u8{
    "no-check-untyped-defs",
    "no_check_untyped_defs",
    "no-strict-equality",
    "no_strict_equality",
    "no-strict-optional",
    "no_strict_optional",
};

const python_no_type_check_paths = [_][]const u8{
    "typing.no_type_check",
    "typing_extensions.no_type_check",
};

const python_pytest_filterwarnings_path = "pytest.mark.filterwarnings";
const python_string_prefixes = "bBfFrRtTuU";
const python_warnings_catch_path = "warnings.catch_warnings";

const python_warnings_filter_paths = [_][]const u8{
    "warnings.filterwarnings",
    "warnings.simplefilter",
};

const runtime_safety_names = [_][]const u8{ "@setRuntimeSafety", "setRuntimeSafety" };
const safety_argument_tokens_max: u32 = 1_024;
const safety_eval_max: u32 = 64;
const semgrep_markers = [_][]const u8{ "nosem", "nosemgrep" };
const sonar_marker = "NOSONAR";
const suppressing_attributes = [_][]const u8{ "allow", "cfg_attr", "expect" };
const type_ignore_markers = [_][]const u8{ "type: ignore", "type:ignore" };
const warning_catch_call = "catch_warnings";
const warning_filter_calls = [_][]const u8{ "filterwarnings", "simplefilter" };
const warning_filter_tokens_max: u32 = 256;

pub fn run(context: *const Context, sink: *Sink) void {
    const comments = context.token_index.comments();
    const identifiers = context.token_index.identifiers();
    var comment_next: u32 = 0;
    var go_directives: GoDirectives = .unread;
    var identifier_next: u32 = 0;
    var reported_line: ?u32 = null;

    assert(comments.len <= context.tokens.len);
    assert(identifiers.len <= context.tokens.len);

    for (0..comments.len + identifiers.len) |_| {
        const commented = commented: {
            if (comment_next == comments.len) break :commented false;
            if (identifier_next == identifiers.len) break :commented true;

            break :commented comments[comment_next] < identifiers[identifier_next];
        };

        const index = if (commented) comments[comment_next] else identifiers[identifier_next];

        if (commented) comment_next += 1 else identifier_next += 1;

        const found = if (commented)
            comment_suppression(context, &go_directives, index)
        else
            identifier_suppression(context, index);

        const suppression = found orelse continue;
        const line = context.line_of(suppression.start);

        if (reported_line) |held| {
            assert(held <= line);

            if (held == line) continue;
        }

        reported_line = line;

        suppression_report(context, sink, &suppression);
    }

    assert(comment_next == comments.len);
    assert(identifier_next == identifiers.len);
}

fn comment_suppression(
    context: *const Context,
    go_directives: *GoDirectives,
    index: u32,
) ?Suppression {
    assert(index < context.tokens.len);

    const token = context.tokens[index];
    const text = context.text(token);

    assert(token.kind == .comment);

    const opener = comment_directive_opener(context, go_directives, index) orelse return null;

    assert(opener < text.len);

    return comment_suppression_span(context, token, opener);
}

fn comment_directive_opener(
    context: *const Context,
    go_directives: *GoDirectives,
    index: u32,
) ?u32 {
    assert(index < context.tokens.len);

    const text = context.text(context.tokens[index]);
    var earliest = universal_scanner_opener(text);

    const specific: ?u32 = switch (context.front.language) {
        .javascript, .typescript => javascript_comment_opener(context, index),
        .go => go_directives.opener_of(context, index),
        .odin => odin_vet_tag_opener(text),
        .python => python_comment_opener(context, index, text),
        else => null,
    };

    if (specific) |opener| {
        earliest = if (earliest) |held| @min(held, opener) else opener;
    }

    return earliest;
}

fn comment_suppression_span(
    context: *const Context,
    token: Token,
    match_offset: u32,
) Suppression {
    assert(match_offset < token.length);
    assert(token.end() <= context.source.len);

    const start = token.offset + match_offset;
    const text = context.text(token);

    const is_block = text.len >= 4 and
        std.mem.startsWith(u8, text, "/*") and
        std.mem.endsWith(u8, text, "*/");

    if (python_directive_end(context, token, match_offset)) |end| {
        return comment_silenced(.between(.{ .start = start, .stop = end }));
    }

    const leads_comment = match_offset == 0 or
        comment_prefix_is_opener_only(text[0..match_offset], is_block);

    if (leads_comment) return comment_silenced(token.span());
    if (!is_block) return comment_silenced(.between(.{ .start = start, .stop = token.end() }));

    const closer = text.len - 2;
    const line_break = std.mem.findAnyPos(u8, text[0..closer], match_offset, "\r\n");
    const stop_relative: u32 = @intCast(line_break orelse closer);
    const trimmed_relative: u32 = @intCast(
        std.mem.trimEnd(u8, text[match_offset..stop_relative], inline_whitespace).len,
    );

    const span_stop = token.offset + match_offset + @max(trimmed_relative, 1);

    assert(start <= token.offset + stop_relative);
    assert(token.offset + stop_relative <= token.end() - 2);

    return .{
        .alone = false,
        .end = token.offset + stop_relative,
        .span = Span.between(.{
            .start = start,
            .stop = @min(span_stop, token.offset + stop_relative),
        }),
        .start = start,
        .text = "the comment silences a checker",
    };
}

fn comment_silenced(span: Span) Suppression {
    assert(span.length > 0);

    return .{
        .alone = false,
        .end = span.end(),
        .span = span,
        .start = span.offset,
        .text = "the comment silences a checker",
    };
}

fn python_directive_end(context: *const Context, token: Token, match_offset: u32) ?u32 {
    assert(match_offset < token.length);
    assert(token.end() <= context.source.len);

    const text = context.text(token);

    if (context.front.language != .python) return null;

    const directive = std.mem.trimStart(u8, text[match_offset..], python_comment_opener_bytes);
    const start = text.len - directive.len;
    const hash = std.mem.findScalarPos(u8, text, start, '#') orelse return null;
    const kept = std.mem.trimStart(u8, text[hash..], python_comment_opener_bytes);
    if (kept.len == 0) return null;

    const end = std.mem.trimEnd(u8, text[0..hash], scan.ascii_whitespace).len;
    if (end <= start) return null;

    assert(end < text.len);

    return token.offset + @as(u32, @intCast(end));
}

fn comment_prefix_is_opener_only(prefix: []const u8, is_block: bool) bool {
    assert(prefix.len > 0);
    assert(prefix.len <= std.math.maxInt(u32));

    if (is_block) {
        if (!std.mem.startsWith(u8, prefix, "/*")) return false;

        const after_stars = std.mem.trimStart(u8, prefix[2..], "*");
        return std.mem.trim(u8, after_stars, scan.ascii_whitespace).len == 0;
    }

    if (std.mem.startsWith(u8, prefix, "//")) {
        const after_slashes = std.mem.trimStart(u8, prefix[2..], "/!");
        return std.mem.trim(u8, after_slashes, inline_whitespace).len == 0;
    }

    if (prefix[0] == '#') {
        return std.mem.trim(u8, prefix[1..], inline_whitespace).len == 0;
    }

    return false;
}

fn odin_vet_tag_opener(text: []const u8) ?u32 {
    assert(text.len <= std.math.maxInt(u32));

    if (!std.mem.startsWith(u8, text, odin_vet_prefix)) return null;
    if (text.len <= odin_vet_prefix.len) return null;

    const separator = text[odin_vet_prefix.len];

    if (separator != ' ') {
        if (separator != '\t') return null;
    }

    const rest = text[odin_vet_prefix.len..];
    var items = std.mem.tokenizeAny(u8, rest, odin_vet_separators);

    for (0..rest.len + 1) |_| {
        const item = items.next() orelse break;
        if (negates_a_vet_check(item)) return 0;
    }

    return null;
}

fn negates_a_vet_check(item: []const u8) bool {
    assert(item.len > 0);
    assert(item.len <= std.math.maxInt(u32));

    if (item.len < 2) return false;
    if (item[0] != '!') return false;
    return std.ascii.isAlphabetic(item[1]);
}

fn keeps_a_vet_check(text: []const u8) bool {
    assert(text.len <= std.math.maxInt(u32));

    if (odin_vet_tag_opener(text) == null) return false;

    const rest = text[odin_vet_prefix.len..];
    var items = std.mem.tokenizeAny(u8, rest, odin_vet_separators);

    for (0..rest.len + 1) |_| {
        const item = items.next() orelse break;
        if (!negates_a_vet_check(item)) return true;
    }

    return false;
}

fn universal_scanner_opener(text: []const u8) ?u32 {
    assert(text.len <= std.math.maxInt(u32));

    if (std.mem.startsWith(u8, text, "#+")) return null;

    const bounds = comment_body_bounds(text);
    if (bounds.start >= bounds.end) return null;

    for (bounds.start..bounds.end) |position| {
        if (!scanner_boundary_before(text, .{ .body_start = bounds.start, .position = position })) {
            continue;
        }

        const rest = text[position..bounds.end];
        const leading = std.mem.trimEnd(u8, text[bounds.start..position], scan.ascii_whitespace);
        const opens = leading.len == 0 or leading[leading.len - 1] == ';';

        if (scanner_matches_at(rest, opens)) {
            return scanner_match_start(text, .{ .body_start = bounds.start, .position = position });
        }
    }

    return null;
}

fn comment_body_bounds(text: []const u8) struct { end: u32, start: u32 } {
    assert(text.len <= std.math.maxInt(u32));

    const end: u32 = @intCast(text.len);

    const is_block = end >= 4 and
        std.mem.startsWith(u8, text, "/*") and
        std.mem.endsWith(u8, text, "*/");

    if (is_block) return .{ .end = end - 2, .start = 2 };
    if (std.mem.startsWith(u8, text, "//")) return .{ .end = end, .start = 2 };
    if (std.mem.startsWith(u8, text, "#")) return .{ .end = end, .start = 1 };
    return .{ .end = end, .start = 0 };
}

fn scanner_boundary_before(
    text: []const u8,
    bounds: struct { body_start: u32, position: usize },
) bool {
    assert(bounds.body_start <= bounds.position);
    assert(bounds.position <= text.len);

    if (bounds.position == bounds.body_start) return true;

    const previous = text[bounds.position - 1];
    if (std.ascii.isAlphanumeric(previous)) return false;
    if (previous == '_') return false;
    if (previous == '\'') return false;
    if (previous == '"') return false;
    if (previous == '`') return false;
    return true;
}

fn scanner_matches_at(rest: []const u8, opens: bool) bool {
    assert(rest.len > 0);
    assert(rest.len <= std.math.maxInt(u32));

    for (semgrep_markers) |marker| {
        if (!std.ascii.startsWithIgnoreCase(rest, marker)) continue;

        if (std.mem.startsWith(u8, rest[marker.len..], "-")) continue;
        if (ends_a_scanner_word(rest, marker.len)) return true;
    }

    if (std.mem.startsWith(u8, rest, sonar_marker)) {
        if (ends_a_scanner_word(rest, sonar_marker.len)) return true;
    }

    if (opens) {
        if (scanner_matches_bare_tag(&.{ .rest = rest, .tag = lgtm_marker })) return true;
    }

    if (scanner_matches_bracket_tag(&.{ .rest = rest, .tag = lgtm_marker })) return true;
    return scanner_matches_bracket_tag(&.{ .rest = rest, .tag = codeql_marker });
}

fn ends_a_scanner_word(rest: []const u8, length: usize) bool {
    assert(length > 0);
    assert(length <= rest.len);

    if (length == rest.len) return true;

    const next = rest[length];
    if (std.ascii.isAlphanumeric(next)) return false;

    return switch (next) {
        '"', '\'', '_', '`' => false,
        else => true,
    };
}

fn scanner_matches_bare_tag(options: *const struct { rest: []const u8, tag: []const u8 }) bool {
    assert(options.tag.len > 0);
    assert(options.rest.len <= std.math.maxInt(u32));

    if (!std.ascii.startsWithIgnoreCase(options.rest, options.tag)) return false;
    if (!ends_a_scanner_word(options.rest, options.tag.len)) return false;

    const after = std.mem.trimStart(u8, options.rest[options.tag.len..], scan.ascii_whitespace);
    if (after.len == 0) return true;
    return after[0] != '[';
}

fn scanner_matches_bracket_tag(options: *const struct { rest: []const u8, tag: []const u8 }) bool {
    assert(options.tag.len > 0);
    assert(options.rest.len <= std.math.maxInt(u32));

    if (!std.ascii.startsWithIgnoreCase(options.rest, options.tag)) return false;

    const after = std.mem.trimStart(u8, options.rest[options.tag.len..], scan.ascii_whitespace);
    if (after.len == 0) return false;
    if (after[0] != '[') return false;

    const inside = after[1..];
    var has_content = false;

    for (inside) |byte| {
        if (byte == '\n') return false;
        if (byte == '\r') return false;
        if (byte == ']') return has_content;
        if (!std.ascii.isWhitespace(byte)) has_content = true;
    }

    return false;
}

fn scanner_match_start(text: []const u8, bounds: struct { body_start: u32, position: usize }) u32 {
    assert(bounds.body_start <= bounds.position);
    assert(bounds.position < text.len);

    if (opener_of(text, bounds.position)) |opener| {
        if (opener >= bounds.body_start) return opener;
    }

    return @intCast(bounds.position);
}

fn python_comment_opener(context: *const Context, index: u32, text: []const u8) ?u32 {
    assert(context.front.language == .python);
    assert(index < context.tokens.len);
    assert(text.len == context.tokens[index].length);

    const type_only = on_type_only_import(context, index);
    var earliest = directive_opener(context, text, type_only);

    for ([_]?u32{
        python_bandit_nosec_opener(text),
        python_config_opener(context, context.tokens[index]),
        python_pytype_opener(text),
    }) |found| {
        const opener = found orelse continue;

        earliest = if (earliest) |held| @min(held, opener) else opener;
    }

    return earliest;
}

fn python_bandit_nosec_opener(text: []const u8) ?u32 {
    assert(text.len <= std.math.maxInt(u32));

    for (text, 0..) |byte, position| {
        if (byte != '#') continue;

        const after = std.mem.trimStart(u8, text[position + 1 ..], scan.ascii_whitespace);
        if (std.mem.startsWith(u8, after, "nosec")) return @intCast(position);
    }

    return null;
}

fn is_script(language: Language) bool {
    const script = language == .javascript or language == .typescript;

    if (language == .javascript) assert(script);
    if (language == .python) assert(!script);

    return script;
}

fn javascript_comment_opener(context: *const Context, index: u32) ?u32 {
    assert(is_script(context.front.language));
    assert(index < context.tokens.len);

    if (javascript_comment_suppresses(context, index)) return 0;

    const text = context.text(context.tokens[index]);
    if (text.len < 4) return null;
    if (!std.mem.startsWith(u8, text, "/*")) return null;
    if (!std.mem.endsWith(u8, text, "*/")) return null;

    const cleaned = javascript_strip_ts_comment_openers(javascript_last_line(text));
    if (!javascript_starts_with_ts_error_directive(cleaned)) return null;

    return scanner_match_start(text, .{ .body_start = 2, .position = text.len - cleaned.len });
}

fn javascript_comment_suppresses(context: *const Context, index: u32) bool {
    assert(is_script(context.front.language));
    assert(index < context.tokens.len);

    const text = context.text(context.tokens[index]);

    if (std.mem.startsWith(u8, text, "//")) {
        return javascript_line_comment_suppresses(context, index, text[2..]);
    }

    if (text.len < 4) return false;
    if (!std.mem.startsWith(u8, text, "/*")) return false;
    if (!std.mem.endsWith(u8, text, "*/")) return false;

    return javascript_block_comment_suppresses(text);
}

fn javascript_line_comment_suppresses(
    context: *const Context,
    index: u32,
    body: []const u8,
) bool {
    assert(index < context.tokens.len);
    assert(body.len <= context.source.len);

    const rooted = body.len > 0 and body[0] == '/';
    const ts_body = if (rooted) body[1..] else body;
    const ts_trimmed = std.mem.trimStart(u8, ts_body, scan.ascii_whitespace);

    if (javascript_starts_with_ts_error_directive(ts_trimmed)) return true;

    if (javascript_directive_word(&.{ .text = ts_trimmed, .word = "@ts-nocheck" })) {
        return javascript_before_first_code(context, index);
    }

    const trimmed = std.mem.trimStart(u8, body, inline_whitespace);
    if (javascript_starts_with_whitespace_marker(trimmed, &javascript_line_disable_markers)) {
        return true;
    }

    return javascript_common_directive_suppresses(trimmed);
}

fn javascript_block_comment_suppresses(text: []const u8) bool {
    assert(text.len >= 4);
    assert(text.len <= std.math.maxInt(u32));

    const inner = text[2 .. text.len - 2];
    const trimmed = std.mem.trimStart(u8, inner, scan.ascii_whitespace);
    if (javascript_starts_with_whitespace_marker(trimmed, &javascript_block_disable_markers)) {
        return true;
    }

    if (javascript_eslint_config_suppresses(trimmed)) return true;

    const doc_cleaned = javascript_strip_doc_stars(trimmed);
    if (javascript_starts_with_flow_marker(doc_cleaned)) return true;

    return javascript_common_directive_suppresses(trimmed);
}

fn javascript_common_directive_suppresses(trimmed: []const u8) bool {
    assert(trimmed.len <= std.math.maxInt(u32));

    if (trimmed.len == 0) return false;
    if (javascript_starts_with_colon_marker(trimmed, &javascript_biome_markers)) return true;
    if (javascript_starts_with_colon_marker(trimmed, &javascript_tslint_markers)) return true;
    if (javascript_starts_with_whitespace_marker(trimmed, &javascript_deno_markers)) return true;
    if (javascript_starts_with_flow_marker(trimmed)) return true;
    if (javascript_directive_word(&.{ .text = trimmed, .word = "jscs:disable" })) return true;

    if (javascript_starts_with_whitespace_word(&.{ .text = trimmed, .word = "noinspection" })) {
        return true;
    }

    return javascript_jshint_suppresses(trimmed);
}

fn javascript_before_first_code(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);
    assert(context.tokens[index].kind == .comment);

    for (context.tokens[0..index]) |token| {
        if (token.kind != .comment) {
            if (token.kind != .newline) return false;
        }
    }

    return true;
}

fn javascript_last_line(inner: []const u8) []const u8 {
    assert(inner.len <= std.math.maxInt(u32));

    var start: usize = 0;

    for (inner, 0..) |byte, offset| {
        const ends_line = byte == '\n' or byte == '\r';

        if (ends_line) {
            start = offset + 1;

            continue;
        }

        const is_separator_head = byte == 0xe2 and
            offset + 2 < inner.len and
            inner[offset + 1] == 0x80;

        if (is_separator_head) {
            const is_separator = inner[offset + 2] == 0xa8 or inner[offset + 2] == 0xa9;
            if (is_separator) start = offset + 3;
        }
    }

    assert(start <= inner.len);

    return inner[start..];
}

fn javascript_strip_ts_comment_openers(text: []const u8) []const u8 {
    assert(text.len <= std.math.maxInt(u32));

    const trimmed = std.mem.trimStart(u8, text, scan.ascii_whitespace);
    var cursor: usize = 0;

    for (trimmed) |byte| {
        if (byte != '/') {
            if (byte != '*') break;
        }

        cursor += 1;
    }

    const result = std.mem.trimStart(u8, trimmed[cursor..], scan.ascii_whitespace);

    assert(result.len <= text.len);

    return result;
}

fn javascript_starts_with_ts_error_directive(text: []const u8) bool {
    assert(text.len <= std.math.maxInt(u32));

    const ignored = std.mem.startsWith(u8, text, "@ts-ignore");
    const expected = std.mem.startsWith(u8, text, "@ts-expect-error");

    assert(!(ignored and expected));

    return ignored or expected;
}

fn javascript_strip_doc_stars(text: []const u8) []const u8 {
    assert(text.len <= std.math.maxInt(u32));

    var rest = std.mem.trimStart(u8, text, inline_whitespace);

    for (0..text.len) |_| {
        if (rest.len == 0) break;
        if (rest[0] != '*') break;

        rest = std.mem.trimStart(u8, rest[1..], inline_whitespace);
    }

    assert(rest.len <= text.len);

    return rest;
}

fn javascript_directive_word(options: *const struct { text: []const u8, word: []const u8 }) bool {
    assert(options.word.len > 0);
    assert(options.text.len <= std.math.maxInt(u32));

    if (!std.mem.startsWith(u8, options.text, options.word)) return false;
    if (options.text.len == options.word.len) return true;

    const next = options.text[options.word.len];
    if (std.ascii.isAlphanumeric(next)) return false;
    if (next == '_') return false;
    if (next == '-') return false;
    return true;
}

fn javascript_starts_with_whitespace_word(
    options: *const struct { text: []const u8, word: []const u8 },
) bool {
    assert(options.word.len > 0);
    assert(options.text.len <= std.math.maxInt(u32));

    if (!std.mem.startsWith(u8, options.text, options.word)) return false;
    if (options.text.len == options.word.len) return true;

    const rest = options.text[options.word.len..];
    if (std.ascii.isWhitespace(rest[0])) return true;

    const is_separator_head = rest.len >= 3 and rest[0] == 0xe2 and rest[1] == 0x80;

    if (is_separator_head) {
        return rest[2] == 0xa8 or rest[2] == 0xa9;
    }

    return false;
}

fn javascript_starts_with_whitespace_marker(text: []const u8, markers: []const []const u8) bool {
    assert(markers.len > 0);
    assert(text.len <= std.math.maxInt(u32));

    for (markers) |marker| {
        if (javascript_starts_with_whitespace_word(&.{ .text = text, .word = marker })) return true;
    }

    return false;
}

fn javascript_starts_with_colon_marker(text: []const u8, markers: []const []const u8) bool {
    assert(markers.len > 0);
    assert(text.len <= std.math.maxInt(u32));

    for (markers) |marker| {
        if (!std.mem.startsWith(u8, text, marker)) continue;
        if (text.len == marker.len) return true;

        const next = text[marker.len];
        if (std.ascii.isWhitespace(next)) return true;
        if (next == ':') return true;
    }

    return false;
}

fn javascript_starts_with_flow_marker(text: []const u8) bool {
    assert(text.len <= std.math.maxInt(u32));

    for (javascript_flow_markers) |marker| {
        if (!std.mem.startsWith(u8, text, marker)) continue;
        if (text.len == marker.len) return true;

        const next = text[marker.len];

        if (!std.ascii.isAlphanumeric(next)) {
            if (next != '_') return true;
        }
    }

    return false;
}

fn javascript_eslint_config_suppresses(trimmed: []const u8) bool {
    assert(trimmed.len <= std.math.maxInt(u32));

    if (!std.mem.startsWith(u8, trimmed, "eslint")) return false;
    if (trimmed.len <= "eslint".len) return false;
    if (!std.ascii.isWhitespace(trimmed["eslint".len])) return false;

    const raw = std.mem.trim(u8, trimmed["eslint".len..], scan.ascii_whitespace);
    const body = javascript_before_description(raw);
    var start: usize = 0;
    var depth: u32 = 0;

    for (body, 0..) |byte, offset| {
        const byte_opens = byte == '[' or byte == '{';
        if (byte_opens) depth += 1;

        const byte_closes = byte == ']' or byte == '}';
        if (byte_closes) depth -|= 1;
        if (depth > 0) continue;
        if (byte != ',') continue;
        if (javascript_eslint_entry_disables(body[start..offset])) return true;

        start = offset + 1;
    }

    return javascript_eslint_entry_disables(body[start..]);
}

fn javascript_before_description(text: []const u8) []const u8 {
    assert(text.len <= std.math.maxInt(u32));

    if (text.len < 3) return text;

    for (1..text.len - 1) |offset| {
        if (!std.ascii.isWhitespace(text[offset - 1])) continue;
        if (text[offset] != '-') continue;
        if (text[offset + 1] != '-') continue;

        const closes_word = offset + 2 == text.len or std.ascii.isWhitespace(text[offset + 2]);

        if (closes_word) {
            return std.mem.trimEnd(u8, text[0..offset], scan.ascii_whitespace);
        }
    }

    return text;
}

fn javascript_eslint_entry_disables(entry: []const u8) bool {
    assert(entry.len <= std.math.maxInt(u32));

    const colon = std.mem.findScalar(u8, entry, ':') orelse return false;
    const key = std.mem.trim(u8, entry[0..colon], scan.ascii_whitespace);
    if (key.len == 0) return false;

    var value = std.mem.trim(u8, entry[colon + 1 ..], scan.ascii_whitespace);
    if (value.len == 0) return false;

    if (value[0] == '[') {
        value = std.mem.trimStart(u8, value[1..], scan.ascii_whitespace);
    }

    if (value.len == 0) return false;

    if (value[0] == '0') {
        if (value.len == 1) return true;
        return !std.ascii.isDigit(value[1]);
    }

    if (javascript_starts_with_bare_off(value)) return true;
    if (javascript_starts_with_quoted_off(value, '"')) return true;
    return javascript_starts_with_quoted_off(value, '\'');
}

fn javascript_starts_with_bare_off(value: []const u8) bool {
    assert(value.len > 0);
    assert(value.len <= std.math.maxInt(u32));

    if (value.len < 3) return false;
    if (!std.ascii.eqlIgnoreCase(value[0..3], "off")) return false;
    if (value.len == 3) return true;
    return value[3] == ',' or value[3] == ']' or std.ascii.isWhitespace(value[3]);
}

fn javascript_starts_with_quoted_off(value: []const u8, quote: u8) bool {
    assert(value.len > 0);
    assert(quote == '"' or quote == '\'');

    if (value.len < 5) return false;
    if (value[0] != quote) return false;
    if (value[4] != quote) return false;
    if (!std.ascii.eqlIgnoreCase(value[1..4], "off")) return false;
    if (value.len == 5) return true;
    return value[5] == ',' or value[5] == ']' or std.ascii.isWhitespace(value[5]);
}

fn javascript_jshint_suppresses(trimmed: []const u8) bool {
    assert(trimmed.len <= std.math.maxInt(u32));

    if (!std.mem.startsWith(u8, trimmed, "jshint")) return false;
    if (trimmed.len <= "jshint".len) return false;
    if (!std.ascii.isWhitespace(trimmed["jshint".len])) return false;

    const body = std.mem.trim(u8, trimmed["jshint".len..], scan.ascii_whitespace);
    var items = std.mem.tokenizeAny(u8, body, ", \t\r\n");

    for (0..body.len + 1) |_| {
        const item = items.next() orelse break;
        if (std.mem.eql(u8, item, "ignore:line")) return true;
        if (std.mem.eql(u8, item, "ignore:start")) return true;

        const is_warning_flag = item.len >= 3 and
            std.mem.startsWith(u8, item, "-W") and
            std.ascii.isDigit(item[2]);

        if (is_warning_flag) {
            return true;
        }
    }

    return false;
}

fn identifier_suppression(context: *const Context, index: u32) ?Suppression {
    assert(index < context.tokens.len);

    const token = context.tokens[index];
    const name = context.text(token);

    assert(token.kind == .identifier);

    const builtin = builtin: {
        if (context.front.language == .odin) {
            if (scan.word_in(&odin_check_markers, name)) break :builtin true;
        }

        break :builtin disables_runtime_safety(context, index);
    };

    if (heads_an_attribute(context, index)) {
        const bracket = index - 1;
        const closing = context.pairs.partner_of(bracket);
        const end = if (closing) |last| context.tokens[last].end() else null;
        const offset = context.tokens[bracket].offset;
        var suppression = attribute_suppression(context, offset, token, end);

        if (std.mem.eql(u8, name, conditional_attributes.attribute_word)) {
            const last = closing orelse return null;

            const arguments = conditional_attributes.arguments_of(context, .{
                .closing_bracket = last,
                .name = index,
            }) orelse
                return null;

            const held = conditional_attributes.holdings_of(context, arguments);
            if (!held.suppresses) return null;
            if (held.keeps) suppression.arguments = arguments;
        }

        return suppression;
    }

    if (builtin) {
        return attribute_suppression(context, token.offset, token, builtin_end(context, index));
    }

    if (decorator_suppression(context, index)) |suppression| return suppression;

    if (!filters_warnings(context, index)) return null;
    return call_suppression(context, index);
}

fn decorator_suppression(context: *const Context, index: u32) ?Suppression {
    assert(index < context.tokens.len);

    if (context.front.language != .python) return null;

    const tokens = context.tokens;
    const token = tokens[index];

    if (index + 1 < tokens.len) {
        if (tokens[index + 1].is_punctuation(.dot)) return null;
    }

    const first = python_dotted_path_start(context, index) orelse return null;
    if (first == 0) return null;

    const at = first - 1;
    if (!std.mem.eql(u8, context.text(tokens[at]), "@")) return null;
    if (stream.line_start_of_token(tokens, context.source, at) != at) return null;
    if (!python_is_no_type_check_decorator(context, .{ .first = first, .last = index })) {
        return null;
    }

    const end: ?u32 = end: {
        if (index + 1 >= tokens.len) break :end token.end();
        if (!tokens[index + 1].is_punctuation(.paren_open)) break :end token.end();

        const close = context.pairs.partner_of(index + 1) orelse break :end null;

        break :end tokens[close].end();
    };

    assert(tokens[at].offset <= token.offset);

    return .{
        .alone = false,
        .end = end,
        .span = token.span(),
        .start = tokens[at].offset,
        .text = "the decorator silences a checker",
    };
}

fn python_is_no_type_check_decorator(
    context: *const Context,
    options: struct { first: u32, last: u32 },
) bool {
    assert(context.front.language == .python);
    assert(options.first <= options.last);
    assert(options.last < context.tokens.len);

    var part_buffer: [import_path_max]u8 = undefined;
    const dotted = python_dotted_path_tokens(
        context,
        context.tokens[options.first .. options.last + 1],
        &part_buffer,
    ) orelse return false;

    if (python_binding_of_token(context, dotted.head) == null) {
        return std.mem.eql(u8, context.text(context.tokens[options.last]), no_type_check_word);
    }

    var resolved_buffer: [import_path_max]u8 = undefined;
    const qualified = python_resolve_symbol_path(
        context,
        dotted.head,
        dotted.tail,
        &resolved_buffer,
    ) orelse return false;

    return scan.word_in(&python_no_type_check_paths, qualified);
}

fn attribute_suppression(
    context: *const Context,
    opening: u32,
    token: Token,
    end: ?u32,
) Suppression {
    if (end) |present| assert(present <= context.source.len);
    assert(opening <= token.offset);

    const start = marker_start(context, opening);

    assert(start <= opening);

    return .{
        .alone = false,
        .end = end,
        .span = token.span(),
        .start = start,
        .text = "the attribute silences a checker",
    };
}

fn builtin_end(context: *const Context, index: u32) ?u32 {
    assert(index < context.tokens.len);

    const token = context.tokens[index];
    const is_odin_check = context.front.language == .odin and
        scan.word_in(&odin_check_markers, context.text(token));

    if (is_odin_check) return token.end();

    assert(context.tokens[index + 1].is_punctuation(.paren_open));

    const open = index + 1;
    const closing = context.pairs.partner_of(open) orelse return null;

    assert(closing > open);

    const last = statement_last(context, closing);
    const call_end = context.tokens[last].end();

    if (zig_safety_reads_sole_local(context, .{
        .call = Span.between(.{ .start = token.offset, .stop = call_end }),
        .close = closing,
        .open = open,
    })) {
        return null;
    }

    return call_end;
}

fn zig_safety_reads_sole_local(
    context: *const Context,
    options: struct { call: Span, close: u32, open: u32 },
) bool {
    assert(options.open < options.close);
    assert(options.close < context.tokens.len);

    if (context.front.language != .zig) return false;

    const semantic = switch (context.front.bindings()) {
        .zig => |held| held,
        else => return false,
    };

    const bindings = context.front.bindings();

    for (context.tokens[options.open + 1 .. options.close]) |token| {
        if (token.kind != .identifier) continue;

        const reference_index = semantic.reference_bound_named(token.span()) orelse continue;
        const bound = semantic.reference_at(reference_index).resolution.bound;
        const binding = semantic.at(bound);
        if (!zig_binding_requires_use(context.source, semantic, binding)) continue;

        var references = bindings.references_of(bound);
        var has_other_use = false;

        for (0..references.remaining) |_| {
            const reference = references.next() orelse break;

            if (options.call.contains(reference.name.offset)) continue;
            if (zig_sits_in_a_safety_call(context, reference.name.offset)) continue;

            has_other_use = true;

            break;
        }

        if (!has_other_use) return true;
    }

    return false;
}

fn zig_sits_in_a_safety_call(context: *const Context, offset: u32) bool {
    assert(context.front.language == .zig);
    assert(offset < context.source.len);

    const position = context.lexer_index_from(offset);
    const reach = @min(position, safety_argument_tokens_max);

    for (0..reach) |step| {
        const index: u32 = @intCast(position - step - 1);
        const token = context.tokens[index];
        const text = context.text(token);

        if (scan.word_in(&runtime_safety_names, text)) {
            const close = context.pairs.partner_of(index + 1) orelse return false;

            return close > position;
        }

        if (std.mem.eql(u8, text, ";")) return false;
        if (std.mem.eql(u8, text, "{")) return false;
        if (std.mem.eql(u8, text, "}")) return false;
    }

    return false;
}

fn zig_binding_requires_use(
    source: []const u8,
    semantic: *const ZigSemantic,
    binding: ZigSemantic.Binding,
) bool {
    assert(binding.scope < semantic.scope_count());
    assert(binding.name.end() <= source.len);

    if (std.mem.eql(u8, binding.name.text(source), "_")) return false;

    return switch (binding.kind) {
        .capture, .parameter => true,
        .@"const", .variable => semantic.scope_at(binding.scope).kind != .container,
        .field, .function, .label => false,
    };
}

fn call_suppression(context: *const Context, index: u32) Suppression {
    assert(context.tokens[index + 1].is_punctuation(.paren_open));

    const tokens = context.tokens;
    const first = context.pairs.receiver_start(index);

    assert(first <= index);

    const last: ?u32 = last: {
        if (!stream.opens_a_statement(tokens, first)) break :last null;
        if (follows_inline_colon(context, first)) break :last null;

        const closing = context.pairs.partner_of(index + 1) orelse break :last null;

        break :last statement_last(context, closing);
    };

    return .{
        .alone = if (last) |close| alone_in_suite(context, .{
            .first = first,
            .last = close,
        }) else false,
        .end = if (last) |close| tokens[close].end() else null,
        .span = tokens[index].span(),
        .start = tokens[first].offset,
        .text = "the call silences a checker",
    };
}

fn follows_inline_colon(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);
    assert(context.tokens[index].end() <= context.source.len);

    if (context.front.language != .python) return false;

    var cursor = index;

    while (cursor > 0) {
        cursor -= 1;

        const token = context.tokens[cursor];
        if (token.kind == .comment) continue;
        return token.is_punctuation(.colon);
    }

    return false;
}

fn statement_last(context: *const Context, closing: u32) u32 {
    assert(closing < context.tokens.len);

    const next = closing + 1;

    if (next < context.tokens.len) {
        if (context.tokens[next].is_punctuation(.semicolon)) {
            assert(context.tokens[next].offset >= context.tokens[closing].end());

            return next;
        }
    }

    return closing;
}

fn alone_in_suite(context: *const Context, options: struct { first: u32, last: u32 }) bool {
    assert(options.first <= options.last);
    assert(options.last < context.tokens.len);

    if (context.front.language != .python) return false;

    const tokens = context.tokens;
    const before = stream.significant_previous(tokens, options.first) orelse return false;
    if (tokens[before].kind != .block_start) return false;

    const after = stream.significant_next(tokens, .{
        .from = options.last + 1,
        .until = @intCast(tokens.len),
    }) orelse return true;

    return tokens[after].kind == .block_end;
}

fn heads_an_attribute(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    if (index == 0) return false;

    const bracket = context.tokens[index - 1];

    assert(bracket.end() <= context.tokens[index].offset);

    if (!bracket.is_punctuation(.bracket_open)) return false;

    if (!scan.word_in(&suppressing_attributes, context.text(context.tokens[index]))) {
        return false;
    }

    return safety.attribute_marked(context, bracket.offset);
}

fn directive_opener(context: *const Context, text: []const u8, type_only: bool) ?u32 {
    assert(text.len <= std.math.maxInt(u32));

    const markers = context.conventions.suppression_markers;

    assert(markers.len <= std.math.maxInt(u32));

    var earliest = earliest_marker_opener(context, markers, text, type_only);

    if (context.front.language == .python) {
        if (earliest_marker_opener(context, &python_extra_markers, text, type_only)) |opener| {
            earliest = if (earliest) |held| @min(held, opener) else opener;
        }
    }

    return earliest;
}

fn earliest_marker_opener(
    context: *const Context,
    markers: []const []const u8,
    text: []const u8,
    type_only: bool,
) ?u32 {
    var earliest: ?u32 = null;

    assert(text.len <= std.math.maxInt(u32));
    assert(markers.len <= std.math.maxInt(u32));

    for (markers) |marker| {
        assert(marker.len > 0);

        for (0..text.len) |found| {
            const end = marker_matches(context, &.{
                .found = found,
                .marker = marker,
                .text = text,
            }) orelse continue;

            const opener = opener_of(text, found) orelse continue;

            if (is_exempt_f401_noqa(&.{
                .end = end,
                .marker = marker,
                .text = text,
                .type_only = type_only,
            })) {
                continue;
            }

            earliest = if (earliest) |held| @min(held, opener) else opener;

            break;
        }
    }

    return earliest;
}

fn is_exempt_f401_noqa(
    options: *const struct { end: usize, marker: []const u8, text: []const u8, type_only: bool },
) bool {
    assert(options.marker.len > 0);
    assert(options.end <= options.text.len);

    if (!options.type_only) return false;
    if (!scan.word_in(&python_f401_markers, options.marker)) return false;

    const rest = options.text[options.end..];
    if (rest.len == 0) return false;
    if (rest[0] != ':') return false;

    const after_colon = std.mem.trimStart(u8, rest[1..], inline_whitespace);
    if (after_colon.len < f401_code.len) return false;
    if (!std.ascii.eqlIgnoreCase(after_colon[0..f401_code.len], f401_code)) return false;

    const after_code = std.mem.trimStart(u8, after_colon[f401_code.len..], inline_whitespace);
    if (after_code.len == 0) return true;
    return after_code[0] == '#';
}

fn python_config_opener(context: *const Context, token: Token) ?u32 {
    assert(token.kind == .comment);
    assert(token.end() <= context.source.len);

    const text = context.text(token);
    if (text.len == 0) return null;
    if (text[0] != '#') return null;

    const directive = std.mem.trimStart(u8, text[1..], inline_whitespace);

    if (std.mem.startsWith(u8, directive, pyright_config_prefix)) {
        if (pyright_body_suppresses(directive[pyright_config_prefix.len..])) return 0;
    }

    if (!std.mem.startsWith(u8, text, mypy_config_prefix)) return null;
    if (!opens_a_line(context.source, token.offset)) return null;
    return if (mypy_body_suppresses(text[mypy_config_prefix.len..])) 0 else null;
}

fn opens_a_line(source: []const u8, offset: u32) bool {
    assert(offset < source.len);

    if (offset == 0) return true;

    return switch (source[offset - 1]) {
        '\n', '\r' => true,
        else => false,
    };
}

fn python_pytype_opener(text: []const u8) ?u32 {
    assert(text.len <= std.math.maxInt(u32));

    for (text, 0..) |byte, position| {
        if (byte != '#') continue;

        const after = std.mem.trimStart(u8, text[position + 1 ..], scan.ascii_whitespace);
        if (!std.mem.startsWith(u8, after, pytype_word)) continue;

        const spaced = after[pytype_word.len..];
        const operands = std.mem.trimStart(u8, spaced, scan.ascii_whitespace);
        if (operands.len == 0) continue;
        if (operands[0] != ':') continue;
        if (pytype_body_suppresses(comment_segment(operands[1..]))) return @intCast(position);
    }

    return null;
}

fn pytype_body_suppresses(body: []const u8) bool {
    assert(body.len <= std.math.maxInt(u32));

    if (std.mem.eql(u8, scan.trim_ascii(body), pytype_skip_word)) return true;

    var options = std.mem.tokenizeAny(u8, body, scan.ascii_whitespace);

    for (0..body.len + 1) |_| {
        const option = options.next() orelse return false;
        const equals = std.mem.findScalar(u8, option, '=') orelse return false;
        const command = option[0..equals];
        if (std.mem.eql(u8, command, pytype_disable_word)) return true;
        if (!scan.word_in(&pytype_commands, command)) return false;
    }

    return false;
}

fn comment_segment(text: []const u8) []const u8 {
    assert(text.len <= std.math.maxInt(u32));

    const hash = std.mem.findScalar(u8, text, '#') orelse return text;

    assert(hash < text.len);

    return text[0..hash];
}

fn pyright_body_suppresses(body: []const u8) bool {
    assert(body.len <= std.math.maxInt(u32));

    var items = std.mem.splitScalar(u8, body, ',');
    var is_relaxed = false;
    var is_strict = false;

    for (0..body.len + 1) |_| {
        const raw = items.next() orelse break;
        const item = std.mem.trim(u8, raw, scan.ascii_whitespace);
        if (std.mem.eql(u8, item, pyright_strict_mode)) is_strict = true;
        if (scan.word_in(&pyright_relaxed_modes, item)) is_relaxed = true;

        const equals = std.mem.findScalar(u8, item, '=') orelse continue;
        const key = std.mem.trim(u8, item[0..equals], scan.ascii_whitespace);
        if (!std.mem.startsWith(u8, key, "report")) continue;

        const value = std.mem.trim(u8, item[equals + 1 ..], scan.ascii_whitespace);
        if (scan.word_in(&pyright_off_values, value)) return true;
    }

    if (is_strict) return false;
    return is_relaxed;
}

fn mypy_body_suppresses(body: []const u8) bool {
    assert(body.len <= std.math.maxInt(u32));

    var items = std.mem.splitScalar(u8, body, ',');

    for (0..body.len + 1) |_| {
        const raw = items.next() orelse break;
        const item = std.mem.trim(u8, raw, inline_whitespace);
        if (item.len == 0) continue;
        if (mypy_item_suppresses(item)) return true;
    }

    return false;
}

fn mypy_item_suppresses(item: []const u8) bool {
    assert(item.len > 0);
    assert(item.len <= std.math.maxInt(u32));

    const equals = std.mem.findScalar(u8, item, '=');
    const key = if (equals) |at| std.mem.trim(u8, item[0..at], inline_whitespace) else item;

    const value: ?[]const u8 = if (equals) |at|
        unquoted_string(std.mem.trim(u8, item[at + 1 ..], inline_whitespace))
    else
        null;

    for (key) |byte| {
        if (std.ascii.isAlphanumeric(byte)) continue;
        if (std.mem.findScalar(u8, "-_", byte) == null) return false;
    }

    const enabled = if (value) |held| std.ascii.eqlIgnoreCase(held, "true") else true;
    const disabled = if (value) |held| std.ascii.eqlIgnoreCase(held, "false") else false;

    if (enabled) {
        if (starts_with_option(&.{ .key = key, .prefix = "allow" })) return true;
        if (starts_with_option(&.{ .key = key, .prefix = "ignore" })) return true;
        if (starts_with_option(&.{ .key = key, .prefix = "no-warn" })) return true;
        if (starts_with_option(&.{ .key = key, .prefix = "no_warn" })) return true;
        if (scan.word_in(&python_mypy_no_keys, key)) return true;
    }

    if (disabled) {
        if (starts_with_option(&.{ .key = key, .prefix = "disallow" })) return true;
        if (starts_with_option(&.{ .key = key, .prefix = "warn" })) return true;
        if (std.mem.startsWith(u8, key, "strict")) return true;
        if (scan.word_in(&python_mypy_false_keys, key)) return true;
    }

    const held = value orelse return false;

    if (scan.word_in(&python_mypy_disable_keys, key)) {
        if (held.len == 0) return false;
        return std.mem.findScalar(u8, held, '#') == null;
    }

    const is_follow = is_follow: {
        if (std.mem.eql(u8, key, "follow-imports")) break :is_follow true;

        break :is_follow std.mem.eql(u8, key, "follow_imports");
    };

    if (!is_follow) return false;
    if (std.ascii.eqlIgnoreCase(held, "skip")) return true;
    return std.ascii.eqlIgnoreCase(held, "silent");
}

fn starts_with_option(options: *const struct { key: []const u8, prefix: []const u8 }) bool {
    assert(options.prefix.len > 0);
    assert(options.key.len <= std.math.maxInt(u32));

    if (options.key.len <= options.prefix.len) return false;
    if (!std.mem.startsWith(u8, options.key, options.prefix)) return false;

    return options.key[options.prefix.len] == '-' or options.key[options.prefix.len] == '_';
}

fn marker_matches(
    context: *const Context,
    options: *const struct { found: usize, marker: []const u8, text: []const u8 },
) ?usize {
    assert(options.marker.len > 0);
    assert(options.found <= options.text.len);

    const conventions = context.conventions;
    const marker = options.marker;
    const text = options.text;
    var cursor = options.found;
    var index: usize = 0;

    for (0..marker.len) |_| {
        if (index == marker.len) break;

        const remaining = marker[index..];
        const varies = conventions.suppression_colon_spacing_varies;
        const spaced = varies and std.mem.startsWith(u8, remaining, colon_space);

        if (spaced) {
            if (cursor == text.len) return null;
            if (text[cursor] != ':') return null;

            const after = text[cursor + 1 ..];
            const gap = after.len - std.mem.trimStart(u8, after, inline_whitespace).len;

            cursor += 1 + gap;
            index += colon_space.len;

            continue;
        }

        if (caseless_word_of(conventions.suppression_caseless_words, remaining)) |word| {
            if (text.len - cursor < word.len) return null;
            if (!std.ascii.eqlIgnoreCase(text[cursor..][0..word.len], word)) return null;

            cursor += word.len;
            index += word.len;

            continue;
        }

        if (cursor == text.len) return null;
        if (text[cursor] != marker[index]) return null;

        cursor += 1;
        index += 1;
    }

    assert(index == marker.len);

    return if (marker_ends_at(context, marker, &.{ .cursor = cursor, .text = text }))
        cursor
    else
        null;
}

fn marker_ends_at(
    context: *const Context,
    marker: []const u8,
    options: *const struct { cursor: usize, text: []const u8 },
) bool {
    assert(marker.len > 0);
    assert(options.cursor <= options.text.len);

    if (!std.ascii.isAlphanumeric(marker[marker.len - 1])) return true;
    if (options.cursor == options.text.len) return true;

    const next = options.text[options.cursor];
    if (std.ascii.isAlphanumeric(next)) return false;

    if (context.front.language == .python) {
        if (!std.ascii.isAscii(next)) return false;

        if (std.mem.eql(u8, marker, pyright_ignore_marker)) {
            return next == '[' or std.ascii.isWhitespace(next);
        }

        if (scan.word_in(&type_ignore_markers, marker)) return true;
    }

    return next != '_';
}

fn caseless_word_of(words: []const []const u8, remaining: []const u8) ?[]const u8 {
    assert(remaining.len > 0);
    assert(words.len <= std.math.maxInt(u32));

    for (words) |word| {
        assert(word.len > 0);

        if (std.mem.startsWith(u8, remaining, word)) return word;
    }

    return null;
}

fn opener_of(text: []const u8, found: usize) ?u32 {
    assert(found <= text.len);

    const before = std.mem.trimEnd(u8, text[0..found], inline_whitespace);
    const opened = std.mem.trimEnd(u8, before, comment_opener_bytes);
    if (opened.len == before.len) return null;
    if (opened.len == 0) return 0;
    if (!std.ascii.isWhitespace(opened[opened.len - 1])) return null;

    assert(opened.len < found);

    return @intCast(opened.len);
}

fn disables_runtime_safety(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    const tokens = context.tokens;
    if (!scan.word_in(&runtime_safety_names, context.text(tokens[index]))) return false;
    if (index + 1 >= tokens.len) return false;
    if (!tokens[index + 1].is_punctuation(.paren_open)) return false;

    const close = context.pairs.partner_of(index + 1) orelse return false;

    assert(close > index + 1);

    return !keeps_safety(context, .{ .close = close, .open = index + 1 });
}

fn keeps_safety(context: *const Context, options: struct { close: u32, open: u32 }) bool {
    assert(options.open < options.close);
    assert(options.close < context.tokens.len);

    const tokens = context.tokens;
    var range = safety_trim(tokens, .{ .end = options.close, .start = options.open + 1 });

    if (range.start < range.end) {
        if (tokens[range.end - 1].is_punctuation(.comma)) {
            range = safety_trim(tokens, .{ .end = range.end - 1, .start = range.start });
        }
    }

    return evaluate_safety_bool(context, range) orelse false;
}

fn evaluate_safety_bool(context: *const Context, range: TokenBounds) ?bool {
    assert(range.start <= range.end);
    assert(range.end <= context.tokens.len);

    var values: [safety_eval_max]bool = undefined;
    var value_count: u32 = 0;
    var operations: [safety_eval_max]SafetyOp = undefined;
    var op_count: u32 = 0;
    var expect_operand = true;
    const counts: SafetyCounts = .{ .op_count = &op_count, .value_count = &value_count };

    for (context.tokens[range.start..range.end]) |token| {
        if (!Token.is_significant(token.kind)) continue;

        const text = context.text(token);

        if (expect_operand) {
            if (std.mem.eql(u8, text, comptime_word)) continue;

            if (token.is_punctuation(.paren_open)) {
                if (!safety_push_op(&operations, &op_count, .paren)) return null;
            } else if (std.mem.eql(u8, text, "!")) {
                if (!safety_push_op(&operations, &op_count, .logical_not)) return null;
            } else {
                const value = if (std.mem.eql(u8, text, enabled_word))
                    true
                else if (std.mem.eql(u8, text, disabled_word))
                    false
                else
                    return null;

                if (!safety_push_value(&values, &value_count, value)) return null;

                expect_operand = false;
            }
        } else {
            if (token.is_punctuation(.paren_close)) {
                if (!safety_close_paren(&values, &operations, counts)) return null;
            } else if (std.mem.eql(u8, text, and_word)) {
                if (!safety_push_binary(&values, &operations, counts, .logical_and)) return null;

                expect_operand = true;
            } else if (std.mem.eql(u8, text, or_word)) {
                if (!safety_push_binary(&values, &operations, counts, .logical_or)) return null;

                expect_operand = true;
            } else {
                return null;
            }
        }
    }

    if (expect_operand) return null;

    if (!safety_reduce(&values, &operations, counts, 1)) return null;
    if (op_count != 0) return null;
    if (value_count != 1) return null;

    return values[0];
}

fn safety_push_op(operations: *[safety_eval_max]SafetyOp, count: *u32, operator: SafetyOp) bool {
    assert(count.* <= safety_eval_max);
    assert(@backingInt(operator) <= @backingInt(SafetyOp.logical_not));

    if (count.* == safety_eval_max) return false;

    operations[count.*] = operator;
    count.* += 1;

    return true;
}

fn safety_push_value(values: *[safety_eval_max]bool, count: *u32, value: bool) bool {
    assert(count.* <= safety_eval_max);

    if (count.* == safety_eval_max) return false;

    values[count.*] = value;
    count.* += 1;

    assert(count.* <= safety_eval_max);

    return true;
}

fn safety_push_binary(
    values: *[safety_eval_max]bool,
    operations: *[safety_eval_max]SafetyOp,
    options: SafetyCounts,
    operator: SafetyOp,
) bool {
    assert(options.value_count.* <= safety_eval_max);
    assert(options.op_count.* <= safety_eval_max);

    if (!safety_reduce(
        values,
        operations,
        .{ .op_count = options.op_count, .value_count = options.value_count },
        @backingInt(operator),
    )) {
        return false;
    }

    return safety_push_op(operations, options.op_count, operator);
}

fn safety_close_paren(
    values: *[safety_eval_max]bool,
    operations: *[safety_eval_max]SafetyOp,
    options: SafetyCounts,
) bool {
    assert(options.value_count.* <= safety_eval_max);
    assert(options.op_count.* <= safety_eval_max);

    if (!safety_reduce(
        values,
        operations,
        .{ .op_count = options.op_count, .value_count = options.value_count },
        1,
    )) return false;

    if (options.op_count.* == 0) return false;
    if (operations[options.op_count.* - 1] != .paren) return false;

    options.op_count.* -= 1;

    return true;
}

fn safety_reduce(
    values: *[safety_eval_max]bool,
    operations: *[safety_eval_max]SafetyOp,
    options: SafetyCounts,
    precedence_min: u8,
) bool {
    assert(options.value_count.* <= safety_eval_max);
    assert(options.op_count.* <= safety_eval_max);
    assert(precedence_min >= 1);

    for (0..safety_eval_max) |_| {
        if (options.op_count.* == 0) return true;

        const top = operations[options.op_count.* - 1];
        if (@backingInt(top) < precedence_min) return true;

        options.op_count.* -= 1;

        switch (top) {
            .logical_not => {
                if (options.value_count.* < 1) return false;

                values[options.value_count.* - 1] = !values[options.value_count.* - 1];
            },
            .logical_and => {
                if (options.value_count.* < 2) return false;

                const right = values[options.value_count.* - 1];
                options.value_count.* -= 1;
                values[options.value_count.* - 1] = values[options.value_count.* - 1] and right;
            },
            .logical_or => {
                if (options.value_count.* < 2) return false;

                const right = values[options.value_count.* - 1];
                options.value_count.* -= 1;
                values[options.value_count.* - 1] = values[options.value_count.* - 1] or right;
            },
            .paren => return false,
        }
    }

    return false;
}

fn safety_trim(tokens: []const Token, bounds: TokenBounds) TokenBounds {
    assert(bounds.start <= bounds.end);
    assert(bounds.end <= tokens.len);

    var start = bounds.start;
    var end = bounds.end;

    for (bounds.start..bounds.end) |_| {
        if (start >= end) break;
        if (Token.is_significant(tokens[start].kind)) break;

        start += 1;
    }

    for (start..end) |_| {
        if (end <= start) break;
        if (Token.is_significant(tokens[end - 1].kind)) break;

        end -= 1;
    }

    assert(start <= end);

    return .{ .end = end, .start = start };
}

fn filters_warnings(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    const tokens = context.tokens;
    if (index + 1 >= tokens.len) return false;
    if (!tokens[index + 1].is_punctuation(.paren_open)) return false;

    const kind = warning_filter_kind(context, index) orelse return false;
    const close = context.pairs.partner_of(index + 1) orelse return false;

    assert(close > index + 1);

    const positional = kind != .catch_warnings;
    const multi_positional = kind == .pytest_filterwarnings;

    return call_ignores_warnings(context, .{
        .close = close,
        .multi_positional = multi_positional,
        .open = index + 1,
        .positional = positional,
    });
}

fn warning_filter_kind(context: *const Context, index: u32) ?WarningFilterKind {
    assert(index < context.tokens.len);
    assert(context.tokens[index].kind == .identifier);

    if (context.front.language != .python) return literal_warning_filter_kind(context, index);

    const first = python_dotted_path_start(context, index) orelse
        return literal_warning_filter_kind(context, index);

    var part_buffer: [import_path_max]u8 = undefined;
    const dotted = python_dotted_path_tokens(
        context,
        context.tokens[first .. index + 1],
        &part_buffer,
    ) orelse return literal_warning_filter_kind(context, index);

    if (python_binding_of_token(context, dotted.head) == null) {
        return literal_warning_filter_kind(context, index);
    }

    var resolved_buffer: [import_path_max]u8 = undefined;
    const qualified = python_resolve_symbol_path(
        context,
        dotted.head,
        dotted.tail,
        &resolved_buffer,
    ) orelse return null;

    if (std.mem.eql(u8, qualified, python_pytest_filterwarnings_path)) {
        return .pytest_filterwarnings;
    }

    if (std.mem.eql(u8, qualified, python_warnings_catch_path)) return .catch_warnings;
    if (std.mem.eql(u8, qualified, python_warnings_filter_paths[0])) return .filterwarnings;
    if (std.mem.eql(u8, qualified, python_warnings_filter_paths[1])) return .simplefilter;
    return null;
}

fn literal_warning_filter_kind(context: *const Context, index: u32) ?WarningFilterKind {
    const tokens = context.tokens;

    assert(index < tokens.len);
    assert(tokens[index].kind == .identifier);

    const name = context.text(tokens[index]);

    if (std.mem.eql(u8, name, warning_catch_call)) return .catch_warnings;
    if (!scan.word_in(&warning_filter_calls, name)) return null;

    const multi_positional = std.mem.eql(u8, name, filterwarnings_word) and
        index >= 2 and
        tokens[index - 1].is_punctuation(.dot) and
        std.mem.eql(u8, context.text(tokens[index - 2]), mark_word);

    if (multi_positional) return .pytest_filterwarnings;
    if (std.mem.eql(u8, name, filterwarnings_word)) return .filterwarnings;
    return .simplefilter;
}

fn python_binding_of_token(context: *const Context, token: Token) ?Binding {
    assert(context.front.language == .python);
    assert(token.end() <= context.source.len);

    const bindings = context.front.bindings();
    const reference = bindings.reference_bound_named(token.span()) orelse return null;

    return switch (bindings.reference_at(reference).resolution) {
        .bound => |index| if (index < bindings.count()) bindings.at(index) else null,
        .builtin, .external, .maybe, .unresolved => null,
    };
}

fn python_bound_value(context: *const Context, node_index: u32) ?View {
    assert(context.front.language == .python);
    assert(node_index <= context.front.node_count());

    if (node_index >= context.front.node_count()) return null;

    const declaration = context.view(node_index).declaring_of().as_declaration() orelse
        return null;

    return declaration.value();
}

fn prepend_tail(buffer: *[import_path_max]u8, start: *usize, part: []const u8) bool {
    assert(start.* <= buffer.len);
    assert(part.len <= buffer.len);

    if (part.len == 0) return true;
    if (part.len > start.*) return false;

    start.* -= part.len;
    @memcpy(buffer[start.*..][0..part.len], part);

    return true;
}

fn python_dotted_path_start(context: *const Context, last: u32) ?u32 {
    const tokens = context.tokens;

    assert(context.front.language == .python);
    assert(last < tokens.len);

    var first = last;

    for (0..import_path_max) |_| {
        const dot = stream.significant_previous(tokens, first) orelse return first;
        if (!tokens[dot].is_punctuation(.dot)) return first;

        const segment = stream.significant_previous(tokens, dot) orelse return null;
        if (tokens[segment].kind != .identifier) return null;

        assert(segment < first);

        first = segment;
    }

    return null;
}

fn python_dotted_path_tokens(
    context: *const Context,
    tokens: []const Token,
    buffer: *[import_path_max]u8,
) ?DottedPath {
    assert(context.front.language == .python);
    assert(tokens.len <= context.tokens.len);

    var head: ?Token = null;
    var expect_dot = false;
    var length: usize = 0;

    for (tokens) |token| {
        if (!Token.is_significant(token.kind)) continue;

        if (head == null) {
            if (token.kind != .identifier) return null;

            head = token;
            expect_dot = true;

            continue;
        }

        if (expect_dot) {
            if (!token.is_punctuation(.dot)) return null;

            expect_dot = false;

            continue;
        }

        if (token.kind != .identifier) return null;

        const segment = context.text(token);
        if (length + 1 + segment.len > buffer.len) return null;

        buffer[length] = '.';
        @memcpy(buffer[length + 1 ..][0..segment.len], segment);
        length += 1 + segment.len;
        expect_dot = true;
    }

    const first = head orelse return null;
    if (!expect_dot) return null;

    return .{ .head = first, .tail = buffer[0..length] };
}

fn python_resolve_symbol_path(
    context: *const Context,
    head: Token,
    tail_initial: []const u8,
    buffer: *[import_path_max]u8,
) ?[]const u8 {
    assert(context.front.language == .python);
    assert(head.end() <= context.source.len);
    assert(tail_initial.len <= buffer.len);

    var current = head;
    var tail_buffer: [import_path_max]u8 = undefined;
    var tail_start: usize = import_path_max;

    if (!prepend_tail(&tail_buffer, &tail_start, tail_initial)) return null;

    for (0..alias_depth_max) |_| {
        const bound = python_binding_of_token(context, current) orelse return null;

        switch (bound.class) {
            .import => return python_import_qualified_name(
                context,
                bound.node,
                tail_buffer[tail_start..],
                buffer,
            ),
            .local, .constant => {
                const value = python_bound_value(context, bound.node) orelse return null;
                var part_buffer: [import_path_max]u8 = undefined;
                const dotted = python_dotted_path_tokens(
                    context,
                    context.tokens_in(value.span()),
                    &part_buffer,
                ) orelse return null;

                if (!prepend_tail(&tail_buffer, &tail_start, dotted.tail)) return null;
                if (dotted.head.offset == current.offset) return null;

                current = dotted.head;
            },
            else => return null,
        }
    }

    return null;
}

fn python_import_qualified_name(
    context: *const Context,
    node_index: u32,
    suffix: []const u8,
    buffer: *[import_path_max]u8,
) ?[]const u8 {
    assert(context.front.language == .python);
    assert(suffix.len <= buffer.len);

    if (node_index >= context.front.node_count()) return null;

    const alias_view = switch (context.view(node_index)) {
        .python => |held| held,
        else => return null,
    };

    if (alias_view.kind() != .alias) return null;

    const alias = alias_view.as_alias() orelse return null;
    const import_view = alias_view.parent() orelse return null;
    const import = import_view.as_import() orelse return null;
    if (import.level() > 0) return null;

    var length: u32 = 0;

    if (import_view.kind() == .import_from) {
        if (!python_append_module_segments(context.source, import_view, buffer, &length)) {
            return null;
        }
    }

    const root_only = import_view.kind() == .import and alias.asname_token() == null;

    if (!python_append_alias_segments(
        context.source,
        alias_view,
        alias.asname_token(),
        root_only,
        buffer,
        &length,
    )) return null;

    if (length == 0) return null;
    if (suffix.len > buffer.len - @as(usize, length)) return null;

    @memcpy(buffer[length..][0..suffix.len], suffix);
    length += @intCast(suffix.len);

    return buffer[0..length];
}

fn python_append_module_segments(
    source: []const u8,
    import_view: PythonView,
    buffer: *[import_path_max]u8,
    length: *u32,
) bool {
    assert(source.len <= std.math.maxInt(u32));
    assert(length.* <= buffer.len);
    assert(import_view.kind() == .import_from);

    var positions = import_view.positions();
    var started = false;

    for (0..import_view.raw.len + 1) |_| {
        const position = positions.next() orelse break;
        const kind = import_view.token_kind(position);
        if (kind == .import_keyword) break;

        if (kind == .from_keyword) {
            started = true;

            continue;
        }

        if (!started) continue;
        if (kind != .identifier) continue;

        const text = import_view.token_at(position).text(source);
        if (!append_dotted(buffer, length, text)) return false;
    }

    return true;
}

fn python_append_alias_segments(
    source: []const u8,
    alias_view: PythonView,
    asname: ?u32,
    root_only: bool,
    buffer: *[import_path_max]u8,
    length: *u32,
) bool {
    assert(source.len <= std.math.maxInt(u32));
    assert(length.* <= buffer.len);
    assert(alias_view.kind() == .alias);

    var identifiers = alias_view.positions_of(.identifier);

    for (0..alias_view.raw.len + 1) |_| {
        const position = identifiers.next() orelse break;

        if (asname) |held| {
            if (position >= held) break;
        }

        const text = alias_view.token_at(position).text(source);
        if (!append_dotted(buffer, length, text)) return false;
        if (root_only) break;
    }

    return true;
}

fn append_dotted(buffer: *[import_path_max]u8, length: *u32, segment: []const u8) bool {
    assert(length.* <= buffer.len);
    assert(segment.len > 0);

    const separator: u32 = @intFromBool(length.* > 0);
    const needed = @as(usize, separator) + segment.len;
    if (needed > buffer.len - @as(usize, length.*)) return false;

    if (separator == 1) {
        buffer[length.*] = '.';
        length.* += 1;
    }

    @memcpy(buffer[length.*..][0..segment.len], segment);
    length.* += @intCast(segment.len);

    return true;
}

fn call_ignores_warnings(
    context: *const Context,
    options: struct { close: u32, multi_positional: bool, open: u32, positional: bool },
) bool {
    assert(options.open < options.close);
    assert(options.close < context.tokens.len);

    const tokens = context.tokens;
    const first = options.open + 1;
    const last = @min(options.close, first + warning_filter_tokens_max);
    var argument_index: u32 = 0;
    var depth: u32 = 0;

    for (tokens[first..last], first..) |token, position| {
        const index: u32 = @intCast(position);

        assert(index < options.close);

        if (token.kind == .comment) continue;
        if (token.kind == .newline) continue;
        if (token.opens_a_group_or_block()) depth += 1;
        if (token.closes_a_group_or_block()) depth -|= 1;
        if (depth > 0) continue;

        if (token.is_punctuation(.comma)) {
            argument_index += 1;
            continue;
        }

        if (token.kind != .string) continue;
        if (!ignores(action_text(context, index))) continue;

        if (names_the_action(context, index)) return true;

        const previous = stream.significant_previous(tokens, index) orelse continue;
        const starts_argument = previous == options.open or tokens[previous].is_punctuation(.comma);
        if (!starts_argument) continue;
        if (options.multi_positional) return true;
        if (!options.positional) continue;
        if (argument_index == 0) return true;
    }

    return false;
}

fn action_text(context: *const Context, index: u32) []const u8 {
    assert(index < context.tokens.len);
    assert(context.tokens[index].kind == .string);

    const tokens = context.tokens;
    const written = context.text(tokens[index]);
    if (context.front.language != .python) return written;
    if (tokens[index].exact_kind(PythonKind) != .f_string_start) return written;
    if (index + 2 >= tokens.len) return "";
    if (tokens[index + 1].exact_kind(PythonKind) != .f_string_middle) return "";

    const literal = context.text(tokens[index + 1]);
    if (std.mem.findScalar(u8, literal, ':') != null) return literal;
    if (tokens[index + 2].exact_kind(PythonKind) == .f_string_end) return literal;
    return "";
}

fn names_the_action(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);
    assert(context.tokens[index].kind == .string);

    const tokens = context.tokens;
    const assign = stream.significant_previous(tokens, index) orelse return false;
    if (!tokens[assign].is_punctuation(.assign)) return false;

    const named = stream.significant_previous(tokens, assign) orelse return false;
    return std.mem.eql(u8, context.text(tokens[named]), action_keyword);
}

fn ignores(text: []const u8) bool {
    assert(text.len <= std.math.maxInt(u32));

    const value = unquoted_string(text);
    const colon = std.mem.findScalar(u8, value, ':') orelse value.len;
    const field = scan.trim_ascii(value[0..colon]);

    assert(colon <= value.len);

    if (field.len == 0) return false;
    return std.mem.startsWith(u8, ignore_word, field);
}

fn unquoted_string(text: []const u8) []const u8 {
    assert(text.len <= std.math.maxInt(u32));

    var start: usize = 0;

    for (0..2) |_| {
        if (start >= text.len) break;
        if (std.mem.findScalar(u8, python_string_prefixes, text[start]) == null) break;

        start += 1;
    }

    const body = body: {
        if (start >= text.len) break :body text;

        switch (text[start]) {
            '"', '\'' => break :body text[start..],
            else => break :body text,
        }
    };

    if (body.len >= 6) {
        const quote = body[0];

        switch (quote) {
            '"', '\'' => {
                const triple = body[1] == quote and body[2] == quote and
                    body[body.len - 1] == quote and
                    body[body.len - 2] == quote and
                    body[body.len - 3] == quote;

                if (triple) return body[3 .. body.len - 3];
            },
            else => {},
        }
    }

    return safety.unquoted(body);
}

fn on_type_only_import(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    const codes = context.conventions.unused_import_suppressions;
    const markers = context.conventions.type_checking_markers;

    if (codes.len == 0) return false;
    if (markers.len == 0) return false;
    if (!is_on_import(context, index)) return false;

    var frames = Frame.covering(context, index);
    var excluded_parent: ?u32 = null;

    for (0..context.front.node_count() + 1) |_| {
        const covering = frames.next() orelse break;

        if (covering.view == .python) {
            if (covering.view.python.kind() == .else_clause) {
                if (excluded_parent == null) {
                    excluded_parent = if (covering.view.parent()) |above| above.index() else null;
                }

                continue;
            }
        }

        if (excluded_parent) |skipped| {
            if (covering.view.index() == skipped) continue;
        }

        const opening = covering.frame.opening_line(context);
        if (positive_type_checking_header(opening, markers)) return true;
    }

    return false;
}

fn is_on_import(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);
    assert(context.tokens[index].end() <= context.source.len);

    const opens = stream.line_start_of_token(context.tokens, context.source, index);

    assert(opens <= index);

    if (context.tokens[opens].is_keyword(.import)) return true;

    const offset = context.tokens[index].offset;
    const line = context.line_of(offset);
    const until = @min(offset + 1, @as(u32, @intCast(context.source.len)));
    const begun = context.front.nodes_in(.import, .{ .length = until, .offset = 0 });
    if (begun.len == 0) return false;

    var held: ?View = context.view(begun[begun.len - 1]);

    for (0..context.front.node_count()) |_| {
        const import = held orelse return false;
        const span = import.span();
        if (offset <= span.end()) return true;

        if (span.length > 0) {
            if (context.line_of(span.end() - 1) == line) return true;
        }

        held = import.ancestor_of(.import);
    }

    return false;
}

fn positive_type_checking_header(opening: []const u8, markers: []const []const u8) bool {
    assert(opening.len <= std.math.maxInt(u32));
    assert(markers.len > 0);

    const trimmed = std.mem.trimStart(u8, opening, inline_whitespace);
    const conditional = std.mem.startsWith(u8, trimmed, "if ") or
        std.mem.startsWith(u8, trimmed, "if(") or
        std.mem.startsWith(u8, trimmed, "elif ") or
        std.mem.startsWith(u8, trimmed, "elif(");

    if (!conditional) return false;

    for (markers) |marker| {
        if (!scan.find_word(&.{ .haystack = trimmed, .name = marker })) continue;

        const at = scan.find(&.{ .haystack = trimmed, .needle = marker }) orelse continue;
        const before = trimmed[0..at];
        const after = trimmed[at + marker.len ..];

        if (scan.find_word(&.{ .haystack = before, .name = "not" })) continue;
        if (scan.find_word(&.{ .haystack = after, .name = "False" })) continue;

        return true;
    }

    return false;
}

fn marker_start(context: *const Context, offset: u32) u32 {
    assert(offset <= context.source.len);

    var start = offset;

    if (start > 0) {
        if (context.source[start - 1] == '!') start -= 1;
    }

    if (start > 0) {
        switch (context.source[start - 1]) {
            '#', '@' => start -= 1,
            else => {},
        }
    }

    assert(start <= offset);

    return start;
}

fn suppression_report(
    context: *const Context,
    sink: *Sink,
    suppression: *const Suppression,
) void {
    assert(suppression.start <= suppression.span.offset);

    const anchored = Span.between(.{ .start = suppression.start, .stop = suppression.span.end() });

    const end = suppression.end orelse {
        sink.report(anchored, suppression.text);

        return;
    };

    assert(suppression.span.end() <= end);
    assert(end <= context.source.len);

    const written = Span.between(.{ .start = suppression.start, .stop = end });

    sink.fix_begin("Remove the suppression", .unsafe, null);
    suppression_remove(context, sink, suppression, written);
    sink.report_fixed(anchored, suppression.text);
}

fn suppression_remove(
    context: *const Context,
    sink: *Sink,
    suppression: *const Suppression,
    written: Span,
) void {
    assert(suppression.start == written.offset);
    assert(written.end() <= context.source.len);

    if (suppression.arguments) |arguments| {
        suppressing_attributes_remove(context, sink, arguments);

        return;
    }

    if (context.front.language == .odin) {
        if (keeps_a_vet_check(context.span_text(written))) {
            vet_negations_remove(context, sink, written);

            return;
        }
    }

    if (suppression.alone) {
        sink.fix_edit(written, empty_statement);

        return;
    }

    const removal = removals.edit_of(context, written);

    sink.fix_edit(removal.span, removal.replacement);
}

fn suppressing_attributes_remove(
    context: *const Context,
    sink: *Sink,
    arguments: TokenBounds,
) void {
    assert(arguments.start <= arguments.end);
    assert(context.front.language == .rust);

    var suppressions: conditional_attributes.Suppressions = .init(context, arguments);

    for (context.tokens) |_| {
        const span = suppressions.next() orelse break;
        const removal = removals.edit_of(context, span);

        sink.fix_edit(removal.span, removal.replacement);
    }
}

fn vet_negations_remove(context: *const Context, sink: *Sink, tag: Span) void {
    assert(tag.end() <= context.source.len);
    assert(keeps_a_vet_check(context.span_text(tag)));

    const start = tag.offset + @as(u32, @intCast(odin_vet_prefix.len));
    const rest = context.source[start..tag.end()];
    var items = std.mem.tokenizeAny(u8, rest, odin_vet_separators);
    var keeps_one = false;
    var end_previous: u32 = 0;

    for (0..rest.len + 1) |_| {
        const item = items.next() orelse break;
        const item_end: u32 = @intCast(items.index);
        defer end_previous = item_end;

        if (!negates_a_vet_check(item)) {
            keeps_one = true;

            continue;
        }

        const after = std.mem.trimStart(u8, rest[item_end..], odin_vet_separators);
        const item_start = item_end - @as(u32, @intCast(item.len));
        const following: u32 = @intCast(rest.len - after.len);

        const removed: Span = if (keeps_one)
            .between(.{ .start = start + end_previous, .stop = start + item_end })
        else
            .between(.{ .start = start + item_start, .stop = start + following });

        sink.fix_edit(removed, "");
    }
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

test "a marker quoted inside a prose comment is no directive" {
    const python = "class Options:\n    def run(self):\n" ++
        "        # Warn about unused '# type: ignore' comments\n        self.warn = False\n" ++
        "        held = load()  # type: ignore[attr]\n" ++
        "        other = load()  # noqa: E501  # type: ignore\n";

    const typescript = "// @ts-ignore\nconst held = load();\n/* eslint-disable */\n";

    try expect_count(.python, python, 2);
    try expect_count(.typescript, typescript, 2);
}

test "a type only import suppression is quiet" {
    const indent: [23]u8 = @splat(' ');

    const source = "import typing as t\n\nif t.TYPE_CHECKING:\n" ++ indent ++
        "from x import Y  # noqa: F401\n";

    try testing.expect_quiet(@This(), .python, source);
}

test "a blanket suppression on a type only import is reported" {
    const indent: [23]u8 = @splat(' ');

    const source = "import typing as t\n\nif t.TYPE_CHECKING:\n" ++ indent ++
        "from x import Y  # noqa\n";

    try expect_count(.python, source, 1);
}

test "a conditional allow attribute is reported" {
    try expect_count(.rust, "#[cfg_attr(not(test), allow(dead_code))]\nfn f() {}\n", 1);
}

test "a conditional attribute without a suppressor is quiet" {
    const source = "#[cfg_attr(feature = \"serde\", derive(Serialize))]\nstruct Value {}\n";

    try testing.expect_quiet(@This(), .rust, source);
}

test "an unreasoned expect attribute is reported" {
    try expect_count(.rust, "#[expect(dead_code)]\nfn f() {}\n", 1);
}

test "a reasoned expect attribute is still reported" {
    const source = "#[expect(clippy::needless_range_loop, reason = \"the index is used\")]\n" ++
        "fn f() {}\n";

    try expect_count(.rust, source, 1);
}

test "a documented allow attribute is still reported" {
    const source = "/// The helper is kept for symmetry.\n#[allow(dead_code)]\nfn f() {}\n";

    try expect_count(.rust, source, 1);
}

test "a suppression comment with a reason is still reported" {
    try expect_count(.go, "package main\n\n//nolint:errcheck // legacy path\nfunc run() {}\n", 1);
}

test "a stack directive is not a suppression" {
    try testing.expect_quiet(@This(), .go, "package main\n\n//go:nosplit\nfunc run() {}\n");
}

test "a typescript nocheck comment is reported" {
    try expect_count(.typescript, "// @ts-nocheck\nfunction run() {}\n", 1);
}

test "a pylint disable comment is reported" {
    try expect_count(.python, "value = 1  # pylint: disable=invalid-name\n", 1);
}

test "a warnings filter that ignores is reported" {
    const source = "import warnings\n\nwarnings.filterwarnings(\"ignore\", category=Foo)\n";

    try expect_count(.python, source, 1);
}

test "a warnings filter that errors is quiet" {
    const source = "import warnings\n\nwarnings.simplefilter(\"error\")\n";

    try testing.expect_quiet(@This(), .python, source);
}

test "enabling runtime safety is quiet" {
    try testing.expect_quiet(@This(), .zig, "fn run() void {\n    @setRuntimeSafety(true);\n}\n");
}

test "disabling runtime safety is reported" {
    try expect_count(.zig, "fn run() void {\n    @setRuntimeSafety(false);\n}\n", 1);
}

test "an expect attribute with an unqualified lint is reported" {
    try expect_count(.rust, "#[expect(dead_code, reason = \"kept for symmetry\")]\nfn f() {}\n", 1);
}

test "an allow attribute is reported" {
    try expect_count(.rust, "#[allow(dead_code)]\nfn f() {}\n", 1);
}

test "a noqa comment is reported" {
    try expect_count(.python, "value = 1  # noqa\n", 1);
}

test "a suppression comment is deleted through the end of the line" {
    try testing.expect_fixed(
        @This(),
        .go,
        &.{
            .expected = "value := 1\n",
            .source = "value := 1  //nolint\n",
        },
        .unsafe,
    );
}

test "a directive after prose in one comment is deleted alone" {
    const source = "def f():\n    # A note on the value  # noqa: RUF003\n    return 1\n";
    const fixed = "def f():\n    # A note on the value\n    return 1\n";
    const whole = "def f():\n    return 1  # noqa: E501  # type: ignore\n";

    try testing.expect_fixed(@This(), .python, &.{ .expected = fixed, .source = source }, .unsafe);

    try testing.expect_fixed(
        @This(),
        .python,
        &.{ .expected = "def f():\n    return 1\n", .source = whole },
        .unsafe,
    );
}

test "a suppression attribute is deleted with its marker" {
    const source = "#[allow(dead_code)]\nfn helper() {}\n";

    try testing.expect_fixed(
        @This(),
        .rust,
        &.{ .expected = "fn helper() {}\n", .source = source },
        .unsafe,
    );
}

test "a zig safety call is deleted with its marker" {
    try testing.expect_fixed(
        @This(),
        .zig,
        &.{
            .expected = "fn helper() void {}\n",
            .source = "fn helper() void {\n    @setRuntimeSafety(false);\n}\n",
        },
        .unsafe,
    );
}

const inline_attribute = "struct Marker(#[allow(dead_code)] *mut ());\n";
const heading_attribute = "#[allow(dead_code)] fn helper() {}\n";

const spanning_attribute = "#![allow(\n    clippy::cognitive_complexity,\n" ++
    "    clippy::large_enum_variant,\n)]\n\nfn helper() {}\n";

const spanning_filter = "import warnings\n\nwith warnings.catch_warnings():\n" ++
    "    warnings.filterwarnings(\n        \"ignore\", category=UserWarning\n    )\n    run()\n";

const lone_filter = "import warnings\n\nwith warnings.catch_warnings():\n" ++
    "    warnings.simplefilter(\"ignore\")\nrun()\n";

const lone_inline_filter = "import warnings\n\n" ++
    "with warnings.catch_warnings(): warnings.simplefilter(\"ignore\")\nrun()\n";

const bounds_check_directive = "package main\n\ntotal :: proc(values: []int) -> int {\n" ++
    "    sum := 0\n    #no_bounds_check for value in values {\n        sum += value\n    }\n" ++
    "    return sum\n}\n";

test "an inline attribute is deleted without the code after it" {
    const expected = "struct Marker(*mut ());\n";

    try expect_count(.rust, inline_attribute, 1);

    try testing.expect_fixed(
        @This(),
        .rust,
        &.{ .expected = expected, .source = inline_attribute },
        .unsafe,
    );
}

test "an attribute heading an item on its line keeps the item" {
    try expect_count(.rust, heading_attribute, 1);

    try testing.expect_fixed(
        @This(),
        .rust,
        &.{ .expected = "fn helper() {}\n", .source = heading_attribute },
        .unsafe,
    );
}

test "an attribute spanning lines is deleted whole" {
    try expect_count(.rust, spanning_attribute, 1);

    try testing.expect_fixed(
        @This(),
        .rust,
        &.{ .expected = "fn helper() {}\n", .source = spanning_attribute },
        .unsafe,
    );
}

test "a warnings filter spanning lines is deleted whole" {
    const expected = "import warnings\n\nwith warnings.catch_warnings():\n    run()\n";

    try expect_count(.python, spanning_filter, 1);

    try testing.expect_fixed(
        @This(),
        .python,
        &.{ .expected = expected, .source = spanning_filter },
        .unsafe,
    );
}

test "a warnings filter alone in its block leaves the block a statement" {
    const expected = "import warnings\n\nwith warnings.catch_warnings():\n    pass\nrun()\n";

    try expect_count(.python, lone_filter, 1);

    try testing.expect_fixed(
        @This(),
        .python,
        &.{ .expected = expected, .source = lone_filter },
        .unsafe,
    );
}

test "a warnings filter that is no whole statement reports without a fix" {
    const assigned = "import warnings\n\nresult = warnings.simplefilter(\"ignore\")\n";

    try expect_count(.python, lone_inline_filter, 1);
    try expect_count(.python, assigned, 1);

    try testing.expect_fixed(
        @This(),
        .python,
        &.{ .expected = lone_inline_filter, .source = lone_inline_filter },
        .unsafe,
    );

    try testing.expect_fixed(
        @This(),
        .python,
        &.{ .expected = assigned, .source = assigned },
        .unsafe,
    );
}

test "a bounds check directive is deleted without the loop it heads" {
    const expected = "package main\n\ntotal :: proc(values: []int) -> int {\n" ++
        "    sum := 0\n    for value in values {\n        sum += value\n    }\n" ++
        "    return sum\n}\n";

    try expect_count(.odin, bounds_check_directive, 1);

    try testing.expect_fixed(
        @This(),
        .odin,
        &.{ .expected = expected, .source = bounds_check_directive },
        .unsafe,
    );
}

test "a removed suppression leaves the delimiters balanced" {
    const gpa = std.testing.allocator;

    const cases = [_]struct { Language, []const u8 }{
        .{ .rust, inline_attribute },
        .{ .rust, heading_attribute },
        .{ .rust, spanning_attribute },
        .{ .python, spanning_filter },
        .{ .python, lone_filter },
        .{ .odin, bounds_check_directive },
    };

    for (cases) |case| {
        const language, const source = case;

        assert(scan.balanced(source));

        const fixed = try testing.fixed_once(@This(), language, source, .unsafe);
        defer gpa.free(fixed);

        try std.testing.expect(!std.mem.eql(u8, fixed, source));
        try std.testing.expect(scan.balanced(fixed));
    }
}

test "a line reports only its first suppression" {
    const mixed = "fn run() void {\n    @setRuntimeSafety(false); // NOSONAR\n}\n";
    const doubled = "fn run() void {\n    @setRuntimeSafety(false); @setRuntimeSafety(false);\n}\n";
    const attributed = "#[allow(dead_code)] #[allow(unused)]\nfn helper() {}\n";

    try testing.expect_anchors(@This(), .zig, mixed, &.{.{ 2, 5 }});
    try testing.expect_anchors(@This(), .zig, doubled, &.{.{ 2, 5 }});
    try testing.expect_anchors(@This(), .rust, attributed, &.{.{ 1, 1 }});
}

test "a python suppression reads every spelling its checker reads" {
    const reported = [_][]const u8{
        "t = 6  # ruff: noqa: E501\n",
        "# ruff: noqa\nimport os\n",
        "# ruff:noqa\nimport os\n",
        "# ruff: NOQA\nimport os\n",
        "q = 9  # NOQA\n",
        "q = 9  # NoQa: E501\n",
        "s = 7  # pylint:disable=foo\n",
        "s = 7  # pylint:   disable=foo\n",
        "u = 1  # type:  ignore[attr-defined]\n",
        "# flake8: noqa\nimport os\n",
        "# FLAKE8: NOQA\nimport os\n",
    };

    const quiet = [_][]const u8{
        "# RUFF: noqa\nimport os\n",
        "s = 7  # PYLINT: DISABLE=foo\n",
        "u = 1  # TYPE: IGNORE\n",
    };

    for (reported) |source| {
        try expect_count(.python, source, 1);
    }

    for (quiet) |source| {
        try testing.expect_quiet(@This(), .python, source);
    }
}

test "a python type checker suppression is reported" {
    const reported = [_][]const u8{
        "x = f()  # pyre-ignore\n",
        "x = f()  # pyre-ignore[6]\n",
        "x = f()  # pyre-fixme[6]: reason\n",
        "x = f()  # PYRE-IGNORE\n",
        "# pyre-ignore-all-errors\nx = 1\n",
        "x = f()  # pyrefly: ignore\n",
        "x = f()  # pyrefly:ignore[bad-assignment]\n",
        "# pyrefly: ignore-errors\nx = 1\n",
        "x = f()  # ty: ignore[unresolved-reference]\n",
        "# mypy: disable-error-code=\"attr-defined\"\nx = 1\n",
    };

    const quiet = [_][]const u8{
        "x = f()  # PYREFLY: IGNORE\n",
        "x = f()  # TY: IGNORE\n",
        "x = f()  # pretty: ignore the noise\n",
    };

    for (reported) |source| {
        try expect_count(.python, source, 1);
    }

    for (quiet) |source| {
        try testing.expect_quiet(@This(), .python, source);
    }
}

test "a warnings filter reports by the action it names" {
    const reported = [_][]const u8{
        "import pytest\n\n\n@pytest.mark.filterwarnings(\"ignore::DeprecationWarning\")\n" ++
            "def test_run():\n    pass\n",
        "import pytest\n\npytestmark = pytest.mark.filterwarnings(\"ignore:.*:UserWarning\")\n",
        "import warnings\n\nwith warnings.catch_warnings(action=\"ignore\"):\n    run()\n",
        "import warnings\n\nwith warnings.catch_warnings(record=True, action=\"ignore\"):\n" ++
            "    run()\n",
        "import warnings\n\nwarnings.simplefilter(action=\"ignore\")\n",
    };

    const quiet = [_][]const u8{
        "import warnings\n\nwith warnings.catch_warnings(record=True):\n    run()\n",
        "import warnings\n\nwarnings.filterwarnings(\"error\", message=\"ignore\")\n",
        "import pytest\n\npytestmark = pytest.mark.filterwarnings(\"error::UserWarning\")\n",
    };

    for (reported) |source| {
        try expect_count(.python, source, 1);
    }

    for (quiet) |source| {
        try testing.expect_quiet(@This(), .python, source);
    }
}

test "a warnings name bound to another call is no filter" {
    const source = "from warnings import filterwarnings\n\nfilterwarnings = make(\"ignore\")\n";

    try testing.expect_quiet(@This(), .python, source);
}

test "runtime safety reports unless its argument is the literal true" {
    const reported = [_][]const u8{
        "fn run() void {\n    @setRuntimeSafety(!true);\n}\n",
        "fn run() void {\n    @setRuntimeSafety(comptime false);\n}\n",
        "const off = false;\n\nfn run() void {\n    @setRuntimeSafety(off);\n}\n",
        "const builtin = @import(\"builtin\");\n\nfn run() void {\n" ++
            "    @setRuntimeSafety(builtin." ++ "mode == .Debug);\n}\n",
        "const builtin = @import(\"builtin\");\n\nfn run() void {\n" ++
            "    @setRuntimeSafety(builtin.is_test);\n}\n",
    };

    for (reported) |source| {
        try expect_count(.zig, source, 1);
    }
}

test "runtime safety kept with a trailing comma or a comment is quiet" {
    const trailing = "fn walk() void {\n    @setRuntimeSafety(\n        true,\n    );\n}\n";

    const commented = "fn run() void {\n    @setRuntimeSafety(\n" ++
        "        true, // keep the checks\n    );\n}\n";

    try testing.expect_quiet(@This(), .zig, commented);
    try testing.expect_quiet(@This(), .zig, trailing);
}

test "a python extra checker switch or no_type_check decorator is reported" {
    const reported = [_][]const u8{
        "import os  # ruff: ignore[F401]\n",
        "# ruff: disable[F401]\nimport os\n",
        "# pylint: skip-file\nx = 1\n",
        "# pytype: skip-file\nx = 1\n",
        "# pyright: reportMissingImports=false\nimport vendor\n",
        "# pyright: reportUnusedImport=none\nimport os\n",
        "# mypy: allow-untyped-defs, allow-untyped-calls\ndef f(x):\n    return x\n",
        "# mypy: disallow-untyped-defs=false\ndef f(x):\n    return x\n",
        "from typing import no_type_check\n\n\n@no_type_check\ndef f(x):\n    return x\n",
        "import typing\n\n\n@typing.no_type_check\ndef f(x):\n    return x\n",
    };

    const quiet = [_][]const u8{
        "# pyright: strict\nx = 1\n",
        "# pyright: reportMissingImports=error\nx = 1\n",
        "# mypy: strict\nx = 1\n",
        "# mypy: disallow-untyped-defs\nx = 1\n",
        "result = a @ no_type_check\n",
    };

    for (reported) |source| {
        try expect_count(.python, source, 1);
    }

    for (quiet) |source| {
        try testing.expect_quiet(@This(), .python, source);
    }
}

test "a python raw string, commented, or multi-filter warnings mark is reported" {
    const reported = [_][]const u8{
        "import pytest\n\n\n" ++
            "@pytest.mark.filterwarnings(r\"ignore:the \\w+ is old:DeprecationWarning\")\n" ++
            "def test_run():\n    pass\n",
        "import pytest\n\n\n" ++
            "@pytest.mark.filterwarnings(\n    # keep old api quiet\n" ++
            "    \"ignore::DeprecationWarning\",\n)\ndef test_run():\n    pass\n",
        "import pytest\n\n\n" ++
            "@pytest.mark.filterwarnings(" ++
            "\"error::UserWarning\", \"ignore::DeprecationWarning\")\n" ++
            "def test_run():\n    pass\n",
    };

    const quiet = [_][]const u8{
        "import warnings\n\nwarnings.filterwarnings(\"error\", \"ignore\")\n",
        "import pytest\n\n\n" ++
            "@pytest.mark.filterwarnings(" ++
            "\"error::UserWarning\", \"default::DeprecationWarning\")\n" ++
            "def test_run():\n    pass\n",
    };

    for (reported) |source| {
        try expect_count(.python, source, 1);
    }

    for (quiet) |source| {
        try testing.expect_quiet(@This(), .python, source);
    }
}

test "a type checking f401 exemption covers only f401 and positive blocks" {
    const quiet = [_][]const u8{
        "from typing import TYPE_CHECKING\n\nif TYPE_CHECKING:\n" ++
            "    from vendor import Client  # noqa:F401\n",
        "from typing import TYPE_CHECKING\n\nif TYPE_CHECKING:\n" ++
            "    from vendor import (\n        Client,  # noqa: F401\n    )\n",
    };

    const reported = [_][]const u8{
        "from typing import TYPE_CHECKING\n\nif TYPE_CHECKING:\n" ++
            "    from vendor import Client  # noqa: F401  # type: ignore\n",
        "from typing import TYPE_CHECKING\n\nif TYPE_CHECKING:\n" ++
            "    from vendor import Client  # noqa: F401, E501\n",
        "from typing import TYPE_CHECKING\n\nif not TYPE_CHECKING:\n" ++
            "    from vendor import Client  # noqa: F401\n",
        "from typing import TYPE_CHECKING\n\nif TYPE_CHECKING:\n    pass\nelse:\n" ++
            "    from vendor import Client  # noqa: F401\n",
    };

    for (quiet) |source| {
        try testing.expect_quiet(@This(), .python, source);
    }

    for (reported) |source| {
        try expect_count(.python, source, 1);
    }

    const mixed_source = "from typing import TYPE_CHECKING\n\nif TYPE_CHECKING:\n" ++
        "    from vendor import Client  # noqa: F401  # type: ignore\n";

    const mixed_expected = "from typing import TYPE_CHECKING\n\nif TYPE_CHECKING:\n" ++
        "    from vendor import Client  # noqa: F401\n";

    try testing.expect_fixed(
        @This(),
        .python,
        &.{ .expected = mixed_expected, .source = mixed_source },
        .unsafe,
    );
}

test "a python marker requires a word boundary after its text" {
    const quiet = [_][]const u8{
        "kind = \"module\"  # type: ignored by the loader\n",
        "value = 1  # pylint: disabled for the demo\n",
        "value = 1  # pyright: ignored here\n",
    };

    const reported = [_][]const u8{
        "value = 1  # type: ignore[attr-defined]\n",
        "value = 1  # type: ignore-me\n",
    };

    for (quiet) |source| {
        try testing.expect_quiet(@This(), .python, source);
    }

    for (reported) |source| {
        try expect_count(.python, source, 1);
    }
}

test "a python warnings filter or no_type_check reports under a renamed import" {
    const reported = [_][]const u8{
        "from warnings import filterwarnings as fw\n\nfw(\"ignore\")\n",
        "from warnings import simplefilter as sf\n\nsf(\"ignore\")\n",
        "from warnings import catch_warnings as cw\n\nwith cw(action=\"ignore\"):\n    run()\n",
        "import warnings as w\n\nw.filterwarnings(\"ignore\")\n",
        "import warnings as w\n\nw.simplefilter(\"ignore\")\n",
        "import warnings as w\n\nwith w.catch_warnings(action=\"ignore\"):\n    run()\n",
        "from typing import no_type_check as ntc\n\n\n@ntc\ndef f(x):\n    return x\n",
        "import typing as t\n\n\n@t.no_type_check\ndef f(x):\n    return x\n",
        "from typing_extensions import no_type_check as ntc\n\n\n@ntc\ndef f(x):\n    return x\n",
        "from pytest import mark as m\n\n\n" ++
            "@m.filterwarnings(\"error::UserWarning\", \"ignore::DeprecationWarning\")\n" ++
            "def test_run():\n    pass\n",
        "import pytest as pt\n\n\n" ++
            "@pt.mark.filterwarnings(\"ignore::DeprecationWarning\")\n" ++
            "def test_run():\n    pass\n",
    };

    const quiet = [_][]const u8{
        "from warnings import filterwarnings as fw\n\nfw(\"error\")\n",
        "from warnings import simplefilter as sf\n\nsf(\"error\")\n",
        "from warnings import catch_warnings as cw\n\nwith cw(record=True):\n    run()\n",
        "from mymod import filterwarnings as fw\n\nfw(\"ignore\")\n",
        "from mymod import simplefilter as sf\n\nsf(\"ignore\")\n",
        "import mymod as w\n\nw.filterwarnings(\"ignore\")\n",
        "from mymod import no_type_check as ntc\n\n\n@ntc\ndef f(x):\n    return x\n",
        "import mymod as t\n\n\n@t.no_type_check\ndef f(x):\n    return x\n",
    };

    for (reported) |source| {
        try expect_count(.python, source, 1);
    }

    for (quiet) |source| {
        try testing.expect_quiet(@This(), .python, source);
    }
}

test "runtime safety kept through literal boolean expressions is quiet" {
    const quiet = [_][]const u8{
        "fn run() void {\n    @setRuntimeSafety((true));\n}\n",
        "fn run() void {\n    @setRuntimeSafety(((true)));\n}\n",
        "fn run() void {\n    @setRuntimeSafety(comptime true);\n}\n",
        "fn run() void {\n    @setRuntimeSafety(!false);\n}\n",
        "fn run() void {\n    @setRuntimeSafety(!(false));\n}\n",
        "fn run() void {\n    @setRuntimeSafety(comptime !false);\n}\n",
        "fn run() void {\n    @setRuntimeSafety(!!true);\n}\n",
        "fn run() void {\n    @setRuntimeSafety((comptime (!false)),);\n}\n",
        "fn run() void {\n    @setRuntimeSafety(true and true);\n}\n",
        "fn run() void {\n    @setRuntimeSafety(true or false);\n}\n",
        "fn run() void {\n    @setRuntimeSafety((true) and (true));\n}\n",
        "fn run() void {\n    @setRuntimeSafety(true or false and false);\n}\n",
        "fn run() void {\n    @setRuntimeSafety(false and true or true);\n}\n",
        "fn run() void {\n    @setRuntimeSafety(!(false and true));\n}\n",
        "fn run() void {\n    @setRuntimeSafety(!false and comptime true);\n}\n",
    };

    const reported = [_][]const u8{
        "fn run() void {\n    @setRuntimeSafety((false));\n}\n",
        "fn run() void {\n    @setRuntimeSafety(!(true));\n}\n",
        "fn run() void {\n    @setRuntimeSafety(!!false);\n}\n",
        "fn run() void {\n    @setRuntimeSafety(comptime !true);\n}\n",
        "fn run() void {\n    @setRuntimeSafety(true and false);\n}\n",
        "fn run() void {\n    @setRuntimeSafety(false or false);\n}\n",
        "fn run() void {\n    @setRuntimeSafety(false and (true or true));\n}\n",
        "fn run() void {\n    @setRuntimeSafety(!(true or false));\n}\n",
        "fn run() void {\n    @setRuntimeSafety(!false == true);\n}\n",
        "fn run() void {\n    @setRuntimeSafety(true or flag);\n}\n",
    };

    for (quiet) |source| {
        try testing.expect_quiet(@This(), .zig, source);
    }

    for (reported) |source| {
        try expect_count(.zig, source, 1);
    }
}

test "a standalone statement deletion removes its line" {
    const cases = [_]struct { expected: []const u8, source: []const u8 }{
        .{
            .expected = "fn memset() void {\n    return;\n}\n",
            .source = "fn memset() void {\n    @setRuntimeSafety(false);\n\n    return;\n}\n",
        },
        .{
            .expected = "fn f() void {\n    a();\n\n    b();\n}\n",
            .source = "fn f() void {\n    a();\n\n    @setRuntimeSafety(false);\n\n    b();\n}\n",
        },
        .{
            .expected = "fn f() void {\n    a();\n}\n",
            .source = "fn f() void {\n    a();\n\n    @setRuntimeSafety(false);\n}\n",
        },
        .{
            .expected = "fn f() void {}\n",
            .source = "fn f() void {\n    @setRuntimeSafety(false);\n}\n",
        },
        .{
            .expected = "fn f() void { // Note\n    a();\n}\n",
            .source = "fn f() void { // Note\n    @setRuntimeSafety(false);\n\n    a();\n}\n",
        },
        .{
            .expected = "fn f() void { // Note\n}\n",
            .source = "fn f() void { // Note\n    @setRuntimeSafety(false);\n}\n",
        },
        .{
            .expected = "fn f() void {\n    // Note\n\n    a();\n}\n",
            .source = "fn f() void {\n    // Note\n    @setRuntimeSafety(false);\n\n    a();\n}\n",
        },
        .{
            .expected = "fn f() void {\r\n    a();\r\n}\r\n",
            .source = "fn f() void {\r\n    @setRuntimeSafety(false);\r\n\r\n    a();\r\n}\r\n",
        },
        .{
            .expected = "fn f() void {\n    a();\n}\n",
            .source = "fn f() void {\n    @setRuntimeSafety(false);\n    // NOSONAR\n\n" ++
                "    // NOSONAR\n\n    a();\n}\n",
        },
        .{
            .expected = "const a = .{\n    1,\n    2,\n};\n",
            .source = "const a = .{\n    // NOSONAR\n\n    1,\n    2,\n\n    // NOSONAR\n};\n",
        },
        .{
            .expected = "const a = b();\n",
            .source = "// NOSONAR\n\nconst a = b(\n    // NOSONAR\n);\n\n// NOSONAR\n",
        },
    };

    for (cases) |held| {
        try testing.expect_fixed(
            @This(),
            .zig,
            &.{ .expected = held.expected, .source = held.source },
            .unsafe,
        );
    }
}

test "a python deletion leaves the blank lines its formatter wants" {
    const filter = "    warnings.simplefilter(\"ignore\")\n";
    const block = "import warnings\n\nwith warnings.catch_warnings():\n";

    const cases = [_]struct { expected: []const u8, source: []const u8 }{
        .{ .expected = block ++ "    run()\n", .source = block ++ filter ++ "    run()\n" },
        .{ .expected = block ++ "    run()\n", .source = block ++ filter ++ "\n    run()\n" },
        .{
            .expected = block ++ "    run()\n",
            .source = block ++ "    run()\n\n" ++ filter,
        },
        .{
            .expected = block ++ "    run()\n\n    stop()\n",
            .source = block ++ "    run()\n\n" ++ filter ++ "\n    stop()\n",
        },
        .{
            .expected = block ++ "    run()\n\nstop()\n",
            .source = block ++ "    run()\n\n" ++ filter ++ "\nstop()\n",
        },
        .{
            .expected = block ++ "\n    def run():\n        stop()\n",
            .source = block ++ filter ++ "\n    def run():\n        stop()\n",
        },
        .{
            .expected = block ++ "\n    async def run():\n        stop()\n",
            .source = block ++ filter ++ "\n    async def run():\n        stop()\n",
        },
        .{
            .expected = block ++ "    async with run():\n        stop()\n",
            .source = block ++ filter ++ "\n    async with run():\n        stop()\n",
        },
        .{
            .expected = "class Held(\n    Base,\n):\n    def run(self):\n        stop()\n",
            .source = "class Held(\n    Base,\n):\n    # pylint: disable=no-self-use\n\n" ++
                "    def run(self):\n        stop()\n",
        },
        .{
            .expected = "import os\n\nvalue = {}\n",
            .source = "# flake8: noqa\n# pylint: disable=invalid-name\n# mypy: ignore-errors\n\n" ++
                "import os\n\nvalue = {\n    # noqa\n}\n\n\n# pylint: disable=all\n",
        },
        .{
            .expected = "def run():\n    stop()\n\n\nrun()\n",
            .source = "def run():\n    stop()\n\n\n# pylint: disable=all\n\nrun()\n",
        },
    };

    for (cases) |held| {
        try testing.expect_fixed(
            @This(),
            .python,
            &.{ .expected = held.expected, .source = held.source },
            .unsafe,
        );
    }
}

test "a typescript @ suppression fix deletes the whole comment including its opener" {
    const line_source = "// @ts-ignore\nconst x = 1;\n";
    const line_expected = "const x = 1;\n";
    const trailing_source = "x; // @ts-expect-error\n";
    const trailing_expected = "x;\n";
    const block_source = "/* @ts-ignore */\nconst x = 1;\n";
    const doc_source = "/** @ts-ignore */\nconst x = 1;\n";
    const multiline_source = "/*\n @ts-ignore */\nconst x = 1;\n";

    try testing.expect_fixed(
        @This(),
        .typescript,
        &.{ .expected = line_expected, .source = line_source },
        .unsafe,
    );

    try testing.expect_fixed(
        @This(),
        .typescript,
        &.{ .expected = trailing_expected, .source = trailing_source },
        .unsafe,
    );

    try testing.expect_fixed(
        @This(),
        .typescript,
        &.{ .expected = line_expected, .source = block_source },
        .unsafe,
    );

    try testing.expect_fixed(
        @This(),
        .typescript,
        &.{ .expected = line_expected, .source = doc_source },
        .unsafe,
    );

    try testing.expect_fixed(
        @This(),
        .typescript,
        &.{ .expected = line_expected, .source = multiline_source },
        .unsafe,
    );
}

test "a javascript multiline suppression fix keeps a line break between separated tokens" {
    const return_source = "function f(x) {\n    return /* eslint-disable\n */ x;\n}\n";
    const return_expected = "function f(x) {\n    return\nx;\n}\n";
    const update_source = "a /* eslint-disable\n */ ++b;\n";
    const update_expected = "a\n++b;\n";
    const async_source = "async /* eslint-disable\n */ function f() {}\n";
    const async_expected = "async\nfunction f() {}\n";

    try testing.expect_fixed(
        @This(),
        .javascript,
        &.{ .expected = return_expected, .source = return_source },
        .unsafe,
    );

    try testing.expect_fixed(
        @This(),
        .javascript,
        &.{ .expected = update_expected, .source = update_source },
        .unsafe,
    );

    try testing.expect_fixed(
        @This(),
        .javascript,
        &.{ .expected = async_expected, .source = async_source },
        .unsafe,
    );
}

test "javascript oxlint, flow, eslint rule-off, jshint, jscs, deno, and noinspection report" {
    const reported = [_][]const u8{
        "// oxlint-disable-next-line prefer-template\nconst a = 1;\n",
        "// oxlint-disable no-debugger\ndebugger;\n",
        "// oxlint-disable\ndebugger;\n",
        "/* oxlint-disable no-console */\nconst a = 1;\n",
        "// $FlowFixMe[cannot-write]\nconst a = 1;\n",
        "// $FlowIgnore\nconst a = 1;\n",
        "// $FlowExpectedError\nconst a = 1;\n",
        "// $FlowIssue\nconst a = 1;\n",
        "/*eslint consistent-return:0*/\nconst a = 1;\n",
        "/* eslint no-console: \"off\" -- logging */\nconst a = 1;\n",
        "/* eslint no-console: ['off', { allow: ['warn'] }] */\nconst a = 1;\n",
        "/* eslint no-console: off */\nconst a = 1;\n",
        "/* eslint no-console:off -- CLI */\nconst a = 1;\n",
        "/* eslint a: 1, no-console: off */\nconst a = 1;\n",
        "/* eslint no-console: [off, \"double\"] */\nconst a = 1;\n",
        "/* eslint eqeqeq: 0, curly: 2 */\nconst a = 1;\n",
        "/* jshint -W117 */\nconst a = 1;\n",
        "const a = 1; // jshint ignore:line\n",
        "/* jscs:disable */\nconst a = 1;\n",
        "// deno-lint-ignore no-explicit-any\nconst a = 1;\n",
        "// deno-lint-ignore-file\nconst a = 1;\n",
        "// noinspection JSUnusedGlobalSymbols\nconst a = 1;\n",
    };

    const quiet = [_][]const u8{
        "/* eslint no-console: \"warn\" */\nconst a = 1;\n",
        "/* eslint no-console: \"error\" */\nconst a = 1;\n",
        "/* eslint no-console: warn */\nconst a = 1;\n",
        "/* eslint no-console: error */\nconst a = 1;\n",
        "/* eslint no-console: 1 */\nconst a = 1;\n",
        "/* eslint no-console: 2 */\nconst a = 1;\n",
        "/* eslint no-console: offline */\nconst a = 1;\n",
        "/* eslint no-console: [\"error\", { allow: [\"warn\"] }] */\nconst a = 1;\n",
        "/* jshint esversion: 6 */\nconst a = 1;\n",
        "/* jscs:enable */\nconst a = 1;\n",
        "// oxlint-disabled no-debugger\ndebugger;\n",
    };

    for (reported) |source| try expect_count(.javascript, source, 1);
    for (quiet) |source| try testing.expect_quiet(@This(), .javascript, source);
}

test "typescript comment directives match tsc single-line and block last-line forms" {
    const reported = [_][]const u8{
        "/*\n// @ts-ignore */\nlet a: number = \"x\";\n",
        "/*// @ts-ignore */\nlet a: number = \"x\";\n",
        "/*\n/// @ts-ignore */\nlet a: number = \"x\";\n",
        "/*\n      // @ts-ignore */ /* prettier-ignore */\nlet a = 1;\n",
        "// @ts-ignore-next\nlet a: number = \"x\";\n",
        "// @ts-ignored\nlet a = 1;\n",
        "/// @ts-ignore\nlet a: number = \"x\";\n",
        "/// @ts-expect-error\nlet a: number = \"x\";\n",
    };

    const quiet = [_][]const u8{
        "// mention @ts-ignore in prose\nlet a = 1;\n",
        "// `@ts-ignore`\nlet a = 1;\n",
        "/* * @ts-ignore */\nlet a = 1;\n",
        "//// @ts-ignore\nlet a = 1;\n",
    };

    for (reported) |source| try expect_count(.typescript, source, 1);
    for (quiet) |source| try testing.expect_quiet(@This(), .typescript, source);
}

test "a javascript comment that no checker reads as a directive stays quiet" {
    const quiet = [_][]const u8{
        "// `// @ts-ignore` only covers the line\nconst a = 1;\n",
        "//   // @ts-expect-error should fail\nconst a = 1;\n",
        "//     // biome-ignore lint: bug\nconst a = 1;\n",
        "// TODO remove @ts-ignore when fixed\nconst a = 1;\n",
        "/* see @ts-ignore here */\nconst a = 1;\n",
        "/**\n * Avoid @ts-ignore in this module.\n */\nconst a = 1;\n",
        "// eslint-disable-next-lined no-fallthrough\nconst a = 1;\n",
        "// eslint-disable-next-line-no-fallthrough\nconst a = 1;\n",
        "// eslint-disable jsx-a11y/anchor-is-valid\nconst a = 1;\n",
        "const a = 1;\n// @ts-nocheck\n",
    };

    for (quiet) |source| try testing.expect_quiet(@This(), .typescript, source);
}

test "removing a javascript suppression block with unicode line terminators keeps a line break" {
    const source = "let a = 1 /* eslint-disable\u{2028} */ let b = 2\n";
    const expected = "let a = 1\nlet b = 2\n";

    try testing.expect_fixed(
        @This(),
        .javascript,
        &.{ .expected = expected, .source = source },
        .unsafe,
    );
}

test "rust multiline, spaced, and nested cfg_attr suppressions report and fix cleanly" {
    const multiline =
        "#[cfg_attr(\n" ++
        "    not(feature = \"serialize\"),\n" ++
        "    expect(dead_code, reason = \"used with serialize\")\n" ++
        ")]\n" ++
        "struct Loader {}\n";

    const spaced = "#[cfg_attr(test, allow (unused))]\nfn helper() {}\n";
    const nested = "#[cfg_attr(a, cfg_attr(b, allow(dead_code)))]\nfn helper() {}\n";
    const multiple = "#[cfg_attr(test, derive(Debug), expect(unused))]\nstruct Box;\n";

    const quiet =
        "#[cfg_attr(\n" ++
        "    feature = \"allow(dead_code)\",\n" ++
        "    derive(Serialize)\n" ++
        ")]\n" ++
        "struct Value {}\n" ++
        "#[cfg_attr(test, doc = \"allow(dead_code)\")]\n" ++
        "fn documented() {}\n" ++
        "#[cfg_attr(test, /* allow(dead_code) */ derive(Debug))]\n" ++
        "struct Commented;\n";

    try expect_count(.rust, multiline, 1);
    try expect_count(.rust, spaced, 1);
    try expect_count(.rust, nested, 1);
    try expect_count(.rust, multiple, 1);
    try testing.expect_quiet(@This(), .rust, quiet);

    try testing.expect_fixed(
        @This(),
        .rust,
        &.{ .expected = "struct Loader {}\n", .source = multiline },
        .unsafe,
    );
}

test "TIGER-1751 a conditional attribute loses its suppressions and keeps the rest" {
    const Item = struct { kept: ?[]const u8, source: []const u8 };
    const Layout = struct { close: []const u8, open: []const u8, separator: []const u8 };

    const items = [_]Item{
        .{ .kept = null, .source = "allow(dead_code, reason = \"a, (b\")" },
        .{ .kept = null, .source = "cfg_attr(a, expect(unused), allow(dead_code))" },
        .{ .kept = "cfg_attr(b, must_use)", .source = "cfg_attr(b, allow(unused), must_use)" },
        .{ .kept = "derive(Debug)", .source = "derive(Debug)" },
        .{ .kept = "doc = \"allow(a), b\"", .source = "doc = \"allow(a), b\"" },
    };

    const layouts = [_]Layout{
        .{ .close = ")]\n", .open = "#[cfg_attr(test", .separator = ", " },
        .{ .close = "\n)]\n", .open = "#[cfg_attr(\n    test", .separator = ",\n    " },
        .{ .close = ",\n)]\n", .open = "#![cfg_attr(\n    test", .separator = ",\n    " },
    };

    const gpa = std.testing.allocator;
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(gpa);

    var expected: std.ArrayList(u8) = .empty;
    defer expected.deinit(gpa);

    for (layouts) |layout| {
        for (0..items.len * items.len * items.len) |arrangement| {
            var kept_count: u32 = 0;
            var remaining = arrangement;

            source.clearRetainingCapacity();
            expected.clearRetainingCapacity();

            try source.appendSlice(gpa, layout.open);
            try expected.appendSlice(gpa, layout.open);

            for (0..3) |_| {
                const item = items[remaining % items.len];

                remaining = @divFloor(remaining, items.len);

                try source.appendSlice(gpa, layout.separator);
                try source.appendSlice(gpa, item.source);

                const kept = item.kept orelse continue;

                kept_count += 1;

                try expected.appendSlice(gpa, layout.separator);
                try expected.appendSlice(gpa, kept);
            }

            try source.appendSlice(gpa, layout.close);
            try expected.appendSlice(gpa, layout.close);

            if (kept_count == 0) expected.clearRetainingCapacity();

            try source.appendSlice(gpa, "struct A;\n");
            try expected.appendSlice(gpa, "struct A;\n");

            try testing.expect_fixed(
                @This(),
                .rust,
                &.{ .expected = expected.items, .source = source.items },
                .unsafe,
            );
        }
    }
}

test "TIGER-1751 a conditional attribute keeps the comments of what it keeps" {
    const cases = [_]struct { expected: []const u8, source: []const u8 }{
        .{
            .expected = "#[cfg_attr(test, derive(Debug) /* why */)]\nstruct A;\n",
            .source = "#[cfg_attr(test, derive(Debug) /* why */, allow(x))]\nstruct A;\n",
        },
        .{
            .expected = "#[cfg_attr(test, /* why */ derive(Debug))]\nstruct A;\n",
            .source = "#[cfg_attr(test, allow(x), /* why */ derive(Debug))]\nstruct A;\n",
        },
        .{
            .expected = "#[cfg_attr(\n    test,\n    // why\n    derive(Debug),\n)]\nstruct A;\n",
            .source = "#[cfg_attr(\n    test,\n    allow(x),\n    // why\n    derive(Debug),\n" ++
                ")]\nstruct A;\n",
        },
        .{
            .expected = "struct A(#[cfg_attr(test, serde(skip))] u8);\n",
            .source = "struct A(#[cfg_attr(test, serde(skip), allow(x))] u8);\n",
        },
        .{
            .expected = "#[cfg_attr(test, cfg_attr(a, cfg_attr(b, must_use)))]\nfn f() {}\n",
            .source = "#[cfg_attr(test, cfg_attr(a, cfg_attr(b, must_use, allow(x)), " ++
                "expect(y)))]\nfn f() {}\n",
        },
    };

    for (cases) |case| {
        try testing.expect_fixed(
            @This(),
            .rust,
            &.{ .expected = case.expected, .source = case.source },
            .unsafe,
        );
    }
}

test "go block and line suppression fixes preserve comment syntax and remove bare openers" {
    const block_inline = "package p\n\nfunc f() {\n    os.Remove(\"b\") /* #nosec */ ; " ++
        "os.Remove(\"c\")\n}\n";

    const block_inline_fixed = "package p\n\nfunc f() {\n    os.Remove(\"b\") ; " ++
        "os.Remove(\"c\")\n}\n";

    const block_prose = "package p\n\nfunc f() {\n    os.Remove(\"d\") /* keep this NOSONAR */\n" ++
        "}\n";

    const block_prose_fixed = "package p\n\nfunc f() {\n    os.Remove(\"d\") /* keep this */\n" ++
        "}\n";

    const line_spaced = "package p\n\nfunc f() {\n    os.Remove(\"a\") // #nosec G104\n}\n";
    const line_spaced_fixed = "package p\n\nfunc f() {\n    os.Remove(\"a\")\n}\n";

    try testing.expect_fixed(
        @This(),
        .go,
        &.{ .expected = block_inline_fixed, .source = block_inline },
        .unsafe,
    );

    try testing.expect_fixed(
        @This(),
        .go,
        &.{ .expected = block_prose_fixed, .source = block_prose },
        .unsafe,
    );

    try testing.expect_fixed(
        @This(),
        .go,
        &.{ .expected = line_spaced_fixed, .source = line_spaced },
        .unsafe,
    );
}

test "zig runtime safety fix is withheld when its argument is the sole read of a local" {
    const parameter_sole =
        "fn fill(items: []u8, checked: bool) void {\n" ++
        "    @setRuntimeSafety(checked);\n" ++
        "    for (items) |*item| item.* = 0;\n" ++
        "}\n";

    const local_sole =
        "fn fill(items: []u8) void {\n" ++
        "    const checked = items.len < 16;\n" ++
        "    @setRuntimeSafety(checked);\n" ++
        "    for (items) |*item| item.* = 0;\n" ++
        "}\n";

    const parameter_used_elsewhere =
        "fn fill(items: []u8, checked: bool) void {\n" ++
        "    @setRuntimeSafety(checked);\n" ++
        "    if (checked) return;\n" ++
        "    for (items) |*item| item.* = 0;\n" ++
        "}\n";

    const parameter_used_fixed =
        "fn fill(items: []u8, checked: bool) void {\n" ++
        "    if (checked) return;\n" ++
        "    for (items) |*item| item.* = 0;\n" ++
        "}\n";

    const container_const =
        "const off = false;\n\nfn run() void {\n    @setRuntimeSafety(off);\n}\n";

    const container_const_fixed = "const off = false;\n\nfn run() void {}\n";

    try expect_count(.zig, parameter_sole, 1);
    try expect_count(.zig, local_sole, 1);

    try testing.expect_fixed(
        @This(),
        .zig,
        &.{ .expected = parameter_sole, .source = parameter_sole },
        .unsafe,
    );

    try testing.expect_fixed(
        @This(),
        .zig,
        &.{ .expected = local_sole, .source = local_sole },
        .unsafe,
    );

    try testing.expect_fixed(
        @This(),
        .zig,
        &.{ .expected = parameter_used_fixed, .source = parameter_used_elsewhere },
        .unsafe,
    );

    try testing.expect_fixed(
        @This(),
        .zig,
        &.{ .expected = container_const_fixed, .source = container_const },
        .unsafe,
    );
}

test "go staticcheck, gosec, and revive directives report while unhonoured forms stay quiet" {
    const reported = [_][]const u8{
        "package p\n\n//lint:file-ignore U1000 kept for the fixture\nfunc f() {}\n",
        "package p\n\nfunc f() { os.Remove(\"s\") } //gosec:disable G104\n",
        "package p\n\n// #nosec G204 -- reason\nfunc f() {}\n",
        "package p\n\n//#nosec\nfunc f() {}\n",
        "package p\n\n/* #nosec */\nfunc f() {}\n",
        "package p\n\n// Run the command.\n// #nosec G204\nfunc f() {}\n",
        "package p\n\n//revive:disable\nfunc f() {}\n",
        "package p\n\n//revive:disable:unexported-return\nfunc f() {}\n",
        "package p\n\n//revive:disable-next-line\nfunc f() {}\n",
        "package p\n\n//revive:disable-next-line:cyclomatic reason\nfunc f() {}\n",
        "package p\n\nfunc SameLine() {} //revive:disable-line\n",
    };

    const quiet = [_][]const u8{
        "package p\n\n// keeps #nosec out of this path\nfunc f() {}\n",
        "package p\n\nfunc f() { work() } // run it. #nosec G204\n",
        "package p\n\n// nosec\nfunc f() {}\n",
        "package p\n\n// gosec:disable G104\nfunc f() {}\n",
        "package p\n\n/* keep this #nosec */\nfunc f() {}\n",
        "package p\n\n//revive:enable\nfunc f() {}\n",
        "package p\n\n//revive:disable-other\nfunc f() {}\n",
        "package p\n\n// mentions revive:disable in prose\nfunc f() {}\n",
    };

    for (reported) |source| try expect_count(.go, source, 1);
    for (quiet) |source| try testing.expect_quiet(@This(), .go, source);

    try testing.expect_quiet(@This(), .zig, "// lint:file-ignore U1000\nfn f() void {}\n");
}

test "python pytype disable, pyright basic or standard, and bandit nosec forms report" {
    const reported = [_][]const u8{
        "b = 24  # pytype: disable=attribute-error\n",
        "# pytype: disable=attribute-error\nb = 24\n",
        "# pyright: basic\nx = 1\n",
        "# pyright: standard\nx = 1\n",
        "# pyright: basic, reportUnusedVariable=error\nx = 1\n",
        "os.system(command)  # reviewed#nosec\n",
        "os.system(command)  # nosecurity review pending\n",
        "os.system(command)  # nosec\n",
        "os.system(command)  # nosec B605\n",
        "os.system(command)  # keeps #nosec out\n",
    };

    const quiet = [_][]const u8{
        "b = 24  # pytype: disabled here\n",
        "# pytype: enable=attribute-error\nb = 24\n",
        "# pyright: strict\nx = 1\n",
        "os.system(command)  # NOSEC\n",
        "os.system(command)  # keeps nosec out\n",
    };

    for (reported) |source| try expect_count(.python, source, 1);
    for (quiet) |source| try testing.expect_quiet(@This(), .python, source);

    try testing.expect_fixed(
        @This(),
        .python,
        &.{
            .expected = "os.system(command)  # reviewed\n",
            .source = "os.system(command)  # reviewed#nosec\n",
        },
        .unsafe,
    );
}

test "odin vet negation tags and no_type_assert report while odinfmt stays quiet" {
    const reported = [_][]const u8{
        "#+vet !cast\npackage main\n",
        "#+vet unused !cast\npackage main\n",
        "package main\n\nf :: proc(v: any) {\n    #no_type_assert n := v.(int)\n}\n",
        "package main\n\nf :: proc(v: any) {\n    #no_type_assert {\n" ++
            "        _ = v.(int)\n    }\n}\n",
        "package main\n\nf :: proc(v: any) -> int #no_type_assert {\n    return v.(int)\n}\n",
    };

    const quiet = [_][]const u8{
        "#+vet unused shadowing\npackage main\n",
        "#+vet\npackage main\n",
        "package main\n\n// odinfmt: disable\nx :: 1\n",
        "package main\n\n// #+vet !cast\nx :: 1\n",
    };

    for (reported) |source| try expect_count(.odin, source, 1);
    for (quiet) |source| try testing.expect_quiet(@This(), .odin, source);

    try testing.expect_fixed(
        @This(),
        .odin,
        &.{
            .expected = "package main\n\nf :: proc(v: any) {\n    n := v.(int)\n}\n",
            .source = "package main\n\nf :: proc(v: any) {\n    #no_type_assert n := v.(int)\n}\n",
        },
        .unsafe,
    );
}

test "a nolint comment takes the empty line gofmt writes above it" {
    const rows = [_][2][]const u8{
        .{ "// A says.\n//\n//nolint:errcheck\n", "// A says.\n" },
        .{ "// A.\n//\n//nolint:errcheck\n//go:noinline\n", "// A.\n//\n//go:noinline\n" },
        .{ "// A.\n//\n//go:noinline\n//nolint:errcheck\n", "// A.\n//\n//go:noinline\n" },
        .{ "//nolint:errcheck\n", "" },
    };

    const gpa = std.testing.allocator;

    for (rows) |row| {
        const parts = [_][]const u8{ "package p\n\n", "func A() {}\n" };
        const source = try std.mem.concat(gpa, u8, &.{ parts[0], row[0], parts[1] });
        defer gpa.free(source);

        const expected = try std.mem.concat(gpa, u8, &.{ parts[0], row[1], parts[1] });
        defer gpa.free(expected);

        try testing.expect_fixed(
            @This(),
            .go,
            &.{ .expected = expected, .source = source },
            .unsafe,
        );
    }
}

test "TIGER-1690 a vet tag loses its negated checks and keeps the ones it turns on" {
    const cases = [_]struct { expected: []const u8, tag: []const u8 }{
        .{ .expected = "", .tag = "#+vet !cast !shadowing\n" },
        .{ .expected = "#+vet cast\n", .tag = "#+vet cast !shadowing\n" },
        .{ .expected = "#+vet cast\n", .tag = "#+vet !shadowing cast\n" },
        .{ .expected = "#+vet cast\n", .tag = "#+vet !shadowing !unused cast\n" },
        .{ .expected = "#+vet cast style\n", .tag = "#+vet cast !shadowing !unused style\n" },
        .{ .expected = "#+vet cast style\n", .tag = "#+vet !tabs cast !shadowing style !unused\n" },
        .{ .expected = "#+vet\tcast  style\n", .tag = "#+vet\tcast  !shadowing  style\n" },
        .{ .expected = "#+vet cast\r\n", .tag = "#+vet cast !shadowing\r\n" },
    };

    const gpa = std.testing.allocator;
    const tail = "package main\n";

    for (cases) |case| {
        const source = try std.mem.concat(gpa, u8, &.{ case.tag, tail });
        defer gpa.free(source);

        const expected = try std.mem.concat(gpa, u8, &.{ case.expected, tail });
        defer gpa.free(expected);

        try expect_count(.odin, source, 1);

        try testing.expect_fixed(
            @This(),
            .odin,
            &.{ .expected = expected, .source = source },
            .unsafe,
        );
    }
}

test "cross-language nosemgrep, NOSONAR, lgtm, and codeql suppressions report everywhere" {
    const python_cases = [_][]const u8{
        "os.system(command)  # nosemgrep\n",
        "# nosemgrep: rule-id\nos.system(command)\n",
        "os.system(command)  # NOSONAR\n",
        "os.system(command)  # lgtm[py/command-line-injection]\n",
        "# codeql[py/command-line-injection]\nos.system(command)\n",
    };

    const slash_cases = [_][]const u8{
        "// nosemgrep\n",
        "// nosemgrep: rule-id\n",
        "// NOSONAR\n",
        "//NOSONAR\n",
        "// lgtm[js/eval]\n",
        "// LGTM[js/eval]\n",
        "// codeql[go/command-injection]\n",
        "// CodeQL[rust/foo]\n",
    };

    const block_case = "/* NOSONAR */\n";

    for (python_cases) |source| try expect_count(.python, source, 1);

    var buffer: [128]u8 = undefined;

    for (slash_cases) |source| {
        const go_source = try std.mem.print(&buffer, "package p\n{s}func f() {{}}\n", .{source});
        try expect_count(.go, go_source, 1);

        const rust_source = try std.mem.print(&buffer, "{s}fn f() {{}}\n", .{source});
        try expect_count(.rust, rust_source, 1);

        const script_source = try std.mem.print(&buffer, "{s}const x = 1;\n", .{source});
        try expect_count(.typescript, script_source, 1);
        try expect_count(.javascript, script_source, 1);

        const zig_source = try std.mem.print(&buffer, "{s}fn f() void {{}}\n", .{source});
        try expect_count(.zig, zig_source, 1);

        const odin_source = try std.mem.print(&buffer, "package p\n{s}f :: proc() {{}}\n", .{
            source,
        });
        try expect_count(.odin, odin_source, 1);
    }

    try expect_count(.go, "package p\n" ++ block_case ++ "func f() {}\n", 1);
    try expect_count(.rust, block_case ++ "fn f() {}\n", 1);
    try expect_count(.typescript, block_case ++ "const x = 1;\n", 1);
    try expect_count(.javascript, block_case ++ "const x = 1;\n", 1);
    try expect_count(.odin, "package p\n" ++ block_case ++ "f :: proc() {}\n", 1);

    const quiet = [_][]const u8{
        "// this looks good, lgtm\nfn f() {}\n",
        "// lgtm[]\nfn f() {}\n",
        "// see codeql docs\nfn f() {}\n",
        "// nosonar is lowercase\nfn f() {}\n",
        "// mention 'NOSONAR' and 'nosemgrep'\nfn f() {}\n",
    };

    for (quiet) |source| try testing.expect_quiet(@This(), .rust, source);
}

test "TIGER-606 a pytest filter in a formatted string names its action" {
    const reported = [_][]const u8{
        "import pytest\n\n\n@pytest.mark.filterwarnings(f\"ignore:{'x'}:DeprecationWarning\")\n" ++
            "def test_run():\n    pass\n",
        "import warnings\n\nwarnings.simplefilter(f\"ignore\")\n",
        "import warnings\n\nwarnings.simplefilter(action=f\"ignore\")\n",
    };

    const quiet = [_][]const u8{
        "import warnings\n\nwarnings.simplefilter(f\"{action}\")\n",
        "import warnings\n\nwarnings.simplefilter(f\"i{action}\")\n",
        "import warnings\n\nwarnings.simplefilter(f\"error:ignore\")\n",
        "import warnings\n\nwarnings.simplefilter(f\"\")\n",
    };

    for (reported) |source| try expect_count(.python, source, 1);
    for (quiet) |source| try testing.expect_quiet(@This(), .python, source);
}

test "TIGER-608 a python marker ends where its checker ends it" {
    const reported = [_][]const u8{
        "kind = 1  # type: ignore_me\n",
        "kind = 1  # type: ignore-me\n",
        "kind = 1  # type:ignore\n",
        "kind = 1  # pyright: ignore\n",
        "kind = 1  # pyright: ignore[reportFoo]\n",
        "kind = 1  # pyright: ignore here\n",
    };

    const quiet = [_][]const u8{
        "kind = 1  # type: ignore\u{e9}\n",
        "kind = 1  # type: ignore\u{f1}[x]\n",
        "kind = 1  # type: ignored\n",
        "kind = 1  # pyright: ignore\u{e9}\n",
        "kind = 1  # pyright: ignore-me\n",
        "kind = 1  # pyright: ignore_me\n",
        "kind = 1  # pylint: disable\u{e9}=x\n",
    };

    for (reported) |source| try expect_count(.python, source, 1);
    for (quiet) |source| try testing.expect_quiet(@This(), .python, source);
}

test "TIGER-1339 a pytype comment is read option by option" {
    const reported = [_][]const u8{
        "b = 24  # pytype: enable=name-error disable=attribute-error\n",
        "b = 24  # pytype : disable=attribute-error\n",
        "b = 24  #pytype:disable=attribute-error,name-error\n",
        "b = 24  # kept # pytype: disable=attribute-error\n",
        "# pytype: skip-file\nb = 24\n",
    };

    const quiet = [_][]const u8{
        "b = 24  # pytype: pragma=cache-return\n",
        "b = 24  # pytype: enable=attribute-error\n",
        "b = 24  # pytype: disable\n",
        "b = 24  # pytype: unknown=1 disable=attribute-error\n",
        "b = 24  # see pytype: disable=attribute-error\n",
    };

    for (reported) |source| try expect_count(.python, source, 1);
    for (quiet) |source| try testing.expect_quiet(@This(), .python, source);
}

test "TIGER-1732 a file level comment is read whole, as pyright and mypy read it" {
    const reported = [_][]const u8{
        "#pyright: basic\nx = 1\n",
        "# pyright: strict, reportFoo=false\nx = 1\n",
        "# pyright: reportFoo = none\nx = 1\n",
        "# mypy: ignore-errors\nx = 1\n",
        "# mypy:ignore-errors\nx = 1\n",
        "# mypy: disable_error_code=attr-defined\nx = 1\n",
    };

    const quiet = [_][]const u8{
        "# pyright: strict, basic\nx = 1\n",
        "# pyright: basic, strict\nx = 1\n",
        "# pyright: standard,strict\nx = 1\n",
        "# pyright: basic  # relax for legacy code\nx = 1\n",
        "# pyright: reportFoo=false  # legacy\nx = 1\n",
        "# pyright: reportFoo=False\nx = 1\n",
        "# legacy # pyright: basic\nx = 1\n",
        "# mypy: ignore-errors  # legacy\nx = 1\n",
        "#mypy: ignore-errors\nx = 1\n",
        "x = 1  # mypy: ignore-errors\n",
    };

    for (reported) |source| try expect_count(.python, source, 1);
    for (quiet) |source| try testing.expect_quiet(@This(), .python, source);
}

test "TIGER-1752 the fix keeps the comment that follows a python directive" {
    const rows = [_]struct { []const u8, []const u8 }{
        .{ "x = 1  # noqa: F401  # reviewed\n", "x = 1  # reviewed\n" },
        .{ "x = 1  # noqa: F401# reviewed\n", "x = 1  # reviewed\n" },
        .{ "x = 1  # type: ignore[a]  # legacy API\n", "x = 1  # legacy API\n" },
        .{ "x = 1  # pylint: disable=a  # kept # twice\n", "x = 1  # kept # twice\n" },
        .{ "x = 1  # kept # noqa # reviewed\n", "x = 1  # kept # reviewed\n" },
        .{ "    # noqa: F401  # reviewed\nx = 1\n", "    # reviewed\nx = 1\n" },
        .{ "x = 1  # noqa: E501  # type: ignore[a]\n", "x = 1\n" },
        .{ "x = 1  # noqa: E501  #\n", "x = 1\n" },
        .{ "x = 1  # noqa: E501 reviewed\n", "x = 1\n" },
    };

    for (rows) |row| {
        try testing.expect_fixed(
            @This(),
            .python,
            &.{ .expected = row[1], .source = row[0] },
            .unsafe,
        );
    }
}

test {
    _ = @import("no_warning_suppression_test.zig");
}
