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
const Span = scylla.Span;
const Token = scylla.Token;
const ZigView = scylla.zig.View;

const ModuleAliases = struct {
    count: u32,
    names: [module_alias_count_max][]const u8,
    offsets: [module_alias_count_max]u32,

    fn add(aliases: *ModuleAliases, name: []const u8, offset: u32) bool {
        assert(name.len > 0);
        assert(aliases.count <= module_alias_count_max);

        if (aliases.has_offset(offset)) return false;
        if (aliases.count == module_alias_count_max) return false;

        aliases.names[aliases.count] = name;
        aliases.offsets[aliases.count] = offset;
        aliases.count += 1;

        return true;
    }

    fn has_offset(aliases: *const ModuleAliases, offset: u32) bool {
        assert(aliases.count <= module_alias_count_max);

        for (aliases.offsets[0..aliases.count]) |held| {
            if (held == offset) return true;
        }

        return false;
    }

    fn of(context: *const Context) ModuleAliases {
        var aliases: ModuleAliases = .{ .count = 0, .names = undefined, .offsets = undefined };

        if (context.conventions.conditional_modules.len == 0) return aliases;
        if (context.front.language != .zig) return aliases;

        aliases.collect_direct_imports(context);
        aliases.collect_chained_aliases(context);

        assert(aliases.count <= module_alias_count_max);

        return aliases;
    }

    fn collect_direct_imports(aliases: *ModuleAliases, context: *const Context) void {
        assert(context.front.language == .zig);
        assert(aliases.count <= module_alias_count_max);

        var declarations = context.views(.declaration);

        for (0..declarations.remaining) |_| {
            const view = declarations.next() orelse break;
            const declaration = view.zig.as_declaration() orelse continue;
            if (declaration.is_mutable()) continue;

            const name_position = declaration.name_token() orelse continue;
            const raw_value = declaration.value() orelse continue;
            const value = zig_unwrap_grouped(raw_value) orelse continue;
            if (!zig_value_is_conditional_import(context, value)) continue;

            const name_token = context.front_token(name_position);
            _ = aliases.add(context.text(name_token), name_token.offset);
        }
    }

    fn collect_chained_aliases(aliases: *ModuleAliases, context: *const Context) void {
        assert(context.front.language == .zig);
        assert(aliases.count <= module_alias_count_max);

        for (0..module_alias_count_max) |_| {
            if (aliases.count == module_alias_count_max) break;

            var added = false;
            var declarations = context.views(.declaration);

            for (0..declarations.remaining) |_| {
                const view = declarations.next() orelse break;
                const declaration = view.zig.as_declaration() orelse continue;
                if (declaration.is_mutable()) continue;

                const name_position = declaration.name_token() orelse continue;
                const name_token = context.front_token(name_position);
                if (aliases.has_offset(name_token.offset)) continue;

                const raw_value = declaration.value() orelse continue;
                const value = zig_unwrap_grouped(raw_value) orelse continue;
                if (value.kind() != .identifier_node) continue;

                const value_index = context.lexer_index_at(value.span().offset) orelse continue;
                if (!aliases.holds_at(context, context.tokens[value_index])) continue;

                if (aliases.add(context.text(name_token), name_token.offset)) added = true;
            }

            if (!added) break;
        }
    }

    fn holds_at(aliases: *const ModuleAliases, context: *const Context, token: Token) bool {
        assert(aliases.count <= module_alias_count_max);
        assert(token.end() <= context.source.len);

        const name = context.text(token);
        const bound_offset = binding_name_offset(context, token.span());

        for (aliases.names[0..aliases.count], aliases.offsets[0..aliases.count]) |held, offset| {
            if (!std.mem.eql(u8, held, name)) continue;

            if (bound_offset) |actual| {
                if (actual != offset) continue;
            }

            return true;
        }

        return false;
    }
};

const RustMarker = struct {
    is_configuration_attribute: bool,
    paren_open: u32,
    span: Span,
};

pub const rule: Rule = .{
    .citations = &.{
        .{
            .standard = "NASA",
            .text = "NASA P10 Rule 8: \"The use of conditional compilation directives is often " ++
                "also dubious, but cannot always be avoided. This means that there should " ++
                "rarely be justification for more than one or two conditional compilation " ++
                "directives even in large software development efforts, beyond the standard " ++
                "boilerplate that avoids multiple inclusion of the same header file. Each such " ++
                "use should be flagged by a tool-based checker and justified in the code.\"",
        },
    },
    .code = "TS035",
    .default_on = false,
    .description = "One program is built for every target, because a branch taken at build time " ++
        "is a branch no test covers.",
    .explanation = "",
    .fix_title = "",
    .fixable = .never,
    .group = .stable,
    .name = "conditional-compilation",
    .severity = .warning,
    .summary = "Limit conditional compilation",
    .url = "",
};

const ast_depth_max: u32 = 128;
const branch_words = [_][]const u8{ "case", "if", "switch", "when", "while" };
const build_marker = "//go:build";
const configuration_attribute_word = "cfg_attr";
const configuration_combinators = [_][]const u8{ "all", "any", "not" };
const configuration_word = "cfg";
const constant_word = "const";
const declaration_word = "::";
const group_depth_max: u32 = 8;
const legacy_build_marker = "// +build";
const marker_count_max: u32 = 64;
const message = "the branch builds a different program per target";
const module_alias_count_max: u32 = 16;

const odin_path_suffixes = [_][]const u8{
    "_amd64",
    "_arm32",
    "_arm64",
    "_darwin",
    "_freebsd",
    "_freestanding",
    "_i386",
    "_js",
    "_linux",
    "_netbsd",
    "_openbsd",
    "_orca",
    "_riscv64",
    "_wasi",
    "_wasm32",
    "_wasm64p32",
    "_windows",
};

