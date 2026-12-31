const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const python_docstring = @import("python_docstring.zig");
const scan = scylla.scan;

const Header = struct {
    closer: ?[]const u8,
    continued: bool,
    margin: ?u32,

    const empty: Header = .{ .closer = null, .continued = false, .margin = null };

    fn read(header: *Header, language: scylla.Language, raw: []const u8) Reading {
        assert(raw.len <= std.math.maxInt(u32));

        const line = std.mem.trim(u8, raw, scan.ascii_whitespace);

        if (line.len == 0) return header.part();

        const opening = header.closer == null and opens_a_block(language, line);

        if (header.closer == null) {
            if (package_allowed(language, line)) return header.part();
            if (!opens_a_comment(language, line)) return .code;
        }

        const closer_next: ?[]const u8 = switch (closer_after(language, line, header.closer)) {
            .closed => null,
            .code => return .code,
            .open => |held| held,
        };

        if (opening) {
            header.* = .empty;
            header.margin = opening_column(language, raw);
        }

        const illustrated = !opening and header.sets_apart(raw);

        if (!illustrated) {
            const resumed = header.continued and opens_in_lower_case(line);

            if (!resumed) {
                if (claims_generation(language, line)) return .claim;
            }
        }

        const was_block = opening or header.closer != null;

        header.continued = continues_a_sentence(line);
        header.closer = closer_next;

        if (was_block) {
            if (header.closer == null) header.margin = null;
        }

        return .comment;
    }

    fn read_docstring(
        header: *Header,
        source: []const u8,
        options: struct { end: u32, is_read: bool, start: u32 },
    ) DocstringReading {
        assert(options.start <= options.end);
        assert(options.end <= source.len);

        if (header.closer != null) return .absent;
        if (!opens_python_code(source[options.start..options.end])) return .absent;
        if (options.is_read) return .code;

        var storage: python_docstring.Storage = undefined;
        const docstring = python_docstring.read(source, options.start, &storage) orelse
            return .code;

        if (!docstring.joined) return .single;
        if (header.claims_docstring(docstring.text)) return .claim;

        assert(docstring.end > options.start);

        return .{ .joined = docstring.end };
    }

    fn claims_docstring(header: *Header, text: []const u8) bool {
        assert(header.closer == null);
        assert(text.len <= std.math.maxInt(u32));

        header.* = .empty;
        defer header.* = .empty;

        var lines = std.mem.splitScalar(u8, text, '\n');

        for (0..text.len + 1) |_| {
            const raw = lines.next() orelse break;
            const line = std.mem.trim(u8, raw, scan.ascii_whitespace);

            if (line.len == 0) {
                header.continued = false;

                continue;
            }

            if (header.opens_a_sentence(&.{ .line = line, .raw = raw })) {
                if (claims_generation(.python, line)) return true;
            }

            header.continued = continues_a_sentence(line);
        }

        return false;
    }

    fn opens_a_sentence(
        header: *Header,
        options: *const struct { line: []const u8, raw: []const u8 },
    ) bool {
        assert(options.line.len > 0);
        assert(options.raw.len >= options.line.len);

        if (header.sets_apart(options.raw)) return false;
        if (header.continued) return !opens_in_lower_case(options.line);
        return true;
    }

    fn part(header: *Header) Reading {
        assert(header.margin == null or header.margin.? <= std.math.maxInt(u32));

        header.continued = false;
        if (header.closer == null) header.margin = null;

        assert(!header.continued);

        return .comment;
    }

    fn sets_apart(header: *Header, raw: []const u8) bool {
        assert(raw.len > 0);

        if (!holds_a_word(raw)) return false;

        const in_block = if (header.closer) |held|
            std.mem.eql(u8, held, block_comment_close)
        else
            false;

        const column = text_column(raw, in_block);

        const margin = header.margin orelse {
            header.margin = column;

            return false;
        };

        return column >= margin + example_indentation;
    }
};

const CloserState = union(enum) {
    closed,
    code,
    open: []const u8,
};

const DocstringOpener = struct {
    closer: []const u8,
    opener: []const u8,
};

const DocstringReading = union(enum) {
    absent,
    claim,
    code,
    joined: u32,
    single,
};

const Reading = enum {
    claim,
    code,
    comment,
};

