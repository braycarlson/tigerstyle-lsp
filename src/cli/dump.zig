const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const classify = @import("../rules.zig").classify;
const cli = @import("../config.zig").options;
const languages = @import("../linter.zig").languages;
const Document = @import("../linter.zig").Document;
const Front = scylla.Front;
const Language = scylla.Language;
const Limits = @import("../limits.zig");
const Options = cli.Options;
const Reporter = @import("reporter.zig");
const SourceType = scylla.SourceType;
const Token = scylla.Token;
const Tokens = scylla.Tokens;
const log = scylla.log;

classified: scylla.ArrayType(Token),
document: Document,
io: std.Io,
output: Reporter,
parser: ?*Parser,
path: []const u8,
tokens: Tokens,

const Dump = @This();
pub const Error = std.mem.Allocator.Error || Reporter.Error || error{
    LanguageUnsupported,
    PathUnreadable,
    Usage,
};

const Parser = struct {
    front: Front,
    scratch: Front.Scratch,

    fn init(
        gpa: std.mem.Allocator,
        language: Language,
        capacity: *const Front.Capacity,
    ) std.mem.Allocator.Error!*Parser {
        assert(relexes(language));
        assert(capacity.token_count_max > 0);

        const parser = try gpa.create(Parser);
        errdefer gpa.destroy(parser);

        var syntax_capacity = capacity.*;

        syntax_capacity.semantic = null;

        try parser.front.init(gpa, &syntax_capacity, language);
        errdefer parser.front.deinit(gpa);

        try parser.scratch.init(gpa, &syntax_capacity, .initOne(language));

        return parser;
    }

    fn deinit(parser: *Parser, gpa: std.mem.Allocator) void {
        assert(relexes(parser.front.language));

        parser.scratch.deinit(gpa);
        parser.front.deinit(gpa);
        gpa.destroy(parser);
    }
};

const read_buffer_bytes: u32 = 1 << 12;

pub fn init(
    gpa: std.mem.Allocator,
    io: std.Io,
    options: *const Options,
    limits: *const Limits,
) Error!Dump {
    assert(options.mode == .tokens);
    assert(options.paths.count() == 1);

    const path = options.paths.get(0);
    const language = try language_checked(io, path, limits.path_bytes_max);
    var classified: scylla.ArrayType(Token) = try .init(gpa, limits.front.token_count_max);
    errdefer classified.deinit(gpa);

    var document: Document = try .init(gpa, &limits.document());
    errdefer document.deinit(gpa);

    var output: Reporter = try .init(gpa, io, &limits.reporter(), &.{
        .colored = false,
        .format = options.format,
        .output_file = options.output_file,
        .quiet = options.quiet,
        .silent = options.silent,
        .stderr = false,
    });

    errdefer output.deinit(gpa);

    const parser: ?*Parser = if (relexes(language))
        try Parser.init(gpa, language, &limits.front)
    else
        null;

    errdefer if (parser) |held| held.deinit(gpa);

    const tokens: Tokens = try .init(gpa, limits.front.token_count_max);

    return .{
        .classified = classified,
        .document = document,
        .io = io,
        .output = output,
        .parser = parser,
        .path = path,
        .tokens = tokens,
    };
}

fn language_checked(
    io: std.Io,
    path: []const u8,
    path_bytes_max: u32,
) error{ LanguageUnsupported, PathUnreadable }!Language {
    assert(path.len > 0);
    assert(path_bytes_max > 0);

    const shown = scylla.scan.utf8_or(&.{ .bytes = path, .fallback = "<path>" });

    if (std.mem.eql(u8, path, "-")) {
        log.line("error: tokens does not read standard input", .{});

        return error.LanguageUnsupported;
    }

    if (path.len > path_bytes_max) {
        log.line("error: cannot read {s}: {s}", .{
            shown,
            Document.open_failure_text(error.NameTooLong),
        });

        return error.PathUnreadable;
    }

    if (languages.of_path(path)) |language| return language;

    if (scylla.path.is_directory(io, path)) {
        log.line("error: cannot read {s}: {s}", .{
            shown,
            Document.open_failure_text(error.IsDirectory),
        });

        return error.PathUnreadable;
    }

    var opened = scylla.path.open(io, path) catch |err| {
        log.line("error: cannot read {s}: {s}", .{
            shown,
            Document.open_failure_text(open_failure_of(err)),
        });

        return error.PathUnreadable;
    };

    opened.close(io);
    log.line("error: no language lexes {s}", .{shown});

    return error.LanguageUnsupported;
}