const test_suffix = "_test";
const test_word = "test";
const zig_branch_words = [_][]const u8{ "if", "switch", "while" };
const zig_declaration_modifiers = [_][]const u8{ "export", "extern", "pub", "threadlocal" };
const zig_extra_markers = [_][]const u8{"@import(\"options\")"};
const zig_extra_modules = [_][]const u8{ "build_options", "options" };

pub fn run(context: *const Context, sink: *Sink) void {
    path_report(context, sink);

    if (context.front.language == .rust) {
        rust_run(context, sink);

        return;
    }

    const base_markers = context.conventions.conditional_markers;
    if (base_markers.len == 0) return;

    markers_run(context, base_markers, sink);
}

fn markers_run(context: *const Context, base_markers: []const []const u8, sink: *Sink) void {
    assert(base_markers.len > 0);

    const extra: []const []const u8 = if (context.front.language == .zig)
        &zig_extra_markers
    else
        &.{};

    const total = base_markers.len + extra.len;

    assert(total <= marker_count_max);

    const aliases = ModuleAliases.of(context);
    var markers: [marker_count_max][]const u8 = undefined;
    var occurrences: [marker_count_max]?u32 = undefined;

    for (base_markers, 0..) |marker, slot| {
        markers[slot] = marker;
        occurrences[slot] = scan.find(&.{ .haystack = context.source, .needle = marker });
    }

    for (extra, base_markers.len..) |marker, slot| {
        markers[slot] = marker;
        occurrences[slot] = scan.find(&.{ .haystack = context.source, .needle = marker });
    }

    for (0..context.line_count()) |line_index| {
        const line: u32 = @intCast(line_index);
        const span = context.line_span(line);
        var earliest: ?Span = null;

        for (markers[0..total], 0..) |marker, slot| {
            assert(marker.len > 0);

            const found = marker_on_line(context, &.{
                .line = line,
                .marker = marker,
                .occurrence = &occurrences[slot],
            });

            const candidate = found orelse continue;

            if (earliest) |held| {
                if (held.offset <= candidate.offset) continue;
            }

            earliest = candidate;
        }

        if (module_member_on_line(context, &aliases, span)) |candidate| {
            const earlier = if (earliest) |held| candidate.offset < held.offset else true;

            if (earlier) earliest = candidate;
        }

        const reported = earliest orelse continue;

        assert(reported.end() <= span.end());

        sink.report(reported, message);
    }
}

fn binding_name_offset(context: *const Context, span: Span) ?u32 {
    assert(span.end() <= context.source.len);

    const bindings = context.front.bindings();
    const reference_index = bindings.reference_bound_named(span) orelse return null;
    const reference = bindings.reference_at(reference_index);

    assert(reference_index < bindings.reference_count());

    return switch (reference.resolution) {
        .bound => |held| if (held < bindings.count()) bindings.at(held).name.offset else null,
        .builtin, .external, .maybe, .unresolved => null,
    };
}

fn marker_on_line(
    context: *const Context,
    options: *const struct { line: u32, marker: []const u8, occurrence: *?u32 },
) ?Span {
    assert(options.marker.len > 0);
    assert(options.line < context.line_count());

    const marker = options.marker;
    const span = context.line_span(options.line);

    for (0..span.length + 1) |_| {
        const found = occurrence_from(
            &.{ .marker = marker, .source = context.source },
            options.occurrence.*,
            span.offset,
        );

        options.occurrence.* = found;

        const at = found orelse return null;
        if (at + marker.len > span.end()) return null;

        const candidate: Span = .{ .offset = at, .length = @intCast(marker.len) };
        const line = options.line;

        if (qualifies(context, &.{ .candidate = candidate, .line = line, .marker = marker })) {
            return candidate;
        }

        const next = std.mem.findPos(u8, context.source, at + 1, marker);

        options.occurrence.* = if (next) |position| @intCast(position) else null;
    }

    return null;
}

fn qualifies(
    context: *const Context,
    options: *const struct { candidate: Span, line: u32, marker: []const u8 },
) bool {
    assert(options.marker.len == options.candidate.length);
    assert(options.candidate.end() <= context.line_span(options.line).end());

    const marker = options.marker;
    const offset = options.candidate.offset;

    if (continues_a_name(&.{
        .candidate = options.candidate,
        .marker = marker,
        .source = context.source,
    })) {
        return false;
    }

    if (needs_a_branch(context, marker)) {
        const span = context.line_span(options.line);
        if (!branches_or_binds(context, .{ .end = offset, .start = span.offset })) return false;
    }

    if (!is_a_directive(marker)) {
        if (quoted(context, offset)) return false;
    }

    return !twins_a_constraint(context, marker, options.line);
}

fn rust_run(context: *const Context, sink: *Sink) void {
    assert(context.front.language == .rust);
    assert(context.tokens.len <= std.math.maxInt(u32));

    var line_last: ?u32 = null;

    for (context.tokens, 0..) |_, position| {
        const index: u32 = @intCast(position);
        const marker = rust_marker_at(context, index) orelse continue;

        if (rust_predicate_is_test_only(
            context,
            marker.paren_open,
            marker.is_configuration_attribute,
        )) continue;

        const line = context.line_of(marker.span.offset);

        if (line_last) |reported_line| {
            if (reported_line == line) continue;
        }

        assert(marker.span.end() <= context.line_span(line).end());

        sink.report(marker.span, message);
        line_last = line;
    }
}