const block_comment_close = "*/";
const block_comment_open = "/*";
const block_tab_width: u32 = 4;
const byte_order_mark = "\xef\xbb\xbf";
const comment_leaders = "!#*/ \t";
const comment_openers = [_][]const u8{ "#", "/*", "//" };
const docstring_openers = [_]DocstringOpener{
    .{ .closer = "\"\"\"", .opener = "\"\"\"" },
    .{ .closer = "'''", .opener = "'''" },
    .{ .closer = "\"\"\"", .opener = "R\"\"\"" },
    .{ .closer = "'''", .opener = "R'''" },
    .{ .closer = "\"\"\"", .opener = "U\"\"\"" },
    .{ .closer = "'''", .opener = "U'''" },
    .{ .closer = "\"\"\"", .opener = "r\"\"\"" },
    .{ .closer = "'''", .opener = "r'''" },
    .{ .closer = "\"\"\"", .opener = "u\"\"\"" },
    .{ .closer = "'''", .opener = "u'''" },
    .{ .closer = "\"", .opener = "\"" },
    .{ .closer = "'", .opener = "'" },
    .{ .closer = "\"", .opener = "R\"" },
    .{ .closer = "'", .opener = "R'" },
    .{ .closer = "\"", .opener = "U\"" },
    .{ .closer = "'", .opener = "U'" },
    .{ .closer = "\"", .opener = "r\"" },
    .{ .closer = "'", .opener = "r'" },
    .{ .closer = "\"", .opener = "u\"" },
    .{ .closer = "'", .opener = "u'" },
};
const docstring_quote_length: u32 = 3;
const edit_warning = "DO NOT EDIT";
const encoding_words = [_][]const u8{ "coding:", "coding=" };
const example_indentation: u32 = 4;
const file_generated_phrases = [_][]const u8{ "generated by", "generated from" };
const generated_marker = "@generated";

const generated_headers = [_][]const u8{
    "auto-generated",
    "autogenerated",
    "automatically generated",
    "code generated",
    "file generated",
    "generated by",
    "generated code",
    "generated from",
    "this is a generated file",
    "this is an auto-generated file",
    "this is an autogenerated file",
    "this is an automatically generated file",
    "this is generated file",
};

const generated_states = [_][]const u8{
    "auto-generated",
    "autogenerated",
    "automatically generated",
    "generated",
};

const generated_subjects = [_][]const u8{
    "this code is ",
    "this code was ",
    "this file is ",
    "this file was ",
    "this is ",
};

const generated_word = "generated";
const minified_bytes_min: u64 = 1_024;
const minified_line_average_min: u64 = 400;
const modify_warning = "DO NOT MODIFY";
const package_opener = "package ";
const ruling_characters = "-= ";

const scaffold_phrases = [_][]const u8{
    "django-admin startapp",
    "django-admin startproject",
    "django-admin.py startapp",
    "django-admin.py startproject",
};

const shebang = "#!";
const tab_width: u32 = 8;
const warning_prefix = "warning:";

pub fn is_generated(language: scylla.Language, source: []const u8) bool {
    assert(source.len <= std.math.maxInt(u32));

    const unmarked = if (std.mem.startsWith(u8, source, byte_order_mark))
        source[byte_order_mark.len..]
    else
        source;

    var docstring_read = false;
    var header: Header = .empty;
    var start: u32 = 0;

    for (0..unmarked.len + 1) |_| {
        if (start >= unmarked.len) break;

        const end = scan.line_end(unmarked, start);

        assert(end <= unmarked.len);

        if (language == .python) {
            const reading = header.read_docstring(unmarked, .{
                .end = end,
                .is_read = docstring_read,
                .start = start,
            });

            switch (reading) {
                .absent => {},
                .claim => return true,
                .code => return false,
                .joined => |docstring_end| {
                    docstring_read = true;
                    start = docstring_end;

                    continue;
                },
                .single => docstring_read = true,
            }
        }

        switch (header.read(language, unmarked[start..end])) {
            .claim => return true,
            .code => {
                if (language == .javascript) return is_minified_javascript(unmarked[start..]);
                return false;
            },
            .comment => {},
        }

        if (end == unmarked.len) break;

        start = end + 1;
    }

    return false;
}