fn open_failure_of(err: scylla.path.SystemError) Document.OpenFailureError {
    return switch (err) {
        error.AccessDenied, error.PermissionDenied => error.AccessDenied,
        error.FileNotFound, error.PathNotFound => error.FileNotFound,
        error.IsDirectory => error.IsDirectory,
        error.NameTooLong => error.NameTooLong,
        error.NotDirectory => error.NotDirectory,
        error.SymlinkLoop => error.SymlinkLoop,
        error.Unexpected => error.FileUnreadable,
    };
}

pub fn deinit(dump: *Dump, gpa: std.mem.Allocator) void {
    assert(dump.path.len > 0);
    assert(dump.classified.count() <= dump.classified.capacity());

    if (dump.parser) |held| held.deinit(gpa);

    dump.classified.deinit(gpa);
    dump.document.deinit(gpa);
    dump.output.deinit(gpa);
    dump.tokens.deinit(gpa);
    dump.* = undefined;
}

pub fn run(dump: *Dump) u8 {
    assert(dump.path.len > 0);

    const language = languages.of_path(dump.path) orelse {
        log.line("the path carries no language tigerstyle-lsp lexes", .{});

        return cli.exit_usage;
    };

    if (!dump.read(language)) return cli.exit_failure;

    const source = dump.document.file.text_bytes();
    const source_type = languages.source_type(language, dump.path);

    assert(source_type.language == language);

    dump.lex_into_classified(language, source_type, source);

    dump.print(languages.origins_of(language, source));
    dump.output.flush();

    return cli.exit_success;
}

fn lex_into_classified(
    dump: *Dump,
    language: Language,
    source_type: SourceType,
    source: []const u8,
) void {
    assert(source_type.language == language);
    assert(source.len <= std.math.maxInt(u32));

    dump.classified.clear();

    if (dump.parser) |held| {
        const parsed = held.front.parse(&held.scratch, source_type, source, &.{});

        if (parsed) |_| {
            dump.classified.push_slice(held.front.tokens());
            classify.vocabulary_bound(&held.front, source, dump.classified.slice());

            return;
        } else |err| switch (err) {
            error.BindingsExhausted,
            error.ChecksExhausted,
            error.DepthExceeded,
            error.DiagnosticsExhausted,
            error.EventsExhausted,
            error.FactsExhausted,
            error.NodesExhausted,
            error.ReferencesExhausted,
            error.ScopesExhausted,
            error.TagsExhausted,
            error.TokensExhausted,
            => {},
        }
    }

    dump.tokens.clear();

    dump.tokens.lex(source_type, source) catch |err| switch (err) {
        error.Truncated => log.line("the token stream did not fit the reserved buffer", .{}),
    };

    dump.classified.push_slice(dump.tokens.slice());
    classify.vocabulary(language, source, dump.classified.slice());
}

fn relexes(language: Language) bool {
    assert(languages.linted_set.contains(language));

    return switch (language) {
        .javascript, .typescript => true,
        else => false,
    };
}

fn read(dump: *Dump, language: Language) bool {
    assert(languages.linted_set.contains(language));

    const decode = languages.decode_of(language);
    const shown = scylla.scan.utf8_or(&.{ .bytes = dump.path, .fallback = "<path>" });

    var file = scylla.path.open(dump.io, dump.path) catch |err| {
        log.line("error: cannot read {s}: {s}", .{
            shown,
            Document.open_failure_text(open_failure_of(err)),
        });

        return false;
    };

    defer file.close(dump.io);

    var buffer: [read_buffer_bytes]u8 = undefined;
    var reader = file.reader(dump.io, &buffer);

    dump.document.file.text_read(&reader.interface, decode) catch |err| switch (err) {
        error.ByteUndefined,
        error.EncodingUnsupported,
        error.LinesExhausted,
        error.NullByte,
        error.TextExhausted,
        error.UTF8Invalid,
        => |rejection| {
            const text = Document.rejection_text(rejection);

            log.line("error: cannot read {s}: the file was rejected: {s}", .{ shown, text });

            return false;
        },
        error.ReadFailed => {
            log.line("error: cannot read {s}: the file could not be read", .{shown});

            return false;
        },
    };

    assert(dump.document.file.line_count() > 0);

    return true;
}

fn print(dump: *Dump, origins: scylla.Charmap.Origins) void {
    const tokens = dump.classified.const_slice();
    var held = origins;

    for (tokens) |token| {
        const offset = held.origin_of(token.offset);
        const length = held.origin_of(token.end()) - offset;

        switch (token.kind) {
            .keyword => |keyword| {
                dump.output.line("{d}:{d} keyword:{s}", .{ offset, length, keyword.name() });
            },
            .punctuation => |punctuation| {
                dump.output.line("{d}:{d} punctuation:{s}", .{
                    offset,
                    length,
                    punctuation.name(),
                });
            },
            .block_end, .block_start, .comment, .identifier, .newline, .number, .string => {
                dump.output.line("{d}:{d} {s}", .{ offset, length, token.kind.name() });
            },
        }
    }

    assert(tokens.len == dump.classified.count());
    assert(tokens.len <= dump.classified.capacity());
}