fn rust_marker_at(context: *const Context, index: u32) ?RustMarker {
    assert(context.front.language == .rust);
    assert(index < context.tokens.len);

    const tokens = context.tokens;
    const token = tokens[index];
    const limit: u32 = @intCast(tokens.len);

    if (token.kind == .punctuation) {
        if (std.mem.eql(u8, context.text(token), "#")) {
            return rust_attribute_marker_at(context, .{ .index = index, .limit = limit });
        }
    }

    if (token.kind != .identifier) return null;
    if (!std.mem.eql(u8, context.text(token), configuration_word)) return null;

    const bang = stream.significant_next(tokens, .{ .from = index + 1, .until = limit }) orelse {
        return null;
    };

    if (!std.mem.eql(u8, context.text(tokens[bang]), "!")) return null;

    const paren = stream.significant_next(tokens, .{ .from = bang + 1, .until = limit }) orelse {
        return null;
    };

    if (!tokens[paren].is_punctuation(.paren_open)) return null;

    return .{
        .is_configuration_attribute = false,
        .paren_open = paren,
        .span = rust_marker_span(context, .{ .end = tokens[paren].end(), .start = token.offset }),
    };
}

fn rust_attribute_marker_at(
    context: *const Context,
    bounds: struct { index: u32, limit: u32 },
) ?RustMarker {
    assert(bounds.index < bounds.limit);
    assert(bounds.limit <= context.tokens.len);

    const tokens = context.tokens;

    const after_hash = stream.significant_next(
        tokens,
        .{ .from = bounds.index + 1, .until = bounds.limit },
    ) orelse return null;

    const bracket = if (std.mem.eql(u8, context.text(tokens[after_hash]), "!"))
        stream.significant_next(tokens, .{ .from = after_hash + 1, .until = bounds.limit }) orelse {
            return null;
        }
    else
        after_hash;

    if (!tokens[bracket].is_punctuation(.bracket_open)) return null;

    const name = stream.significant_next(tokens, .{
        .from = bracket + 1,
        .until = bounds.limit,
    }) orelse {
        return null;
    };

    if (tokens[name].kind != .identifier) return null;

    const text = context.text(tokens[name]);
    const is_configuration = std.mem.eql(u8, text, configuration_word);
    const is_configuration_attribute = std.mem.eql(u8, text, configuration_attribute_word);

    if (!is_configuration) {
        if (!is_configuration_attribute) return null;
    }

    const paren = stream.significant_next(tokens, .{
        .from = name + 1,
        .until = bounds.limit,
    }) orelse {
        return null;
    };

    if (!tokens[paren].is_punctuation(.paren_open)) return null;

    return .{
        .is_configuration_attribute = is_configuration_attribute,
        .paren_open = paren,
        .span = rust_marker_span(context, .{
            .end = tokens[paren].end(),
            .start = tokens[bounds.index].offset,
        }),
    };
}

fn rust_marker_span(context: *const Context, bounds: struct { end: u32, start: u32 }) Span {
    assert(bounds.start < bounds.end);
    assert(bounds.end <= context.source.len);

    const line = context.line_of(bounds.start);
    const line_end = context.line_span(line).end();
    const stop = @min(bounds.end, line_end);

    assert(stop > bounds.start);

    return Span.between(.{ .start = bounds.start, .stop = stop });
}

fn rust_predicate_is_test_only(
    context: *const Context,
    paren_open: u32,
    is_configuration_attribute: bool,
) bool {
    assert(context.front.language == .rust);
    assert(paren_open < context.tokens.len);

    const tokens = context.tokens;
    const close = context.pairs.partner_of(paren_open) orelse @as(u32, @intCast(tokens.len));

    const pred_end = if (is_configuration_attribute)
        rust_configuration_attribute_predicate_end(tokens, .{
            .close = close,
            .start = paren_open + 1,
        })
    else
        close;

    var atom_count: u32 = 0;
    var cursor = paren_open + 1;

    for (0..pred_end - paren_open) |_| {
        if (cursor >= pred_end) break;

        const token = tokens[cursor];

        cursor += 1;

        if (!Token.is_significant(token.kind)) continue;
        if (token.is_punctuation(.comma)) continue;
        if (token.is_punctuation(.paren_open)) continue;
        if (token.is_punctuation(.paren_close)) continue;
        if (token.kind != .identifier) return false;

        const next = stream.significant_next(tokens, .{ .from = cursor, .until = pred_end });

        if (next) |following| {
            if (tokens[following].is_punctuation(.paren_open)) {
                if (!scan.word_in(&configuration_combinators, context.text(token))) return false;

                cursor = following + 1;

                continue;
            }

            if (tokens[following].is_punctuation(.assign)) return false;
        }

        if (!std.mem.eql(u8, context.text(token), test_word)) return false;

        atom_count += 1;
    }

    return atom_count > 0;
}

fn rust_configuration_attribute_predicate_end(
    tokens: []const Token,
    bounds: struct { close: u32, start: u32 },
) u32 {
    assert(bounds.start <= bounds.close);
    assert(bounds.close <= tokens.len);

    var depth: u32 = 0;

    for (tokens[bounds.start..bounds.close], bounds.start..) |token, position| {
        if (token.opens_a_group()) {
            depth += 1;

            continue;
        }

        if (token.closes_a_group()) {
            depth -|= 1;

            continue;
        }

        if (depth == 0) {
            if (token.is_punctuation(.comma)) return @intCast(position);
        }
    }

    return bounds.close;
}