fn is_minified_javascript(code: []const u8) bool {
    assert(code.len <= std.math.maxInt(u32));

    if (code.len < minified_bytes_min) return false;

    var bytes_total: u64 = 0;
    var line_count: u64 = 0;
    var start: u32 = 0;

    for (0..code.len + 1) |_| {
        if (start >= code.len) break;

        const end = scan.line_end(code, start);

        assert(end <= code.len);

        const trimmed = std.mem.trim(u8, code[start..end], scan.ascii_whitespace);

        if (trimmed.len > 0) {
            bytes_total += trimmed.len;
            line_count += 1;
        }

        if (end == code.len) break;

        start = end + 1;
    }

    if (line_count == 0) return false;
    if (bytes_total < minified_bytes_min) return false;
    return bytes_total >= line_count * minified_line_average_min;
}

fn claims_generation(language: scylla.Language, line: []const u8) bool {
    assert(line.len > 0);

    if (std.mem.find(u8, line, generated_marker) != null) return true;

    const opened = if (docstring_opener(language, line)) |held| line[held.opener.len..] else line;
    const text = strip_warning_prefix(std.mem.trimStart(u8, opened, comment_leaders));
    if (scaffolds_once(text)) return false;

    if (opens_with_warning(&.{ .text = text, .warning = edit_warning })) return true;
    if (opens_with_warning(&.{ .text = text, .warning = modify_warning })) return true;

    const ruled = std.mem.trimStart(u8, text, ruling_characters);

    if (opens_with_a_phrase(ruled, &.{generated_word})) {
        if (contains_ignore_case(&.{ .haystack = text, .needle = edit_warning })) return true;
        if (contains_ignore_case(&.{ .haystack = text, .needle = modify_warning })) return true;
    }

    if (claims_file_generation(text)) return true;

    for (generated_subjects) |subject| {
        if (!std.ascii.startsWithIgnoreCase(text, subject)) continue;
        if (opens_with_a_phrase(text[subject.len..], &generated_states)) return true;
    }

    return opens_with_a_phrase(text, &generated_headers);
}

fn opens_with_warning(options: *const struct { text: []const u8, warning: []const u8 }) bool {
    assert(options.text.len <= std.math.maxInt(u32));
    assert(options.warning.len > 0);

    if (!std.mem.startsWith(u8, options.text, options.warning)) return false;
    if (options.text.len == options.warning.len) return true;
    return !std.ascii.isAlphanumeric(options.text[options.warning.len]);
}

fn strip_warning_prefix(text: []const u8) []const u8 {
    assert(text.len <= std.math.maxInt(u32));

    if (!std.ascii.startsWithIgnoreCase(text, warning_prefix)) return text;

    const rest = std.mem.trimStart(u8, text[warning_prefix.len..], scan.ascii_whitespace);

    assert(rest.len <= text.len);

    return rest;
}

fn claims_file_generation(text: []const u8) bool {
    assert(text.len <= std.math.maxInt(u32));

    const space = std.mem.findAny(u8, text, " \t") orelse return false;
    const head = text[0..space];
    if (std.mem.findScalar(u8, head, '.') == null) return false;

    const tail = std.mem.trimStart(u8, text[space..], " \t");

    assert(tail.len <= text.len);

    return opens_with_a_phrase(tail, &file_generated_phrases);
}

fn closer_after(
    language: scylla.Language,
    line: []const u8,
    closer: ?[]const u8,
) CloserState {
    assert(line.len > 0);
    assert(closer == null or closer.?.len > 0);

    if (closer) |held| {
        if (std.mem.eql(u8, held, block_comment_close)) {
            return closer_missing(&.{ .closer = held, .text = line });
        }

        return docstring_closer(&.{ .closer = held, .text = line });
    }

    if (std.mem.startsWith(u8, line, block_comment_open)) {
        return closer_missing(&.{
            .closer = block_comment_close,
            .text = line[block_comment_open.len..],
        });
    }

    const held = docstring_opener(language, line) orelse return .closed;

    return docstring_closer(&.{ .closer = held.closer, .text = line[held.opener.len..] });
}

fn docstring_closer(options: *const struct { closer: []const u8, text: []const u8 }) CloserState {
    assert(options.closer.len == 1 or options.closer.len == docstring_quote_length);
    assert(options.text.len <= std.math.maxInt(u32));

    var index: usize = 0;
    var escaped_end = false;

    for (0..options.text.len + 1) |_| {
        if (index >= options.text.len) break;

        if (options.text[index] == '\\') {
            if (index + 1 >= options.text.len) {
                escaped_end = true;

                break;
            }

            index += 2;

            continue;
        }

        if (std.mem.startsWith(u8, options.text[index..], options.closer)) {
            const tail = std.mem.trim(
                u8,
                options.text[index + options.closer.len ..],
                scan.ascii_whitespace,
            );

            if (tail.len == 0) return .closed;
            if (tail[0] == '#') return .closed;
            if (tail[0] == ';') return .closed;
            return .code;
        }

        index += 1;
    }

    if (options.closer.len == 1) {
        if (!escaped_end) return .code;
    }

    return .{ .open = options.closer };
}