fn dump_output_of(
    gpa: std.mem.Allocator,
    io: std.Io,
    options: *const struct { name: []const u8, source: []const u8 },
) ![]u8 {
    assert(options.name.len > 0);
    assert(options.source.len > 0);

    var temporary = std.testing.tmpDir(.{ .iterate = false });
    defer temporary.cleanup();

    try temporary.dir.writeFile(io, .{ .sub_path = options.name, .data = options.source });

    const source_path = try std.Io.Dir.path.join(gpa, &.{
        std.testing.TmpDir.parent_dir_path,
        &temporary.sub_path,
        options.name,
    });

    defer gpa.free(source_path);

    const out_path = try std.Io.Dir.path.join(gpa, &.{
        std.testing.TmpDir.parent_dir_path,
        &temporary.sub_path,
        "tokens.txt",
    });

    defer gpa.free(out_path);

    var cli_options: Options = try .init(gpa);
    defer cli_options.deinit(gpa);

    cli_options.mode = .tokens;
    cli_options.output_file = out_path;
    cli_options.paths.push(source_path);

    var small = Limits.default;

    small.diagnostic_bytes_max = 1 << 12;
    small.diagnostic_count_max = 64;
    small.file_bytes_max = 4_096;
    small.file_line_count_max = 256;
    small.front.diagnostic_count_max = 64;
    small.front.event_count_max = 2_048;
    small.front.node_count_max = 512;
    small.front.tag_count_max = 64;
    small.front.token_count_max = 1_024;
    small.output_bytes_max = 4_096;
    small.report_bytes_max = 4_096;

    var dump: Dump = try .init(gpa, io, &cli_options, &small);
    defer dump.deinit(gpa);

    try std.testing.expectEqual(cli.exit_success, dump.run());

    return std.Io.Dir.cwd().readFileAlloc(io, out_path, gpa, .limited(4_096));
}

test "javascript tokens print parser-relexed division and regex streams" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const division_cases = [_]struct {
        expected: []const u8,
        forbidden: []const u8,
        name: []const u8,
        source: []const u8,
    }{
        .{
            .expected = "19:1 punctuation:slash\n21:1 number\n23:1 punctuation:slash\n",
            .forbidden = "19:5 string",
            .name = "of_div.js",
            .source = "var of = 1; x = of / 2 / 3;\n",
        },
        .{
            .expected = "14:1 punctuation:slash\n16:1 identifier\n18:1 punctuation:slash\n",
            .forbidden = "14:5 string",
            .name = "optional_return_div.js",
            .source = "x = a?.return / b / c;\n",
        },
        .{
            .expected = "25:1 punctuation:slash\n27:1 number\n29:1 punctuation:slash\n",
            .forbidden = "25:5 string",
            .name = "yield_div.js",
            .source = "var yield = 1; x = yield / 2 / 3;\n",
        },
        .{
            .expected = "25:1 punctuation:slash\n27:1 number\n29:1 punctuation:slash\n",
            .forbidden = "25:5 string",
            .name = "await_div.js",
            .source = "var await = 1; x = await / 2 / 3;\n",
        },
        .{
            .expected = "8:1 punctuation:slash\n9:2 identifier\n11:1 punctuation:slash\n",
            .forbidden = "8:5 string",
            .name = "postfix_newline_div.js",
            .source = "x = a++\n/re/g.test(b);\n",
        },
        .{
            .expected = "8:4 string\n",
            .forbidden = "8:1 punctuation:slash",
            .name = "prefix_newline_regex.ts",
            .source = "x = a\n++/re/.lastIndex;\n",
        },
    };

    for (division_cases) |case| {
        const printed = try dump_output_of(gpa, io, &.{ .name = case.name, .source = case.source });
        defer gpa.free(printed);

        try std.testing.expect(std.mem.find(u8, printed, case.expected) != null);
        try std.testing.expect(std.mem.find(u8, printed, case.forbidden) == null);
    }

    const zig_out = try dump_output_of(gpa, io, &.{
        .name = "sample.zig",
        .source = "const a = 1;\n",
    });

    defer gpa.free(zig_out);

    try std.testing.expect(std.mem.find(u8, zig_out, "0:5 keyword:constant\n") != null);
}