fn continues_a_name(
    options: *const struct { candidate: Span, marker: []const u8, source: []const u8 },
) bool {
    assert(options.marker.len == options.candidate.length);
    assert(options.candidate.end() <= options.source.len);

    if (scan.is_identifier_part(options.marker[0])) {
        if (names_before(options.source, options.candidate.offset)) return true;
    }

    if (!scan.is_identifier_part(options.marker[options.marker.len - 1])) return false;
    return names_after(options.source, options.candidate.end());
}

fn names_before(source: []const u8, offset: u32) bool {
    assert(offset <= source.len);

    if (offset == 0) return false;

    const byte = source[offset - 1];

    assert(offset > 0);

    return scan.is_identifier_part(byte);
}

fn names_after(source: []const u8, end: u32) bool {
    assert(end <= source.len);

    if (end == source.len) return false;

    const byte = source[end];

    assert(end < source.len);

    return scan.is_identifier_part(byte);
}

fn module_member_on_line(
    context: *const Context,
    aliases: *const ModuleAliases,
    span: Span,
) ?Span {
    assert(span.end() <= context.source.len);
    assert(aliases.count <= module_alias_count_max);

    const conventions = context.conventions;
    if (conventions.conditional_modules.len == 0) return null;

    const first = context.lexer_index_from(span.offset);
    const tokens = context.tokens;

    for (context.tokens_in(span), first..) |token, position| {
        const index: u32 = @intCast(position);

        assert(tokens[index].offset == token.offset);

        const read = module_read_end(context, aliases, index) orelse continue;
        const member = tokens[read];

        if (scan.word_listed(conventions.conditional_test_members, context.text(member))) continue;

        if (conventions.conditional_markers_need_a_branch) {
            const end = token.offset;

            if (!branches_or_binds(context, .{ .end = end, .start = span.offset })) continue;
        }

        return Span.between(.{ .start = token.offset, .stop = member.end() });
    }

    return null;
}

fn module_read_end(context: *const Context, aliases: *const ModuleAliases, index: u32) ?u32 {
    assert(index < context.tokens.len);

    const tokens = context.tokens;
    const token = tokens[index];

    const head = head: {
        if (token.is_keyword(.import)) break :head imported_module_end(context, index);
        if (token.kind != .identifier) break :head null;
        if (follows_a_dot(context, index)) break :head null;
        if (!aliases.holds_at(context, token)) break :head null;

        break :head index;
    };

    const last = head orelse return null;

    assert(last >= index);
    assert(last < tokens.len);

    if (last + 2 >= tokens.len) return null;
    if (!tokens[last + 1].is_punctuation(.dot)) return null;
    if (tokens[last + 2].kind != .identifier) return null;

    assert(last + 2 > index);

    return last + 2;
}

fn follows_a_dot(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    if (index == 0) return false;

    const before = context.tokens[index - 1];

    assert(before.offset < context.tokens[index].offset);

    return before.is_punctuation(.dot);
}

fn imported_module_end(context: *const Context, index: u32) ?u32 {
    assert(index < context.tokens.len);
    assert(context.tokens[index].is_keyword(.import));

    const tokens = context.tokens;
    const close = index + 3;
    if (close >= tokens.len) return null;
    if (!tokens[index + 1].is_punctuation(.paren_open)) return null;
    if (tokens[index + 2].kind != .string) return null;
    if (!tokens[close].is_punctuation(.paren_close)) return null;

    const module = safety.unquoted(context.text(tokens[index + 2]));
    if (!is_conditional_module(context, module)) return null;

    assert(close < tokens.len);

    return close;
}

fn is_conditional_module(context: *const Context, module: []const u8) bool {
    assert(module.len <= context.source.len);
    assert(context.conventions.conditional_modules.len <= std.math.maxInt(u32));

    if (scan.word_listed(context.conventions.conditional_modules, module)) return true;
    if (context.front.language != .zig) return false;
    return scan.word_in(&zig_extra_modules, module);
}

fn occurrence_from(
    options: *const struct { marker: []const u8, source: []const u8 },
    held: ?u32,
    floor: u32,
) ?u32 {
    assert(options.marker.len > 0);
    if (held) |present| assert(present <= options.source.len);
    assert(floor <= options.source.len);

    const occurrence = held orelse return null;
    if (occurrence >= floor) return occurrence;

    const found = std.mem.findPos(u8, options.source, floor, options.marker) orelse return null;

    assert(found >= floor);

    return @intCast(found);
}

fn path_report(context: *const Context, sink: *Sink) void {
    const suffixes: []const []const u8 = if (context.front.language == .odin)
        &odin_path_suffixes
    else
        context.conventions.conditional_path_suffixes;

    if (suffixes.len == 0) return;

    const name = scylla.path.file_name(context.path);
    const dot = std.mem.findScalarLast(u8, name, '.') orelse name.len;
    const raw_stem = name[0..dot];

    assert(dot <= name.len);
    assert(raw_stem.len <= name.len);

    const is_test = context.front.language == .go and std.mem.endsWith(u8, raw_stem, test_suffix);
    const stem = if (is_test)
        raw_stem[0 .. raw_stem.len - test_suffix.len]
    else
        raw_stem;

    for (suffixes) |suffix| {
        const matched = if (context.front.language == .odin)
            std.ascii.endsWithIgnoreCase(stem, suffix)
        else
            std.mem.endsWith(u8, stem, suffix);

        if (!matched) continue;

        assert(suffix.len <= stem.len);

        sink.report(
            context.line_span(0),
            "the file name selects a target; the file builds for one platform",
        );

        return;
    }
}

fn is_a_directive(marker: []const u8) bool {
    assert(marker.len > 0);

    if (std.mem.startsWith(u8, marker, "//")) return true;

    const directive = std.mem.startsWith(u8, marker, "#+");

    if (directive) assert(marker.len >= 2);

    return directive;
}