fn closer_missing(options: *const struct { closer: []const u8, text: []const u8 }) CloserState {
    assert(options.text.len <= std.math.maxInt(u32));
    assert(options.closer.len > 0);

    if (std.mem.find(u8, options.text, options.closer) != null) return .closed;
    return .{ .open = options.closer };
}

fn opening_column(language: scylla.Language, raw: []const u8) ?u32 {
    assert(raw.len > 0);

    var index: usize = 0;
    var column: u32 = 0;

    for (raw) |byte| {
        if (byte != ' ') {
            if (byte != '\t') break;
        }

        column += if (byte == '\t') tab_width - column % tab_width else 1;
        index += 1;
    }

    const rest = raw[index..];

    const opener_length: usize = if (std.mem.startsWith(u8, rest, block_comment_open))
        block_comment_open.len
    else if (docstring_opener(language, rest)) |held|
        held.opener.len
    else
        0;

    assert(opener_length <= rest.len);

    column += @intCast(opener_length);

    const after_opener = rest[opener_length..];
    var lead: usize = 0;

    for (after_opener) |byte| {
        if (std.mem.findScalar(u8, comment_leaders, byte) == null) break;

        column += if (byte == '\t') tab_width - column % tab_width else 1;
        lead += 1;
    }

    assert(column <= raw.len * tab_width);

    if (!holds_a_word(after_opener[lead..])) return null;
    return column;
}

fn package_allowed(language: scylla.Language, line: []const u8) bool {
    assert(line.len > 0);

    if (language != .go) {
        if (language != .odin) return false;
    }

    return std.mem.startsWith(u8, line, package_opener);
}

fn contains_ignore_case(options: *const struct { haystack: []const u8, needle: []const u8 }) bool {
    assert(options.haystack.len <= std.math.maxInt(u32));
    assert(options.needle.len > 0);

    if (options.haystack.len < options.needle.len) return false;

    const last = options.haystack.len - options.needle.len + 1;

    for (0..last) |offset| {
        if (std.ascii.startsWithIgnoreCase(options.haystack[offset..], options.needle)) return true;
    }

    return false;
}

fn continues_a_sentence(line: []const u8) bool {
    assert(line.len > 0);

    if (std.mem.startsWith(u8, line, shebang)) return false;
    if (std.mem.find(u8, line, block_comment_close) != null) return false;
    if (names_an_encoding(line)) return false;

    const text = std.mem.trimStart(u8, line, comment_leaders);
    if (text.len == 0) return false;

    const last = text[text.len - 1];

    return std.ascii.isAlphanumeric(last) or last == ',';
}

fn docstring_opener(language: scylla.Language, line: []const u8) ?DocstringOpener {
    assert(line.len > 0);

    if (language != .python) return null;

    for (docstring_openers) |held| {
        assert(held.opener.len >= held.closer.len);

        if (std.mem.startsWith(u8, line, held.opener)) return held;
    }

    return null;
}

fn holds_a_word(line: []const u8) bool {
    assert(line.len <= std.math.maxInt(u32));

    for (line) |byte| {
        if (std.ascii.isAlphanumeric(byte)) return true;
    }

    return false;
}

fn names_an_encoding(line: []const u8) bool {
    assert(line.len > 0);

    if (line[0] != '#') return false;

    for (encoding_words) |word| {
        assert(word.len > 0);

        if (std.mem.find(u8, line, word) != null) return true;
    }

    return false;
}

fn opens_a_block(language: scylla.Language, line: []const u8) bool {
    assert(line.len > 0);

    if (std.mem.startsWith(u8, line, block_comment_open)) return true;
    return docstring_opener(language, line) != null;
}

fn opens_a_comment(language: scylla.Language, line: []const u8) bool {
    assert(line.len > 0);

    for (comment_openers) |opener| {
        assert(opener.len > 0);

        if (std.mem.startsWith(u8, line, opener)) return true;
    }

    return docstring_opener(language, line) != null;
}