fn needs_a_branch(context: *const Context, marker: []const u8) bool {
    assert(marker.len > 0);

    if (!context.conventions.conditional_markers_need_a_branch) return false;
    if (std.mem.startsWith(u8, marker, "#")) return false;

    const needs = !std.mem.startsWith(u8, marker, "//");

    if (needs) assert(marker[0] != '#');

    return needs;
}

fn branches_or_binds(context: *const Context, options: struct { end: u32, start: u32 }) bool {
    assert(options.start <= options.end);
    assert(options.end <= context.source.len);

    if (context.front.language == .zig) return zig_branches_or_binds(context, options.end);

    var assigned = false;
    var constant = false;

    for (context.tokens_in(.between(.{ .start = options.start, .stop = options.end }))) |token| {
        if (token.kind == .comment) continue;
        if (token.kind == .string) continue;

        const text = context.text(token);

        if (scan.word_in(&branch_words, text)) return true;
        if (std.mem.eql(u8, text, declaration_word)) return true;
        if (std.mem.eql(u8, text, constant_word)) constant = true;
        if (token.is_punctuation(.assign)) assigned = true;
    }

    return constant and assigned;
}

fn zig_branches_or_binds(context: *const Context, offset: u32) bool {
    assert(context.front.language == .zig);
    assert(offset <= context.source.len);

    const tokens = context.tokens;
    const marker_index = context.lexer_index_from(offset);
    var cursor = marker_index;
    var assigned = false;
    var inside_call = false;

    for (0..marker_index) |_| {
        if (cursor == 0) break;

        cursor -= 1;

        const token = tokens[cursor];

        if (token.closes_a_group_or_block()) {
            cursor = context.pairs.open_of(cursor) orelse break;
            continue;
        }

        if (token.is_punctuation(.paren_open)) {
            if (stream.significant_previous(tokens, cursor)) |previous| {
                if (scan.word_in(&zig_branch_words, context.text(tokens[previous]))) return true;
                if (zig_opens_a_call(tokens[previous])) inside_call = true;
            }

            continue;
        }

        if (token.kind == .block_start) {
            const owner = zig_brace_node(context, token.offset) orelse break;

            switch (owner.kind()) {
                .array_init, .array_init_dot, .struct_init, .struct_init_dot => continue,
                .@"switch" => {
                    const switch_index = context.lexer_index_from(owner.span().offset);
                    if (switch_index >= cursor) break;

                    cursor = switch_index;

                    continue;
                },
                else => break,
            }
        }

        if (token.is_punctuation(.semicolon)) break;
        if (token.is_punctuation(.assign)) assigned = true;
        if (!assigned) continue;
        if (inside_call) continue;
        if (!std.mem.eql(u8, context.text(token), constant_word)) continue;
        if (zig_declares_constant(context, cursor)) return true;
    }

    return false;
}

fn zig_opens_a_call(token: Token) bool {
    assert(token.length <= std.math.maxInt(u32) - token.offset);

    const opens = switch (token.kind) {
        .identifier => true,
        .keyword => |held| held == .import,
        .punctuation => token.closes_a_group(),
        else => false,
    };

    if (opens) assert(token.kind != .newline);

    return opens;
}

fn zig_declares_constant(context: *const Context, index: u32) bool {
    assert(context.front.language == .zig);
    assert(index < context.tokens.len);

    const previous = stream.significant_previous(context.tokens, index) orelse return true;
    const token = context.tokens[previous];

    if (token.kind == .block_start) return true;
    if (token.kind == .block_end) return true;
    if (token.is_punctuation(.comma)) return true;
    if (token.is_punctuation(.semicolon)) return true;
    return scan.word_in(&zig_declaration_modifiers, context.text(token));
}

fn zig_brace_node(context: *const Context, offset: u32) ?ZigView {
    assert(context.front.language == .zig);
    assert(offset < context.source.len);

    const root = context.front.root() orelse return null;
    var current = root.zig;
    if (!current.span().contains(offset)) return null;

    for (0..ast_depth_max) |_| {
        var children = current.children();
        var deeper: ?ZigView = null;

        for (0..children.remaining) |_| {
            const child = children.next() orelse break;
            if (!child.span().contains(offset)) continue;

            deeper = child;

            break;
        }

        current = deeper orelse return current;
    }

    return current;
}

fn zig_unwrap_grouped(expression: ZigView) ?ZigView {
    assert(expression.index() < expression.tree.count());
    assert(expression.token_start() <= expression.token_end());

    var current = expression;

    for (0..group_depth_max) |_| {
        if (current.kind() != .grouped_expression) return current;

        current = current.child_first() orelse return null;
    }

    return if (current.kind() == .grouped_expression) null else current;
}

fn zig_value_is_conditional_import(context: *const Context, value: ZigView) bool {
    assert(context.front.language == .zig);
    assert(value.span().end() <= context.source.len);

    if (value.kind() != .builtin_call) return false;

    const span = value.span();
    const start = context.lexer_index_at(span.offset) orelse return false;
    if (!context.tokens[start].is_keyword(.import)) return false;

    const end = imported_module_end(context, start) orelse return false;

    return context.tokens[end].end() == span.end();
}

fn twins_a_constraint(context: *const Context, marker: []const u8, line: u32) bool {
    if (!std.mem.eql(u8, marker, legacy_build_marker)) return false;
    if (line == 0) return false;

    assert(marker.len == legacy_build_marker.len);
    assert(line < context.line_count());

    return scan.find(&.{ .haystack = context.line_text(line - 1), .needle = build_marker }) != null;
}

fn quoted(context: *const Context, offset: u32) bool {
    assert(offset <= context.source.len);

    const index = context.lexer_index_from(offset);
    const first = index -| 1;
    const last = @min(index + 1, @as(u32, @intCast(context.tokens.len)));

    assert(first <= last);

    for (context.tokens[first..last]) |token| {
        if (!quotes(token)) continue;
        if (token.span().contains(offset)) return true;
    }

    return false;
}

fn quotes(token: Token) bool {
    assert(token.length <= std.math.maxInt(u32) - token.offset);

    const quoting = switch (token.kind) {
        .comment, .string => true,
        .block_end, .block_start, .identifier, .keyword, .newline, .number, .punctuation => false,
    };

    if (quoting) assert(token.kind != .identifier);

    return quoting;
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

test "a feature predicate is reported" {
    try expect_count(.rust, "#[cfg(feature = \"latest\")]\nfn run() {}\n", 1);
}

test "a test predicate is quiet" {
    const source = "#[cfg(test)]\nmod tests {}\n\n#[cfg(not(test))]\nfn b() {}\n\n" ++
        "#[cfg_attr(test, derive(Debug))]\nstruct S;\n\nfn c() {\n    if cfg!(test) {}\n}\n";

    try testing.expect_quiet(@This(), .rust, source);
}

test "a test word outside the predicate skips nothing" {
    const source = "#[cfg(target_os = \"windows\")] // fastest\nfn a() {}\n\n#[cfg(unix)]\n" ++
        "fn b() {}\n\nfn contest() {}\n";

    try expect_count(.rust, source, 2);
}

test "a debug assertions predicate is reported" {
    try expect_count(.rust, "#[cfg(debug_assertions)]\nfn run() {}\n", 1);
}

test "a conditional derive is reported" {
    const source = "#[cfg_attr(feature = \"serde\", derive(Serialize))]\nstruct S;\n";

    try expect_count(.rust, source, 1);
}

test "an odin build directive is reported" {
    try expect_count(.odin, "#+build linux\npackage p\n", 1);
}

test "an odin constant bound to a marker is reported" {
    try expect_count(.odin, "package p\n\nis_windows :: ODIN_OS == .Windows\n", 1);
}

test "a zig constant bound to a marker is reported" {
    const source = "const builtin = @import(\"builtin\");\nconst native_os = " ++
        "builtin." ++ "os.tag;\n\nfn run() void {\n    if (builtin." ++ "mode == .Debug) " ++
        "{}\n}\n";

    try expect_count(.zig, source, 2);
}

test "a javascript marker outside a branch is quiet" {
    const source = "function run() {\n    process.env.NODE_ENV = \"development\";\n}\n";

    try testing.expect_quiet(@This(), .javascript, source);
}

test "an odin marker outside a branch is quiet" {
    try testing.expect_quiet(@This(), .odin, "ODIN_DEBUG: bool\n");
}

test "an odin marker inside a branch is reported" {
    const source = "run :: proc() {\n\twhen ODIN_OS == .Windows {\n\t\tship()\n\t}\n}\n";

    try expect_count(.odin, source, 1);
}

test "a marker inside a doc comment is quiet" {
    const source = "/// let held = cfg!(target_endian = \"big\");\nfn run() {}\n";

    try testing.expect_quiet(@This(), .rust, source);
}

test "a marker inside a string is quiet" {
    const source = "def run():\n    print(f\"on {sys.platform}\")\n";

    try testing.expect_quiet(@This(), .python, source);
}

test "a go build comment is still reported" {
    try expect_count(.go, "//go:build windows\n\npackage main\n", 1);
}

test "a rust marker needs no branch" {
    try expect_count(.rust, "#[cfg(feature = \"paging\")]\nfn run() {}\n", 1);
}

test "a branch word inside a string or a name opens no branch" {
    const source = "const builtin = @import(\"builtin\");\n\nfn run() void {\n" ++
        "    std.log.info(\"if the target is {}\", .{builtin." ++ "os.tag});\n" ++
        "    print(\"{} {}\", .{ verif(1), builtin." ++ "cpu.arch });\n}\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "a line reports its leftmost marker" {
    const source = "const builtin = @import(\"builtin\");\n\nfn run() void {\n" ++
        "    if (builtin." ++ "os.tag == .linux and builtin." ++ "cpu.arch == .x86_64) {}\n}\n";

    try testing.expect_anchors(@This(), .zig, source, &.{.{ 4, 9 }});
}

test "every build field of the builtin module is a marker" {
    const fields = "const builtin = @import(\"builtin\");\n\nfn run() void {\n" ++
        "    if (builtin.zig_backend == .stage2_c) {}\n" ++
        "    if (builtin.strip_debug_info) {}\n" ++
        "    if (builtin.output_mode == .Exe) {}\n}\n";

    const imported = "fn run() void {\n    switch (@import(\"builtin\").os.tag) {\n" ++
        "        else => {},\n    }\n}\n";

    const aliased = "const target_info = @import(\"builtin\");\n\nfn run() void {\n" ++
        "    if (target_info.link_mode == .static) {}\n}\n";

    try expect_count(.zig, fields, 3);
    try testing.expect_anchors(@This(), .zig, imported, &.{.{ 2, 13 }});
    try expect_count(.zig, aliased, 1);
}

test "the test harness field of the builtin module is quiet" {
    const harness = "const builtin = @import(\"builtin\");\n\nfn run() void {\n" ++
        "    if (builtin.is_test) {}\n    const tests = builtin.test_functions;\n" ++
        "    _ = tests;\n}\n";

    const mixed = "const builtin = @import(\"builtin\");\n\nfn run() void {\n" ++
        "    if (builtin.is_test and builtin." ++ "os.tag == .linux) {}\n}\n";

    try testing.expect_quiet(@This(), .zig, harness);
    try testing.expect_anchors(@This(), .zig, mixed, &.{.{ 4, 29 }});
}

test "a name bound to a field of the builtin module is no alias of the module" {
    const source = "const native_arch = @import(\"builtin\").cpu.arch;\n\nfn run() void {\n" ++
        "    if (native_arch.isX86()) {}\n}\n";

    try testing.expect_anchors(@This(), .zig, source, &.{.{ 1, 21 }});
}

test "a marker inside a longer name is no marker" {
    const source = "fn run() void {\n    if (my_build_options.enabled) {}\n}\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "every odin build constant is a marker matched as a whole name" {
    const endian = "run :: proc() {\n\twhen ODIN_ENDIAN == .Little {\n\t\tship()\n\t}\n}\n";
    const harness = "run :: proc() {\n\twhen ODIN_TEST {\n\t\tship()\n\t}\n}\n";
    const configured = "run :: proc() {\n\twhen ODIN_DEBUG_REGEX {\n\t\tship()\n\t}\n}\n";

    const leftmost = "run :: proc() {\n\twhen ODIN_ARCH == .amd64 && ODIN_OS == .Linux {\n" ++
        "\t\tship()\n\t}\n}\n";

    try testing.expect_anchors(@This(), .odin, endian, &.{.{ 2, 7 }});
    try testing.expect_quiet(@This(), .odin, harness);
    try testing.expect_quiet(@This(), .odin, configured);
    try testing.expect_anchors(@This(), .odin, leftmost, &.{.{ 2, 7 }});
}

test "a zig build field below the line of its branch or constant is reported" {
    const source = "const builtin = @import(\"builtin\");\n" ++
        "const held =\n    builtin." ++ "mode == .Debug;\n\n" ++
        "fn run(a: bool) u32 {\n    if (a and\n        builtin." ++
        "os.tag == .linux) return 1;\n" ++
        "    switch (\n        builtin." ++ "os.tag,\n    ) {\n        else => return 0,\n" ++
        "    }\n}\n";

    const option = "const flag =\n    build_options.tracing;\n";

    try expect_count(.zig, source, 3);
    try expect_count(.zig, option, 1);
}

test "a zig build options module aliased or named options is reported" {
    const aliased = "const options = @import(\"build_options\");\n\nfn run() void {\n" ++
        "    if (options.tracing) {}\n}\n";

    const custom = "const options = @import(\"options\");\n\nfn run() void {\n" ++
        "    if (options.tracing) {}\n}\n";

    const shadowed = "const options = @import(\"build_options\");\n\n" ++
        "fn run(options: anytype) void {\n    if (options.tracing) {}\n}\n";

    const plain = "fn run(options: anytype) void {\n    if (options.tracing) {}\n}\n";

    try expect_count(.zig, aliased, 2);
    try expect_count(.zig, custom, 2);
    try expect_count(.zig, shadowed, 1);
    try testing.expect_quiet(@This(), .zig, plain);
}

test "a zig build field passed as a call argument is quiet" {
    const quiet = "const builtin = @import(\"builtin\");\n" ++
        "const sp_reg_num = Dwarf.spRegNum(builtin.target.cpu.arch);\n\n" ++
        "fn run(failed: bool) void {\n    if (failed) g(builtin." ++ "mode);\n}\n";

    const branched = "const builtin = @import(\"builtin\");\n\nfn run() void {\n" ++
        "    if (builtin." ++ "mode == .Debug) g(1);\n}\n";

    try testing.expect_quiet(@This(), .zig, quiet);
    try expect_count(.zig, branched, 1);
}

test "a zig marker in a switch prong or typed initializer bound to a const reports" {
    const switch_inline = "const builtin = @import(\"builtin\");\n" ++
        "const wide = switch (tag) { .a => builtin." ++ "os.tag == .windows, .b => true };\n";

    const switch_multiline = "const builtin = @import(\"builtin\");\n" ++
        "const have_futex = switch (builtin." ++ "cpu.arch) {\n" ++
        "    .wasm32, .wasm64 => builtin." ++ "cpu.has(.wasm, .atomics),\n" ++
        "    else => true,\n};\n";

    const typed_init = "const builtin = @import(\"builtin\");\n" ++
        "const t = T{ .mode = builtin." ++ "mode };\n" ++
        "const a = [_]Mode{ builtin." ++ "mode };\n";

    const quiet = "const builtin = @import(\"builtin\");\n" ++
        "const S = struct {\n" ++
        "    fn run(tag: Tag) T {\n" ++
        "        var local = T{ .mode = builtin." ++ "mode };\n" ++
        "        _ = &local;\n" ++
        "        switch (tag) {\n" ++
        "            .a => g(builtin." ++ "mode),\n" ++
        "            .b => {},\n" ++
        "        }\n" ++
        "        return T{ .mode = builtin." ++ "mode };\n" ++
        "    }\n" ++
        "};\n";

    try expect_count(.zig, switch_inline, 1);
    try expect_count(.zig, switch_multiline, 2);
    try expect_count(.zig, typed_init, 2);
    try testing.expect_quiet(@This(), .zig, quiet);
}

test "a zig const binding after a container field reports" {
    const source = "const builtin = @import(\"builtin\");\n\n" ++
        "pub const S = struct {\n" ++
        "    value: u32,\n" ++
        "    const wide = builtin." ++ "cpu.arch == .x86_64;\n" ++
        "    /// Doc comment.\n" ++
        "    const agent = \"zig/\" ++ @import(\"builtin\").zig_version_string;\n" ++
        "};\n";

    try expect_count(.zig, source, 2);
}

test "a zig module alias with a type or through another alias is followed" {
    const typed = "const builtin: type = @import(\"builtin\");\n\n" ++
        "fn run() u32 {\n" ++
        "    if (builtin." ++ "os.tag == .linux) return 1;\n" ++
        "    return 0;\n}\n";

    const chained = "const builtin = @import(\"builtin\");\n" ++
        "const b2 = builtin;\n" ++
        "const b3: type = b2;\n\n" ++
        "fn run() u32 {\n" ++
        "    if (b2.os.tag == .linux) return 1;\n" ++
        "    if (b3.mode == .Debug) return 2;\n" ++
        "    return 0;\n}\n";

    const reverse_order = "const b2 = builtin;\n" ++
        "const builtin = @import(\"builtin\");\n\n" ++
        "fn run() u32 {\n" ++
        "    if (b2.os.tag == .linux) return 1;\n" ++
        "    return 0;\n}\n";

    const shadowed = "const builtin = @import(\"builtin\");\n\n" ++
        "fn run(builtin: anytype) u32 {\n" ++
        "    const b2 = builtin;\n" ++
        "    if (b2.os.tag == .linux) return 1;\n" ++
        "    return 0;\n}\n";

    try expect_count(.zig, typed, 1);
    try expect_count(.zig, chained, 2);
    try expect_count(.zig, reverse_order, 1);
    try testing.expect_quiet(@This(), .zig, shadowed);
}

test "a rust feature string containing test still reports" {
    const source =
        \\#[cfg(feature = "test-util")]
        \\fn a() {}
        \\#[cfg(feature = "test")]
        \\fn b() {}
        \\#[cfg(all(unix, feature = "test-util"))]
        \\fn c() {}
        \\#[cfg(not(feature = "test-util"))]
        \\fn d() {}
        \\#[cfg_attr(feature = "test-util", derive(Debug))]
        \\struct S;
        \\fn e() {
        \\    if cfg!(feature = "test-util") {}
        \\}
        \\
    ;

    try expect_count(.rust, source, 6);
}

test "a rust predicate mixing test with another atom reports and go target test files report" {
    const rust_source =
        \\#[cfg(any(test, feature = "x"))]
        \\fn a() {}
        \\#[cfg(all(test, unix))]
        \\fn b() {}
        \\#[cfg(all(not(test), windows))]
        \\fn c() {}
        \\
    ;

    try expect_count(.rust, rust_source, 3);

    const go_source = "package main\n\nfunc run() {}\n";

    var windows_test = try testing.analyze_at(@This(), .go, &.{
        .path = "x_windows_test.go",
        .source = go_source,
    });

    defer windows_test.deinit();

    var amd64_test = try testing.analyze_at(@This(), .go, &.{
        .path = "x_amd64_test.go",
        .source = go_source,
    });

    defer amd64_test.deinit();

    var plain_test = try testing.analyze_at(@This(), .go, &.{
        .path = "x_test.go",
        .source = go_source,
    });

    defer plain_test.deinit();

    try std.testing.expectEqual(@as(u32, 1), windows_test.count());
    try std.testing.expectEqual(@as(u32, 1), amd64_test.count());
    try std.testing.expectEqual(@as(u32, 0), plain_test.count());
}

test "a rust cfg marker written with spaces inside the attribute or macro is reported" {
    const reported =
        \\#[ cfg ( unix ) ]
        \\fn a() {}
        \\#[cfg (unix)]
        \\fn b() {}
        \\#[cfg_attr (unix, derive(Debug))]
        \\struct S;
        \\fn c() {
        \\    if cfg! (unix) {}
        \\}
        \\#![ cfg ( linux ) ]
        \\
    ;

    const quiet =
        \\#[ cfg ( test ) ]
        \\mod tests {}
        \\fn d() {
        \\    if cfg! ( test ) {}
        \\}
        \\
    ;

    try expect_count(.rust, reported, 5);
    try testing.expect_quiet(@This(), .rust, quiet);
}

test "an odin file whose name suffix selects the target is reported" {
    const source = "package main\n\ntarget_name :: \"linux\"\n";

    var linux_file = try testing.analyze_at(@This(), .odin, &.{
        .path = "core/os/dir_linux.odin",
        .source = source,
    });

    defer linux_file.deinit();

    var windows_file = try testing.analyze_at(@This(), .odin, &.{
        .path = "name_windows.odin",
        .source = source,
    });

    defer windows_file.deinit();

    var arch_file = try testing.analyze_at(@This(), .odin, &.{
        .path = "simd_amd64.odin",
        .source = source,
    });

    defer arch_file.deinit();

    var upper_file = try testing.analyze_at(@This(), .odin, &.{
        .path = "name_Darwin.odin",
        .source = source,
    });

    defer upper_file.deinit();

    var plain_file = try testing.analyze_at(@This(), .odin, &.{
        .path = "main.odin",
        .source = source,
    });

    defer plain_file.deinit();

    var bare_os_file = try testing.analyze_at(@This(), .odin, &.{
        .path = "linux.odin",
        .source = source,
    });

    defer bare_os_file.deinit();

    try std.testing.expectEqual(@as(u32, 1), linux_file.count());
    try std.testing.expectEqual(@as(u32, 1), windows_file.count());
    try std.testing.expectEqual(@as(u32, 1), arch_file.count());
    try std.testing.expectEqual(@as(u32, 1), upper_file.count());
    try std.testing.expectEqual(@as(u32, 0), plain_file.count());
    try std.testing.expectEqual(@as(u32, 0), bare_os_file.count());
}