fn opens_python_code(raw: []const u8) bool {
    assert(raw.len <= std.math.maxInt(u32));

    const line = std.mem.trim(u8, raw, scan.ascii_whitespace);
    if (line.len == 0) return false;
    return line[0] != '#';
}

fn opens_in_lower_case(line: []const u8) bool {
    assert(line.len > 0);

    const text = std.mem.trimStart(u8, line, comment_leaders);
    if (text.len == 0) return false;

    return std.ascii.isLower(text[0]);
}

fn opens_with_a_phrase(text: []const u8, phrases: []const []const u8) bool {
    assert(text.len <= std.math.maxInt(u32));
    assert(phrases.len > 0);

    for (phrases) |phrase| {
        if (!std.ascii.startsWithIgnoreCase(text, phrase)) continue;
        if (text.len == phrase.len) return true;
        if (!std.ascii.isAlphanumeric(text[phrase.len])) return true;
    }

    return false;
}

fn scaffolds_once(text: []const u8) bool {
    comptime assert(scaffold_phrases.len > 0);
    assert(text.len <= std.math.maxInt(u32));

    for (scaffold_phrases) |phrase| {
        assert(phrase.len > 0);

        if (contains_ignore_case(&.{ .haystack = text, .needle = phrase })) return true;
    }

    return false;
}

fn text_column(line: []const u8, in_block: bool) u32 {
    assert(line.len <= std.math.maxInt(u32));

    var column: u32 = 0;
    var saw_leader = false;

    for (line) |byte| {
        if (std.mem.findScalar(u8, comment_leaders, byte) == null) break;

        if (byte == '\t') {
            const tabbed = in_block and !saw_leader;
            const width = if (tabbed) block_tab_width else tab_width;

            column += width - column % width;
        } else {
            if (byte != ' ') saw_leader = true;

            column += 1;
        }
    }

    assert(column <= line.len * tab_width);

    return column;
}

test "a generated header marks the file wherever the header ends" {
    const licensed = "//go:build !ignore_autogenerated\n\n/*\nCopyright The Authors.\n\n" ++
        "Licensed under the Apache License.\n*/\n\n" ++
        "// Code generated by deepcopy-gen. DO NOT EDIT.\n\npackage v1\n";

    const migration = "# Generated by Django 6.1.4 on 2026-12-09 22:35\n\n" ++
        "from django.db import migrations\n";

    const features = "//! This file is auto-generated by tools/update_cpu_features.zig.\n\n" ++
        "const std = @import(\"std\");\n";

    const protobuf = "# -*- coding: utf-8 -*-\n" ++
        "# Generated by the protocol buffer compiler.  DO NOT EDIT!\n";

    const thrift = "#\n# Autogenerated by Thrift Compiler (0.19.0)\n#\n";

    const configured = "//! DO NOT EDIT\n//! Configuration options for ZLS.\n" ++
        "//! GENERATED BY src/tools/config_gen.zig\n\nenable_snippets: bool = true,\n";

    const fiat = "// Autogenerated: 'word_by_word_montgomery' --lang Zig\n";
    const oracle = "//! This file is generated, do not edit manually!\n";
    const bindgen = "\xef\xbb\xbf/* automatically generated by rust-bindgen */\n";
    const prost = "// This file is @generated by prost-build.\n";

    try std.testing.expect(is_generated(.go, licensed));
    try std.testing.expect(is_generated(.python, migration));
    try std.testing.expect(is_generated(.zig, features));
    try std.testing.expect(is_generated(.zig, fiat));
    try std.testing.expect(is_generated(.zig, oracle));
    try std.testing.expect(is_generated(.rust, bindgen));
    try std.testing.expect(is_generated(.rust, prost));
    try std.testing.expect(is_generated(.python, protobuf));
    try std.testing.expect(is_generated(.python, thrift));
    try std.testing.expect(is_generated(.zig, configured));
}

test "a claim below a package line or inside a module docstring marks the file" {
    const builders = "// rexcode, original author\n\npackage rexcode_arm64\n\n// ====\n" ++
        "// GENERATED FILE - DO NOT EDIT\n// ====\n\nimport \"core:fmt\"\n";

    const table = "package _weierstrass\n\n/*\n\t------ GENERATED ------ DO NOT EDIT ------\n*/\n";
    const grammar = "package spirv\n\n// GENERATED from spirv.core.grammar.json by gen.odin.\n";
    const encoded = "package arm32\n\n// GENERATED by ../gen.odin -- DO NOT EDIT.\n";
    const produced = "//! This is a generated file, produced by codegen.py\n//! Read only.\n";

    const synced = "\"\"\"This file is automatically generated from the file\n" ++
        "'test_models.py'\n\"\"\"\n\nimport os\n";

    const opened = "\"\"\"\nGenerated by tools/sync.py.\n\"\"\"\n\nimport os\n";
    const raw = "# coding: utf-8\nr'''Generated by tools/sync.py.'''\n\nimport os\n";
    const encoded_first = "# coding: utf-8\n# Generated by tools/sync.py.\n";
    const blocked = "// rexcode tables\n/* Generated by tools/sync.py. */\n";

    try std.testing.expect(is_generated(.odin, builders));
    try std.testing.expect(is_generated(.odin, table));
    try std.testing.expect(is_generated(.odin, grammar));
    try std.testing.expect(is_generated(.odin, encoded));
    try std.testing.expect(is_generated(.zig, produced));
    try std.testing.expect(is_generated(.python, synced));
    try std.testing.expect(is_generated(.python, opened));
    try std.testing.expect(is_generated(.python, raw));
    try std.testing.expect(is_generated(.python, encoded_first));
    try std.testing.expect(is_generated(.odin, blocked));
}

test "a header that writes about generated files or a claim below code marks nothing" {
    const quoting = "// Package gen writes files that open with this line:\n//\n" ++
        "// \"Code generated by gen. DO NOT EDIT.\"\npackage gen\n";

    const listing = "//! Two directories:\n//!\n" ++
        "//! - generated code in `out`, which carries no test\n";

    const imported = "package gen\n\nimport \"core:fmt\"\n\n// GENERATED FILE - DO NOT EDIT\n";

    const documented = "\"\"\"Primitive ops.\n\n" ++
        "Most ops are automatically generated by matching.\n\"\"\"\n";

    const closed = "\"\"\"Sync the models.\"\"\"\n\nHEADER = 1\n# Generated by tools/sync.py.\n";
    const assigned = "packages = 3\n# Generated by tools/sync.py.\n";

    try std.testing.expect(!is_generated(.go, quoting));
    try std.testing.expect(!is_generated(.zig, listing));
    try std.testing.expect(!is_generated(.odin, imported));
    try std.testing.expect(!is_generated(.python, documented));
    try std.testing.expect(!is_generated(.python, closed));
    try std.testing.expect(!is_generated(.python, assigned));
}

test "prose about editing or generation is no generated header" {
    const pool = "//! Limits for the pool. Do not edit them without a migration.\n" ++
        "var counter: u32 = 0;\n";

    const spoken = "// Do not edit without a review.\nfn main() {}\n";
    const late = "fn main() {}\n// Code generated by tool. DO NOT EDIT.\n";
    const bytecode = "// Generated bytecode is cached.\nfn main() {}\n";
    const tables = "// This file is part of the generated tables.\n";
    const tagged = "//go:build !ignore_autogenerated\n\npackage v1\n";

    const wrapped = "# Note that not all possible configuration values are present in this\n" ++
        "# autogenerated file.\n\nproject = \"requests\"\n";

    try std.testing.expect(!is_generated(.zig, pool));
    try std.testing.expect(!is_generated(.rust, spoken));
    try std.testing.expect(!is_generated(.rust, late));
    try std.testing.expect(!is_generated(.rust, bytecode));
    try std.testing.expect(!is_generated(.rust, tables));
    try std.testing.expect(!is_generated(.go, tagged));
    try std.testing.expect(!is_generated(.python, wrapped));
}

test "an example indented past the text of its comment makes no claim" {
    const template = "#!/usr/bin/env python3\n\"\"\"\ntakes a template and writes a file:\n\n" ++
        "        /*\n         **  This file was autogenerated from a template  DO NOT EDIT!!**\n" ++
        "         */\n\n\"\"\"\n\nimport os\n";

    const opening_example = "\"\"\"Writes the module below.\n\n" ++
        "        Generated by writer.py\n\"\"\"\n\ndef f(x):\n    return f(x)\n";

    const package = "// Package gen writes files that open with this line:\n//\n" ++
        "//\tCode generated by gen. DO NOT EDIT.\npackage gen\n";

    const client = "# coding: utf-8\n\n\"\"\"\n    Pet Store\n\n    Version: 1.0.0\n" ++
        "    Generated by OpenAPI Generator (https://openapi-generator.tech)\n\"\"\"\n";

    const centred = "// ======\n//          GENERATED FILE - DO NOT EDIT\n// ======\n";
    const separate = "// A short note.\n\n//          Code generated by gen.\n";

    try std.testing.expect(!is_generated(.python, template));
    try std.testing.expect(!is_generated(.python, opening_example));
    try std.testing.expect(!is_generated(.go, package));
    try std.testing.expect(is_generated(.python, client));
    try std.testing.expect(is_generated(.rust, centred));
    try std.testing.expect(is_generated(.rust, separate));
}

test "a django startproject or startapp header is no generated file" {
    const settings = "\"\"\"\nDjango settings for portal project.\n\n" ++
        "Generated by 'django-admin startproject' using Django 6.1.\n\"\"\"\n\n" ++
        "INSTALLED_APPS = []\n";

    const app = "\"\"\"\nGenerated by 'django-admin startapp' using Django 6.1.\n\"\"\"\n\n" ++
        "from django.db import models\n";

    const legacy = "\"\"\"\nGenerated by 'django-admin.py startproject' using Django 1.11.\n" ++
        "\"\"\"\n";

    const migration = "# Generated by Django 6.1.4 on 2026-12-09 22:35\n\n" ++
        "from django.db import migrations\n";

    try std.testing.expect(!is_generated(.python, settings));
    try std.testing.expect(!is_generated(.python, app));
    try std.testing.expect(!is_generated(.python, legacy));
    try std.testing.expect(is_generated(.python, migration));
}

test "a package line stays open only in go and odin, and python docstrings take all str forms" {
    const python_package = "package = \"demo\"\n# Generated by tool.\ndef f(x):\n    return f(x)\n";
    const u_triple = "u\"\"\"Generated by protoc.\"\"\"\ndef f(x):\n    return f(x)\n";
    const upper_u_triple = "U\"\"\"Generated by protoc.\"\"\"\ndef f(x):\n    return f(x)\n";
    const single_double = "\"Generated by protoc.\"\ndef f(x):\n    return f(x)\n";
    const single_single = "'Generated by protoc.'\ndef f(x):\n    return f(x)\n";
    const raw_single = "r\"Generated by protoc.\"\ndef f(x):\n    return f(x)\n";
    const unicode_single = "u\"Generated by protoc.\"\ndef f(x):\n    return f(x)\n";
    const expression_string = "\"Generated by \" + name\ndef f(x):\n    return f(x)\n";
    const string_bytes = "b\"Generated by protoc.\"\ndef f(x):\n    return f(x)\n";
    const f_string = "f\"Generated by protoc.\"\ndef f(x):\n    return f(x)\n";

    try std.testing.expect(!is_generated(.python, python_package));
    try std.testing.expect(is_generated(.python, u_triple));
    try std.testing.expect(is_generated(.python, upper_u_triple));
    try std.testing.expect(is_generated(.python, single_double));
    try std.testing.expect(is_generated(.python, single_single));
    try std.testing.expect(is_generated(.python, raw_single));
    try std.testing.expect(is_generated(.python, unicode_single));
    try std.testing.expect(!is_generated(.python, expression_string));
    try std.testing.expect(!is_generated(.python, string_bytes));
    try std.testing.expect(!is_generated(.python, f_string));
}

test "TIGER-816 a joined, nested, or continued docstring is part of the header" {
    const body = "def f(x):\n    return f(x)\n";
    const joined = "\"Generated by \" \"protoc.\"\n" ++ body;
    const split = "\"Gener\" \"ated by protoc.\"\n" ++ body;
    const nested = "(\"Generated by protoc.\")\n" ++ body;
    const spread = "(\n    \"Generated by protoc.\"\n)\n" ++ body;
    const continued = "\"Generated by protoc.\" \\\n\n" ++ body;

    try std.testing.expect(is_generated(.python, joined));
    try std.testing.expect(is_generated(.python, split));
    try std.testing.expect(is_generated(.python, nested));
    try std.testing.expect(is_generated(.python, spread));
    try std.testing.expect(is_generated(.python, continued));

    const below = "(\"A module.\")\n# Generated by protoc.\n" ++ body;

    try std.testing.expect(is_generated(.python, below));

    const computed = "\"\"\"Generated by protoc.\n\"\"\" + name\n" ++ body;
    const tuple = "(\"Generated by protoc.\",)\n" ++ body;
    const second = "\"\"\"A module.\"\"\"\n\"\"\"Generated by protoc.\"\"\"\n" ++ body;
    const prose = "(\"Describe how files are \"\n \"generated by protoc.\")\n" ++ body;

    try std.testing.expect(!is_generated(.python, computed));
    try std.testing.expect(!is_generated(.python, tuple));
    try std.testing.expect(!is_generated(.python, second));
    try std.testing.expect(!is_generated(.python, prose));
}

test "javascript and typescript generated headers in alternative wordings mark the file" {
    const cases = [_]struct { language: scylla.Language, source: []const u8 }{
        .{
            .language = .typescript,
            .source = "// This is generated from /utils/protocol-types-generator/index.js\n" ++
                "export namespace Protocol {}\n",
        },
        .{
            .language = .javascript,
            .source = "/* index.svelte.js generated by Svelte VERSION */\nexport const x = 1;\n",
        },
        .{
            .language = .typescript,
            .source = "/** @license */\n\n// THIS CODE IS GENERATED - DO NOT MODIFY.\n" ++
                "export default [];\n",
        },
        .{
            .language = .javascript,
            .source = "/*\nGenerated file, do NOT edit\n*/\nexport default [];\n",
        },
        .{
            .language = .typescript,
            .source = "// THIS IS GENERATED FILE. DO NOT MODIFY.\nexport const x = 1;\n",
        },
        .{
            .language = .javascript,
            .source = "/*\n * WARNING: This file is autogenerated using the script.\n */\n" ++
                "module.exports = {};\n",
        },
        .{
            .language = .typescript,
            .source = "// file generated from PHP53Schema.xml\nexport const x = 1;\n",
        },
        .{
            .language = .javascript,
            .source = "// generated during release, do not modify\nexport const v = '1';\n",
        },
        .{
            .language = .typescript,
            .source = "/** Declaration module describing the debug protocol.\n" ++
                "\tAuto-generated from json schema. Do not edit manually.\n*/\n" ++
                "declare namespace DebugProtocol {}\n",
        },
    };

    for (cases) |case| {
        try std.testing.expect(is_generated(case.language, case.source));
    }

    const prose = "// Generated files land in src/protocol/generated/\nexport const x = 1;\n";

    const nested_example = "/** Writes headers like:\n" ++
        "\t\tAuto-generated from json schema.\n*/\nexport const x = 1;\n";

    try std.testing.expect(!is_generated(.javascript, prose));
    try std.testing.expect(!is_generated(.typescript, nested_example));
}

test "a minified javascript bundle counts as generated while ordinary javascript does not" {
    const gpa = std.testing.allocator;
    var bundle: std.ArrayList(u8) = .empty;
    defer bundle.deinit(gpa);

    try bundle.appendSlice(gpa, "/*! jQuery v3.7.1 | (c) OpenJS Foundation */\n");

    for (0..120) |_| try bundle.appendSlice(gpa, "function a(b){return b+1;}");

    try bundle.append(gpa, '\n');

    try std.testing.expect(is_generated(.javascript, bundle.items));
    try std.testing.expect(!is_generated(.typescript, bundle.items));

    var normal: std.ArrayList(u8) = .empty;
    defer normal.deinit(gpa);

    const snippet = "export function step(value) {\n    return value;\n}\n";

    for (0..80) |_| try normal.appendSlice(gpa, snippet);

    try std.testing.expect(!is_generated(.javascript, normal.items));
    try std.testing.expect(!is_generated(.javascript, "export const x = 1;\n"));
}

test "a header opening with DO NOT MODIFY marks the file generated" {
    const cases = [_]struct { language: scylla.Language, source: []const u8 }{
        .{ .language = .python, .source = "# DO NOT MODIFY\ng = lambda v: v\n" },
        .{ .language = .python, .source = "# DO NOT MODIFY.\ng = lambda v: v\n" },
        .{ .language = .python, .source = "# DO NOT MODIFY THIS FILE\ng = lambda v: v\n" },
        .{ .language = .python, .source = "# WARNING: DO NOT MODIFY\ng = lambda v: v\n" },
        .{ .language = .javascript, .source = "// DO NOT MODIFY\nconst f = () => 1;\n" },
    };

    for (cases) |case| {
        try std.testing.expect(is_generated(case.language, case.source));
    }

    try std.testing.expect(!is_generated(.python, "# Do not modify.\ng = lambda v: v\n"));
    try std.testing.expect(!is_generated(.python, "# DO NOT MODIFYING\ng = lambda v: v\n"));
}
