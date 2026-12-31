const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const classify = @import("classify.zig");
const conventions_module = @import("../linter.zig").Conventions;
const directives = @import("directives.zig");
const generated_header = @import("generated_header.zig");
const languages = @import("../linter.zig").languages;
const line_deletions = @import("line_deletions.zig");
const scan = scylla.scan;
const timing = @import("../linter.zig").timing;
const is_generated = generated_header.is_generated;
const CodeTokens = @import("../linter.zig").CodeTokens;
const Context = @import("context.zig");
const Diagnostics = scylla.Diagnostics;
const Document = @import("../linter.zig").Document;
const Enclosures = @import("enclosures.zig");
const Fixes = scylla.Fixes;
const Frames = @import("frames.zig");
const Front = scylla.Front;
const Fronts = scylla.Fronts;
const FunctionEffects = @import("function_effects.zig");
const Grammar = @import("../linter.zig").Grammar;
const Imports = @import("../linter.zig").Imports;
const Indexes = @import("indexes.zig");
const Language = scylla.Language;
const MacroOpeners = @import("macro_openers.zig");
const NestingLevels = @import("nesting_levels.zig");
const Pairs = scylla.Brackets;
const PythonVersion = Front.Options.PythonVersion;

code_tokens: CodeTokens,
comments: scylla.ArrayType(Span),
enclosures: Enclosures,
expectation_aliases: classify.ExpectationAliases,
fixes: Fixes,
frames: Frames,
front_capacity: Front.Capacity,
fronts: Fronts,
function_effects: FunctionEffects,
imports: Imports,
indexes: Indexes,
macro_openers: MacroOpeners,
io: std.Io,
nesting_levels: NestingLevels,
pairs: Pairs,
path: scylla.Buffer,
rejected: bool,
suppressions: Regions,
tables: Tables,
timings: timing.Timings,
token_index: TokenIndex,
tokens: scylla.ArrayType(Token),

const PythonVersions = std.enums.EnumIndexer(PythonVersion);
const Regions = scylla.suppress.Regions;
const Rules = @import("../rules.zig");
const Settings = @import("../linter.zig").Settings;
const Span = scylla.Span;
const Limits = @import("../limits.zig");
const Tables = scylla.Calls;
const Token = scylla.Token;
const TokenIndex = scylla.TokenIndex;
const log = scylla.log;
const Analysis = @This();

pub const Capacity = struct {
    calls: Tables.Capacity,
    fixes: Fixes.Capacity,
    front: Front.Capacity,
    import_bytes_max: u32,
    suppression_count_max: u32,
    uri_bytes_max: u32,
};

const Prepared = struct {
    language: Language,
    lines: *const scylla.LineIndex,
    rules: *const Rules,
    settings: *const Settings,
    source: []const u8,
};

const FrontTableLimit = struct {
    count: u32,
    name: []const u8,
};

const FrontCapacityError = error{
    BindingsExhausted,
    ChecksExhausted,
    DiagnosticsExhausted,
    EventsExhausted,
    FactsExhausted,
    NodesExhausted,
    ReferencesExhausted,
    ScopesExhausted,
    TagsExhausted,
    TokensExhausted,
};

pub const code_unnamed = "tigerstyle-lsp";
pub const front_options: Front.Options = .{ .python_version = python_version_newest };
const byte_order_mark = "\xef\xbb\xbf";
const markup_declaration = "<?xml";
const python_version_newest = PythonVersions.keyForIndex(PythonVersions.count - 1);
const unused_suppression_code = "TS050";
const reject_capacity_prefix = "the file needs more than ";
const reject_depth = "the file nests deeper than tigerstyle-lsp analyzes";
const reject_front_capacity = reject_capacity_prefix ++ "{d} {s}, so no rule checked it";
const reject_syntax = "the file does not parse, so no rule checked it: ";

const reject_encoding = "the file declares the {s} encoding and tigerstyle-lsp cannot " ++
    "decode it, so no rule checked it";

const reject_undefined = "the byte 0x{x} is not defined in the {s} encoding the file declares, " ++
    "so no rule checked it";

const reject_carriage_return = "the file ends a line with a lone carriage return, " ++
    "which tigerstyle-lsp does not read as a line break, so no rule checked it";

const syntax_messages = messages: {
    const kinds = std.enums.values(Front.Diagnostic.Kind);
    var held: [kinds.len][]const u8 = undefined;

    for (kinds, 0..) |kind, index| {
        assert(@backingInt(kind) == index);

        held[index] = reject_syntax ++ kind.message();
    }

    break :messages held;
};

pub fn init(
    analysis: *Analysis,
    gpa: std.mem.Allocator,
    io: std.Io,
    capacity: *const Capacity,
) std.mem.Allocator.Error!void {
    const token_count_max = capacity.front.token_count_max;

    assert(token_count_max > 0);
    assert(capacity.front.node_count_max <= token_count_max);

    analysis.io = io;
    analysis.front_capacity = capacity.front;
    analysis.rejected = false;
    analysis.timings = .zero;

    analysis.comments = try .init(gpa, token_count_max);
    errdefer analysis.comments.deinit(gpa);

    analysis.enclosures = try .init(gpa, capacity.front.node_count_max);
    errdefer analysis.enclosures.deinit(gpa);

    analysis.fixes = try .init(gpa, capacity.fixes);
    errdefer analysis.fixes.deinit(gpa);

    analysis.frames = try .init(gpa, capacity.front.node_count_max);
    errdefer analysis.frames.deinit(gpa);

    try analysis.fronts.init(gpa, &capacity.front, languages.linted_set, &front_options);
    errdefer analysis.fronts.deinit(gpa);

    try analysis.imports_init(gpa, io, capacity);
    errdefer analysis.imports.deinit(gpa);

    try analysis.indexes.init(gpa, &capacity.front);
    errdefer analysis.indexes.deinit(gpa);

    analysis.macro_openers = try .init(gpa);
    errdefer analysis.macro_openers.deinit(gpa);

    analysis.nesting_levels = try .init(gpa, capacity.front.node_count_max);
    errdefer analysis.nesting_levels.deinit(gpa);

    analysis.code_tokens = try .init(gpa, token_count_max);
    errdefer analysis.code_tokens.deinit(gpa);

    analysis.pairs = try .init(gpa, token_count_max);
    errdefer analysis.pairs.deinit(gpa);

    analysis.path = try .init(gpa, capacity.uri_bytes_max);
    errdefer analysis.path.deinit(gpa);

    analysis.suppressions = try .init(gpa, capacity.suppression_count_max);
    errdefer analysis.suppressions.deinit(gpa);

    try analysis.calls_init(gpa, &capacity.calls);
    errdefer analysis.calls_deinit(gpa);

    analysis.token_index = try .init(gpa, token_count_max);
    errdefer analysis.token_index.deinit(gpa);

    analysis.tokens = try .init(gpa, token_count_max);

    assert(analysis.tokens.count() == 0);
}

fn calls_deinit(analysis: *Analysis, gpa: std.mem.Allocator) void {
    assert(analysis.front_capacity.node_count_max > 0);
    assert(analysis.tables.functions().len <= analysis.front_capacity.node_count_max);

    analysis.function_effects.deinit(gpa);
    analysis.tables.deinit(gpa);
}

fn calls_init(
    analysis: *Analysis,
    gpa: std.mem.Allocator,
    capacity: *const Tables.Capacity,
) std.mem.Allocator.Error!void {
    assert(capacity.edge_count_max > 0);
    assert(capacity.function_count_max > 0);

    analysis.function_effects = try .init(gpa, capacity.function_count_max);
    errdefer analysis.function_effects.deinit(gpa);

    try analysis.tables.init(gpa, capacity.*);
}

fn imports_init(
    analysis: *Analysis,
    gpa: std.mem.Allocator,
    io: std.Io,
    capacity: *const Capacity,
) std.mem.Allocator.Error!void {
    assert(capacity.import_bytes_max > 0);
    assert(capacity.uri_bytes_max > 0);

    var front = capacity.front;

    front.semantic = null;

    try analysis.imports.init(gpa, io, &.{
        .front = front,
        .path_bytes_max = capacity.uri_bytes_max,
        .source_bytes_max = capacity.import_bytes_max,
    });
}

pub fn deinit(analysis: *Analysis, gpa: std.mem.Allocator) void {
    assert(analysis.tokens.count() <= analysis.tokens.capacity());

    analysis.calls_deinit(gpa);
    analysis.code_tokens.deinit(gpa);
    analysis.comments.deinit(gpa);
    analysis.enclosures.deinit(gpa);
    analysis.fixes.deinit(gpa);
    analysis.frames.deinit(gpa);
    analysis.fronts.deinit(gpa);
    analysis.imports.deinit(gpa);
    analysis.indexes.deinit(gpa);
    analysis.macro_openers.deinit(gpa);
    analysis.nesting_levels.deinit(gpa);
    analysis.pairs.deinit(gpa);
    analysis.path.deinit(gpa);
    analysis.suppressions.deinit(gpa);
    analysis.token_index.deinit(gpa);
    analysis.tokens.deinit(gpa);
    analysis.* = undefined;
}

pub fn run(
    analysis: *Analysis,
    entry: Document.Entry,
    rules: *const Rules,
    settings: *const Settings,
) void {
    analysis.fixes.clear();
    analysis.rejected = false;
    entry.state.placement_known = false;

    if (entry.state.language == null) return;

    analysis.path.clear();
    analysis.path.push(entry.file.uri()) catch unreachable;
    analysis.imports.reset();

    const source = entry.file.text_bytes();
    const diagnostics = &entry.state.diagnostics;

    assert(diagnostics.empty());

    const language = entry.state.language.?;

    if (!settings.generated_linted) {
        if (is_generated(language, source)) return;
    }

    if (is_markup(source)) return;

    analysis.timings.document_record();

    analysis.front_options_set(language, &.{ .source = source, .uri = entry.file.uri() }, settings);
    analysis.rejected = true;

    if (null_rejected(language, source, diagnostics)) return;
    if (encoding_rejected(language, source, diagnostics)) return;
    if (carriage_return_rejected(language, source, diagnostics)) return;

    const source_type = languages.source_type(language, entry.file.uri());
    if (!analysis.front_build_complete(source_type, source, diagnostics)) return;
    if (syntax_rejected(analysis.fronts.front(language), diagnostics)) return;

    analysis.rejected = false;

    analysis.finish(
        &.{
            .language = language,
            .lines = entry.file.lines_index(),
            .rules = rules,
            .settings = settings,
            .source = source,
        },
        diagnostics,
    );

    entry.state.placement_record(&.{
        .front = analysis.fronts.front(language),
        .language = language,
        .lines = entry.file.lines_index(),
        .markers = &directives.words,
        .prefix = Grammar.of(language).comment_prefix,
        .source = source,
        .suppressions = &analysis.suppressions,
        .tokens = analysis.tokens.const_slice(),
    });
}

fn front_build_complete(
    analysis: *Analysis,
    source_type: scylla.SourceType,
    source: []const u8,
    diagnostics: *Diagnostics,
) bool {
    assert(source_type.valid());
    assert(source.len <= std.math.maxInt(u32));

    const clock = timing.Clock.init(analysis.io);
    const built = analysis.fronts.parse(source_type, source);

    analysis.timings.stage_add(.front, clock.nanoseconds());

    if (built) |_| return true else |err| switch (err) {
        error.DepthExceeded => rejection_report(diagnostics, reject_depth),
        error.ChecksExhausted, error.DiagnosticsExhausted => |exhausted| {
            const front = analysis.fronts.front(source_type.language);

            if (!syntax_rejected(front, diagnostics)) {
                analysis.front_capacity_report(source_type.language, diagnostics, exhausted);
                exhausted_checks_report(front, diagnostics);
            }
        },
        error.BindingsExhausted,
        error.EventsExhausted,
        error.FactsExhausted,
        error.NodesExhausted,
        error.ReferencesExhausted,
        error.ScopesExhausted,
        error.TagsExhausted,
        error.TokensExhausted,
        => |exhausted| {
            analysis.front_capacity_report(source_type.language, diagnostics, exhausted);
        },
    }

    assert(!diagnostics.empty());

    return false;
}

fn front_capacity_report(
    analysis: *Analysis,
    language: Language,
    diagnostics: *Diagnostics,
    err: FrontCapacityError,
) void {
    assert(analysis.front_capacity.token_count_max > 0);
    assert(diagnostics.empty());

    const limit = switch (err) {
        error.ChecksExhausted => checks_limit(analysis.fronts.front(language)),
        else => front_table_limit(&analysis.front_capacity, err),
    };

    const row: Diagnostics.Diagnostic = .{
        .code = code_unnamed,
        .message = .{ .static = code_unnamed },
        .severity = .warning,
        .span = .{ .offset = 0, .length = 0 },
    };

    diagnostics.push_formatted_row(&row, reject_front_capacity, .{
        limit.count,
        limit.name,
    }) catch |push_error| switch (push_error) {
        error.RelatedExhausted, error.RowsExhausted => {},
    };

    assert(!diagnostics.empty());
}

fn front_table_limit(capacity: *const Front.Capacity, err: FrontCapacityError) FrontTableLimit {
    assert(capacity.token_count_max > 0);
    assert(capacity.semantic != null);

    const semantic = capacity.semantic.?;

    const limit: FrontTableLimit = switch (err) {
        error.BindingsExhausted => .{ .count = semantic.binding_count_max, .name = "bindings" },
        error.ChecksExhausted => unreachable,
        error.DiagnosticsExhausted => .{
            .count = capacity.diagnostic_count_max,
            .name = "syntax errors",
        },
        error.EventsExhausted => .{ .count = capacity.event_count_max, .name = "syntax events" },
        error.FactsExhausted => .{ .count = semantic.fact_count_max, .name = "semantic facts" },
        error.NodesExhausted => .{ .count = capacity.node_count_max, .name = "syntax nodes" },
        error.ReferencesExhausted => .{
            .count = semantic.reference_count_max,
            .name = "references",
        },
        error.ScopesExhausted => .{ .count = semantic.scope_count_max, .name = "scopes" },
        error.TagsExhausted => .{ .count = capacity.tag_count_max, .name = "syntax tags" },
        error.TokensExhausted => .{ .count = capacity.token_count_max, .name = "tokens" },
    };

    assert(limit.count > 0);
    assert(limit.name.len > 0);

    return limit;
}

fn checks_limit(front: *const Front) FrontTableLimit {
    assert(front.source.len <= std.math.maxInt(u32));

    const limit: FrontTableLimit = switch (front.tables) {
        .python => |*tables| .{ .count = tables.checks.capacity(), .name = "compile checks" },
        .zig => |*tables| if (tables.checks.full())
            .{ .count = tables.checks.capacity(), .name = "compile checks" }
        else
            .{ .count = tables.check_notes.capacity(), .name = "compile check notes" },
        else => unreachable,
    };

    assert(limit.count > 0);
    assert(limit.name.len > 0);

    return limit;
}

fn exhausted_checks_report(front: *const Front, diagnostics: *Diagnostics) void {
    assert(front.source.len <= std.math.maxInt(u32));
    assert(!diagnostics.empty());

    compile_checks_report(front, diagnostics);
    diagnostics.sort();

    assert(!diagnostics.empty());
}

fn null_rejected(language: Language, source: []const u8, diagnostics: *Diagnostics) bool {
    assert(source.len <= std.math.maxInt(u32));

    if (language != .python) return false;

    const offset = scylla.python.encoding.null_at(source) orelse return false;
    const kind: Front.Diagnostic.Kind = .null_byte;

    assert(source[offset] == 0);

    diagnostics.push(&.{
        .code = code_unnamed,
        .fix = null,
        .message = .{ .static = syntax_messages[@backingInt(kind)] },
        .related_count = 0,
        .related_start = 0,
        .rule = null,
        .severity = .warning,
        .span = .{ .offset = offset, .length = 1 },
    }) catch |err| switch (err) {
        error.RelatedExhausted, error.RowsExhausted => {},
    };

    assert(!diagnostics.empty());

    return true;
}

fn encoding_rejected(language: Language, source: []const u8, diagnostics: *Diagnostics) bool {
    assert(source.len <= std.math.maxInt(u32));

    if (language != .python) return false;

    const declared = scylla.python.encoding.declaration(source);

    switch (declared.codec) {
        .ascii,
        .charmap,
        .chinese,
        .invalid,
        .japanese,
        .korean,
        .single_byte,
        .special,
        .utf_8,
        => return false,
        .unsupported => {},
    }

    const name = declared.name.text(source);

    const row: Diagnostics.Diagnostic = .{
        .code = code_unnamed,
        .message = .{ .static = code_unnamed },
        .severity = .warning,
        .span = declared.name,
    };

    diagnostics.push_formatted_row(&row, reject_encoding, .{name}) catch |err| switch (err) {
        error.RelatedExhausted, error.RowsExhausted => {},
    };

    assert(!diagnostics.empty());

    return true;
}

pub fn undefined_rejected(
    entry: Document.Entry,
    settings: *const Settings,
    original: []const u8,
    offset: u32,
) void {
    const source = entry.file.text_bytes();
    const diagnostics = &entry.state.diagnostics;

    assert(source.len == original.len);
    assert(offset < original.len);
    assert(diagnostics.empty());

    if (!settings.generated_linted) {
        if (entry.state.language) |language| {
            if (is_generated(language, source)) return;
        }
    }

    if (is_markup(source)) return;

    const declared = scylla.python.encoding.declaration(original);

    assert(declared.name.length > 0);

    const row: Diagnostics.Diagnostic = .{
        .code = code_unnamed,
        .message = .{ .static = code_unnamed },
        .severity = .warning,
        .span = .{ .offset = offset, .length = 1 },
    };

    const arguments = .{ original[offset], declared.name.text(original) };

    diagnostics.push_formatted_row(&row, reject_undefined, arguments) catch |err| switch (err) {
        error.RelatedExhausted, error.RowsExhausted => {},
    };

    assert(!diagnostics.empty());
}

fn carriage_return_rejected(
    language: Language,
    source: []const u8,
    diagnostics: *Diagnostics,
) bool {
    assert(source.len <= std.math.maxInt(u32));

    const breaks_lines = switch (language) {
        .javascript, .python, .typescript => true,
        .css, .go, .markup, .odin, .rust, .zig => false,
    };

    if (!breaks_lines) return false;

    var position: u32 = 0;

    for (0..source.len) |_| {
        const found = std.mem.findScalarPos(u8, source, position, '\r') orelse return false;
        const paired = found + 1 < source.len and source[found + 1] == '\n';

        if (!paired) {
            rejection_report(diagnostics, reject_carriage_return);

            return true;
        }

        position = @intCast(found + 2);
    }

    return false;
}

fn is_promoted_syntax(diagnostic: Front.Diagnostic) bool {
    if (diagnostic.expected != null) return false;
    return diagnostic.found == null;
}

fn front_options_set(
    analysis: *Analysis,
    language: Language,
    pair: *const struct { source: []const u8, uri: []const u8 },
    settings: *const Settings,
) void {
    assert(pair.uri.len <= std.math.maxInt(u32));
    assert(pair.source.len <= std.math.maxInt(u32));

    const options = &analysis.fronts.options;

    options.javascript_fallback_goal = switch (language) {
        .javascript => analysis.javascript_goal_of(pair.uri),
        else => .script,
    };

    options.python_version = settings.python_version;

    options.rust_edition = switch (language) {
        .rust => analysis.rust_edition_of(&.{ .source = pair.source, .uri = pair.uri }),
        else => .default,
    };
}

pub fn stamp_of(analysis: *Analysis, language: Language, path: []const u8) ?scylla.path.Stat {
    assert(path.len > 0);
    assert(path.len <= std.math.maxInt(u32));

    var stamp = scylla.path.stat_of(analysis.io, path) orelse return null;

    assert(stamp.mode <= std.math.maxInt(u16));

    const manifest: u32 = switch (language) {
        .javascript => @backingInt(analysis.javascript_goal_of(path)),
        .rust => @backingInt(analysis.rust_edition_of(&.{ .source = "", .uri = path })),
        else => 0,
    };

    stamp.mode |= manifest << @bitSizeOf(u16);

    return stamp;
}

fn javascript_goal_of(analysis: *Analysis, uri: []const u8) scylla.javascript.Goal {
    assert(uri.len <= std.math.maxInt(u32));
    assert(analysis.imports.located.capacity() > 0);

    if (uri.len == 0) return .script;

    scylla.uri.decode(&analysis.imports.located, uri) catch |err| switch (err) {
        error.Overflow, error.SchemeNotFile => return .script,
    };

    const path = analysis.imports.located.const_slice();
    if (path.len == 0) return .script;
    return scylla.javascript.package_goal_for_path(analysis.io, path).fallback;
}

fn rust_edition_of(
    analysis: *Analysis,
    options: *const struct { source: []const u8, uri: []const u8 },
) scylla.rust.Edition {
    assert(options.uri.len <= std.math.maxInt(u32));
    assert(options.source.len <= std.math.maxInt(u32));

    const Edition = scylla.rust.Edition;

    if (Edition.from_directive(options.source)) |found| return found;
    if (options.uri.len == 0) return .default;

    scylla.uri.decode(&analysis.imports.located, options.uri) catch |err| switch (err) {
        error.Overflow, error.SchemeNotFile => return .default,
    };

    const path = analysis.imports.located.const_slice();
    if (path.len == 0) return .default;
    return .resolve_path(analysis.io, &.{ .path = path, .source = options.source });
}

fn promoted_python_message(front: *const Front, span: Span) ?[]const u8 {
    assert(front.source.len <= std.math.maxInt(u32));
    assert(span.end() <= front.source.len);

    switch (front.tables) {
        .python => |*tables| {
            for (tables.checks.const_slice()) |held| {
                if (held.span.offset != span.offset) continue;
                if (held.span.length != span.length) continue;

                const message = held.kind.message();

                assert(message.len > 0);

                return message;
            }
        },
        else => {},
    }

    return null;
}

fn syntax_rejected(front: *const Front, diagnostics: *Diagnostics) bool {
    assert(front.source.len <= std.math.maxInt(u32));
    assert(diagnostics.count() <= diagnostics.capacity());

    const first = Front.Diagnostic.syntax_error_first(front.diagnostics()) orelse return false;
    const span = span_on_lines(front.source, first.span);

    if (is_promoted_syntax(first)) {
        if (promoted_python_message(front, first.span)) |detail| {
            const row: Diagnostics.Diagnostic = .{
                .code = code_unnamed,
                .message = .{ .static = code_unnamed },
                .severity = .warning,
                .span = span,
            };

            diagnostics.push_formatted_row(&row, reject_syntax ++ "{s}", .{detail}) catch |err| {
                switch (err) {
                    error.RelatedExhausted, error.RowsExhausted => {},
                }
            };

            assert(!diagnostics.empty());

            return true;
        }
    }

    const message = syntax_message_write(&diagnostics.arena, front, first);

    diagnostics.push(&.{
        .code = code_unnamed,
        .fix = null,
        .message = message,
        .related_count = 0,
        .related_start = 0,
        .rule = null,
        .severity = .warning,
        .span = span,
    }) catch |err| switch (err) {
        error.RelatedExhausted, error.RowsExhausted => {},
    };

    assert(!diagnostics.empty());

    return true;
}

fn span_on_lines(source: []const u8, span: Span) Span {
    assert(source.len <= std.math.maxInt(u32));
    assert(span.end() <= source.len);

    const end = span.end();
    const start = if (parts_line_ending(source, span.offset)) span.offset - 1 else span.offset;

    if (span.length == 0) return .{ .length = 0, .offset = start };

    const stop = if (parts_line_ending(source, end)) end - 1 else end;

    assert(start <= stop);
    assert(!parts_line_ending(source, stop));

    return Span.between(.{ .start = start, .stop = stop });
}

fn parts_line_ending(source: []const u8, offset: u32) bool {
    assert(offset <= source.len);

    if (offset == 0) return false;
    if (offset == source.len) return false;
    if (source[offset - 1] != '\r') return false;
    return source[offset] == '\n';
}

fn syntax_message_write(
    arena: *scylla.Buffer,
    front: *const Front,
    diagnostic: Front.Diagnostic,
) Diagnostics.Message {
    assert(diagnostic.span.end() <= front.source.len);
    assert(arena.count() <= arena.capacity());

    const fallback: Diagnostics.Message = .{
        .static = syntax_messages[@backingInt(diagnostic.kind)],
    };

    const start = arena.count();

    arena.push(reject_syntax) catch |err| switch (err) {
        error.Overflow => return fallback,
    };

    const detail_start = arena.count();
    var sink = arena.writer();

    front.diagnostic_write(diagnostic, &sink.interface) catch |err| switch (err) {
        error.WriteFailed => {
            arena.truncate(start);

            return fallback;
        },
    };

    if (arena.count() == detail_start) {
        arena.truncate(start);

        return fallback;
    }

    const length = arena.flatten(start);

    assert(arena.count() == start + length);

    return .{ .arena = .{ .offset = start, .length = length } };
}

fn finish(analysis: *Analysis, prepared: *const Prepared, diagnostics: *Diagnostics) void {
    assert(prepared.source.len <= std.math.maxInt(u32));

    const front = analysis.fronts.front(prepared.language);

    analysis.tokens.clear();
    analysis.tokens.push_slice(front.tokens());
    classify.vocabulary_bound(front, prepared.source, analysis.tokens.slice());

    const tokens = analysis.tokens.const_slice();

    assert(front.tokens().len == tokens.len);

    analysis.code_tokens.build(front.tokens());
    analysis.token_index.build(tokens);

    analysis.pairs.build(prepared.language, prepared.source, tokens) catch |err| switch (err) {
        error.DepthExceeded => log.line(
            "a file nests brackets deeper than {d}; the deeper ones stay unpaired",
            .{scylla.limits.bracket_depth_max},
        ),
    };

    const clock = timing.Clock.init(analysis.io);
    const conventions = conventions_module.of_language(prepared.language);

    analysis.stage_tables(prepared, front, conventions);
    analysis.timings.stage_add(.tables, clock.nanoseconds());

    assert(analysis.tables.functions().len <= front.node_count());

    const context: Context = .{
        .code_tokens = analysis.code_tokens.slice(),
        .conventions = conventions,
        .domain_index = &analysis.indexes.domain_index,
        .enclosures = &analysis.enclosures,
        .expectation_aliases = &analysis.expectation_aliases,
        .frames = &analysis.frames,
        .front = front,
        .function_effects = &analysis.function_effects,
        .grammar = Grammar.of(prepared.language),
        .imports = &analysis.imports,
        .indexes = &analysis.indexes,
        .lines = prepared.lines,
        .macro_openers = &analysis.macro_openers,
        .named_nodes = &analysis.indexes.named_nodes,
        .nesting_levels = &analysis.nesting_levels,
        .pairs = &analysis.pairs,
        .path = analysis.path.const_slice(),
        .registry = &prepared.rules.registry,
        .settings = prepared.settings,
        .source = prepared.source,
        .tables = &analysis.tables,
        .token_index = &analysis.token_index,
        .tokens = tokens,
    };

    analysis.stage_rules(prepared, &context, diagnostics);
}

fn stage_rules(
    analysis: *Analysis,
    prepared: *const Prepared,
    context: *const Context,
    diagnostics: *Diagnostics,
) void {
    assert(prepared.source.ptr == context.source.ptr);
    assert(prepared.source.len == context.source.len);

    const clock = timing.Clock.init(analysis.io);

    directives.scan(&analysis.suppressions, context, &analysis.comments);

    const tables: Rules.Tables = .{
        .diagnostics = diagnostics,
        .fixes = &analysis.fixes,
        .suppressions = &analysis.suppressions,
    };

    const unused_index = prepared.rules.registry.index_of(unused_suppression_code);

    const defer_unused = if (unused_index) |index|
        context.settings.rules.contains(index)
    else
        false;

    if (defer_unused) {
        analysis.stage_rules_deferred(prepared, context, &tables, unused_index.?);
    } else {
        prepared.rules.run(analysis.io, prepared.language, context, &tables, &analysis.timings);
    }

    compile_checks_report(context.front, diagnostics);

    analysis.timings.stage_add(.rules, clock.nanoseconds());
    diagnostics.sort();
    line_deletions.separate(context, diagnostics, &analysis.fixes);

    assert(diagnostics.count() <= diagnostics.capacity());
}

fn stage_tables(
    analysis: *Analysis,
    prepared: *const Prepared,
    front: *const Front,
    conventions: *const conventions_module,
) void {
    assert(front.language == prepared.language);
    assert(front.tokens().len == analysis.tokens.count());

    analysis.tables.build(front, &conventions.returns());
    analysis.enclosures.build(front, prepared.lines, prepared.source);
    analysis.frames.reset(front);
    analysis.function_effects.reset();
    analysis.macro_openers.build(analysis.tokens.const_slice(), conventions);
    analysis.expectation_aliases = .of(prepared.language, prepared.source, front.bindings());
    analysis.indexes.reset();
    analysis.nesting_levels.reset(front);
}

fn stage_rules_deferred(
    analysis: *Analysis,
    prepared: *const Prepared,
    context: *const Context,
    tables: *const Rules.Tables,
    unused_index: u32,
) void {
    assert(unused_index < prepared.rules.count());
    assert(context.settings.rules.contains(unused_index));

    var settings_first = context.settings.*;
    var context_first = context.*;

    settings_first.rules.bits &= ~(@as(u128, 1) << @intCast(unused_index));
    context_first.settings = &settings_first;

    prepared.rules.run(analysis.io, prepared.language, &context_first, tables, &analysis.timings);

    var unused_only: scylla.rule.CodeSet = .empty;

    unused_only.insert(unused_index);

    const Runner = @TypeOf(prepared.rules.runner);

    const bound: Runner.Tables = .{
        .diagnostics = tables.diagnostics,
        .file = scylla.FileID.of(0),
        .fixes = tables.fixes,
        .io = analysis.io,
        .language = languages.bit(prepared.language),
        .lines = context.lines,
        .registry = &prepared.rules.registry,
        .suppressions = tables.suppressions,
    };

    const policy: Runner.Policy = .{
        .enabled = unused_only,
        .fixable = context.settings.fixable,
        .safe_fixes = context.settings.safe_fixes,
        .severity = context.settings.severity,
        .unsafe_fixes = context.settings.unsafe_fixes,
    };

    prepared.rules.runner.run(&bound, &policy, context, analysis.timings.rule_nanoseconds());
}

fn compile_checks_report(front: *const Front, diagnostics: *Diagnostics) void {
    assert(front.source.len <= std.math.maxInt(u32));
    assert(diagnostics.count() <= diagnostics.capacity());

    switch (front.tables) {
        .python => |*tables| {
            for (tables.checks.const_slice()) |held| {
                diagnostics.push(&.{
                    .code = code_unnamed,
                    .fix = null,
                    .message = .{ .static = held.kind.message() },
                    .related_count = 0,
                    .related_start = 0,
                    .rule = null,
                    .severity = .warning,
                    .span = span_on_lines(front.source, held.span),
                }) catch |err| switch (err) {
                    error.RelatedExhausted, error.RowsExhausted => return,
                };
            }
        },
        .zig => |*tables| zig_checks_report(front.source, tables, diagnostics),
        else => semantic_errors_report(front, diagnostics),
    }
}

fn semantic_errors_report(front: *const Front, diagnostics: *Diagnostics) void {
    assert(front.source.len <= std.math.maxInt(u32));
    assert(diagnostics.count() <= diagnostics.capacity());

    for (front.diagnostics()) |held| {
        if (!held.is_semantic) continue;

        diagnostics.push(&.{
            .code = code_unnamed,
            .fix = null,
            .message = .{ .static = held.kind.message() },
            .related_count = 0,
            .related_start = 0,
            .rule = null,
            .severity = .warning,
            .span = span_on_lines(front.source, held.span),
        }) catch |err| switch (err) {
            error.RelatedExhausted, error.RowsExhausted => return,
        };
    }
}

fn zig_checks_report(source: []const u8, tables: anytype, diagnostics: *Diagnostics) void {
    assert(tables.checks.count() <= tables.checks.capacity());

    const checks = tables.checks.const_slice();
    const notes = tables.check_notes.const_slice();

    assert(source.len <= std.math.maxInt(u32));
    assert(checks.len <= std.math.maxInt(u32));
    assert(notes.len <= std.math.maxInt(u32));
    assert(diagnostics.count() <= diagnostics.capacity());

    for (checks) |held| {
        const related_start = diagnostics.related_count();

        for (held.notes_of(notes)) |note| {
            const note_message = zig_message_write(&diagnostics.arena, source, note);

            diagnostics.push_related(&.{
                .file = scylla.FileID.of(0),
                .message = note_message,
                .span = span_on_lines(source, note.span),
            }) catch |err| switch (err) {
                error.RelatedExhausted, error.RowsExhausted => break,
            };
        }

        const related_count = diagnostics.related_count() - related_start;
        const message = zig_message_write(&diagnostics.arena, source, &held);

        diagnostics.push(&.{
            .code = code_unnamed,
            .fix = null,
            .message = message,
            .related_count = related_count,
            .related_start = related_start,
            .rule = null,
            .severity = .warning,
            .span = span_on_lines(source, held.span),
        }) catch |err| switch (err) {
            error.RelatedExhausted, error.RowsExhausted => return,
        };
    }
}

fn zig_message_write(
    arena: *scylla.Buffer,
    source: []const u8,
    item: anytype,
) Diagnostics.Message {
    assert(source.len <= std.math.maxInt(u32));
    assert(arena.count() <= arena.capacity());
    comptime assert(std.meta.hasMethod(@TypeOf(item), "message_write"));

    const start = arena.count();
    var sink = arena.writer();

    item.message_write(source, &sink.interface) catch |err| switch (err) {
        error.WriteFailed => {
            arena.truncate(start);

            return .{ .static = Diagnostics.message_unwritten };
        },
    };

    const length = arena.flatten(start);

    assert(arena.count() == start + length);

    return .{ .arena = .{ .offset = start, .length = length } };
}

pub fn fixes_swap(analysis: *Analysis, other: *Fixes) void {
    const held = analysis.fixes;

    analysis.fixes = other.*;
    other.* = held;

    assert(other.count() == held.count());
}

pub fn suppressions_plan(analysis: *Analysis, entry: Document.Entry, prefix: []const u8) u32 {
    assert(prefix.len > 0);

    return directives.plan(&.{
        .diagnostics = &entry.state.diagnostics,
        .fixes = &analysis.fixes,
        .language = entry.state.language,
        .lines = entry.file.lines_index(),
        .prefix = prefix,
        .source = entry.file.text_bytes(),
        .state = entry.state,
        .suppressions = &analysis.suppressions,
        .tokens = analysis.tokens.const_slice(),
        .unnamed = code_unnamed,
    });
}

fn rejection_report(diagnostics: *Diagnostics, message: []const u8) void {
    assert(message.len > 0);

    diagnostics.push(&.{
        .code = code_unnamed,
        .fix = null,
        .message = .{ .static = message },
        .related_count = 0,
        .related_start = 0,
        .rule = null,
        .severity = .warning,
        .span = .{ .offset = 0, .length = 0 },
    }) catch |err| switch (err) {
        error.RelatedExhausted, error.RowsExhausted => {},
    };

    assert(!diagnostics.empty());
}

fn is_markup(source: []const u8) bool {
    assert(source.len <= std.math.maxInt(u32));

    const unmarked = if (std.mem.startsWith(u8, source, byte_order_mark))
        source[byte_order_mark.len..]
    else
        source;

    const text = std.mem.trimStart(u8, unmarked, scan.ascii_whitespace);

    assert(text.len <= source.len);

    return std.mem.startsWith(u8, text, markup_declaration);
}

test Analysis {
    const gpa = std.testing.allocator;
    const source = "fn read_sector() {\n    loop {\n        let value = 1;\n    }\n}\n";
    var rules: Rules = try .init(gpa);
    defer rules.deinit(gpa);

    var analysis: Analysis = undefined;

    try analysis.init(gpa, std.testing.io, &Limits.default.analysis());
    defer analysis.deinit(gpa);

    var document: Document = try .init(gpa, &Limits.default.document());
    defer document.deinit(gpa);

    var settings: Settings = .default;

    settings.rules = rules.defaults();

    try document.file.uri_set("src/sector.rs");
    try document.file.text_replace(source);
    document.state.language = .rust;

    analysis.run(document.entry(), &rules, &settings);

    const diagnostics = &document.state.diagnostics;
    var bounded_loop = false;

    for (diagnostics.slice()) |diagnostic| {
        if (std.mem.eql(u8, diagnostic.code, "TS006")) bounded_loop = true;
    }

    try std.testing.expect(bounded_loop);
    try std.testing.expectEqual(@as(u32, 1), analysis.timings.document_count());

    document.state.language = null;

    diagnostics.clear();
    analysis.run(document.entry(), &rules, &settings);

    try std.testing.expect(diagnostics.empty());
}

const AnalyzedCodes = struct {
    items: [][]u8,

    fn deinit(codes: *AnalyzedCodes, gpa: std.mem.Allocator) void {
        for (codes.items) |item| gpa.free(item);

        gpa.free(codes.items);
        codes.* = undefined;
    }
};

fn analyzed_codes(
    gpa: std.mem.Allocator,
    options: *const struct { language: Language, source: []const u8, uri: []const u8 },
) !AnalyzedCodes {
    assert(options.source.len > 0);
    assert(options.uri.len > 0);

    var rules: Rules = try .init(gpa);
    defer rules.deinit(gpa);

    var analysis: Analysis = undefined;

    try analysis.init(gpa, std.testing.io, &Limits.default.analysis());
    defer analysis.deinit(gpa);

    var document: Document = try .init(gpa, &Limits.default.document());
    defer document.deinit(gpa);

    var settings: Settings = .default;

    settings.rules = .of_bits(std.math.maxInt(u128));

    try document.file.uri_set(options.uri);
    try document.file.text_replace(options.source);
    document.state.language = options.language;

    analysis.run(document.entry(), &rules, &settings);

    var list: std.ArrayList([]u8) = .empty;
    errdefer {
        for (list.items) |item| gpa.free(item);

        list.deinit(gpa);
    }

    for (document.state.diagnostics.slice()) |*diagnostic| {
        const message = document.state.diagnostics.message_of(diagnostic);
        const unnamed = std.mem.eql(u8, diagnostic.code, code_unnamed);
        const code = if (unnamed) message else diagnostic.code;

        try list.append(gpa, try gpa.dupe(u8, code));
    }

    return .{ .items = try list.toOwnedSlice(gpa) };
}

test "a file that does not parse is reported once and no rule runs on it" {
    const gpa = std.testing.allocator;
    const opened = "def read_value(count):\n    values = [count,\n    return values\n\n\n" ++
        "def other(x):\n    return other(x)\n";

    const closed = "def read_value(count):\n    values = [count]\n    return values\n\n\n" ++
        "def other(x):\n    return other(x)\n";

    const braced = "fn first(x: u32) u32 {\n    if (x > 1) {\n        return x;\n" ++
        "    return 0;\n}\n\nfn other(x: u32) u32 {\n    return other(x);\n}\n";

    const samples = [_]struct { language: Language, source: []const u8, uri: []const u8 }{
        .{ .language = .python, .source = opened, .uri = "views.py" },
        .{ .language = .python, .source = "print \"hello\"\n", .uri = "printed.py" },
        .{ .language = .python, .source = "exec \"x = 1\"\n", .uri = "executed.py" },
        .{ .language = .zig, .source = braced, .uri = "brace.zig" },
    };

    for (samples) |sample| {
        var codes = try analyzed_codes(gpa, &.{
            .language = sample.language,
            .source = sample.source,
            .uri = sample.uri,
        });

        defer codes.deinit(gpa);

        try std.testing.expectEqual(@as(usize, 1), codes.items.len);
        try std.testing.expect(std.mem.startsWith(u8, codes.items[0], reject_syntax));
    }

    var parsed = try analyzed_codes(gpa, &.{
        .language = .python,
        .source = closed,
        .uri = "views.py",
    });

    defer parsed.deinit(gpa);

    try std.testing.expect(parsed.items.len > 0);

    for (parsed.items) |code| try std.testing.expect(!std.mem.startsWith(u8, code, reject_syntax));
}

test "a python file is checked in every encoding scylla decodes" {
    const gpa = std.testing.allocator;
    var rules: Rules = try .init(gpa);
    defer rules.deinit(gpa);

    var analysis: Analysis = undefined;

    try analysis.init(gpa, std.testing.io, &Limits.default.analysis());
    defer analysis.deinit(gpa);

    var document: Document = try .init(gpa, &Limits.default.document());
    defer document.deinit(gpa);

    var settings: Settings = .default;

    settings.rules = .of_bits(std.math.maxInt(u128));

    const body = "\n\n\ndef read_value(count):\n    return read_value(count)\n";

    const samples = [_]struct { language: Language, source: []const u8 }{
        .{ .language = .python, .source = "# coding: shift_jis" ++ body },
        .{ .language = .python, .source = "# coding: latin-1 caf\u{e9}" ++ body },
        .{ .language = .zig, .source = "// coding: shift_jis\nvar a: u8 = 1;" },
    };

    for (samples) |sample| {
        document.reset();

        try document.file.uri_set("declared");
        try document.file.text_replace(sample.source);
        document.state.language = sample.language;

        analysis.run(document.entry(), &rules, &settings);

        const diagnostics = &document.state.diagnostics;

        try std.testing.expect(!diagnostics.empty());

        for (diagnostics.slice()) |*diagnostic| {
            try std.testing.expect(!std.mem.eql(u8, diagnostic.code, code_unnamed));
        }
    }
}

test "a python file full of syntax newer than 3.10 is still checked" {
    const gpa = std.testing.allocator;
    const alias_count = 1_100;
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(gpa);

    for (0..alias_count) |index| {
        try source.print(gpa, "type Alias{d}[T] = list[T]\n", .{index});
    }

    try source.appendSlice(gpa, "\n\ndef read_value(count):\n    return read_value(count)\n");

    var codes = try analyzed_codes(gpa, &.{
        .language = .python,
        .source = source.items,
        .uri = "aliases.py",
    });

    defer codes.deinit(gpa);

    try std.testing.expect(codes.items.len > 0);

    for (codes.items) |code| {
        try std.testing.expect(!std.mem.startsWith(u8, code, reject_capacity_prefix));
        try std.testing.expect(!std.mem.startsWith(u8, code, reject_syntax));
    }
}

test "a typescript type error is reported and every rule still runs" {
    const gpa = std.testing.allocator;
    const global = "let held = 1;\n";
    const type_error = "interface Shape {}\nconst shape = Shape;\n";
    const syntax_error = "const = 1;\n";

    const samples = [_]struct { is_checked: bool, source: []const u8 }{
        .{ .is_checked = true, .source = global },
        .{ .is_checked = true, .source = global ++ type_error },
        .{ .is_checked = false, .source = global ++ syntax_error },
        .{ .is_checked = false, .source = global ++ type_error ++ syntax_error },
    };

    for (samples) |sample| {
        var codes = try analyzed_codes(gpa, &.{
            .language = .typescript,
            .source = sample.source,
            .uri = "shape.ts",
        });

        defer codes.deinit(gpa);

        var is_checked = false;
        var is_reported = false;

        for (codes.items) |code| {
            if (std.mem.eql(u8, code, "TS005")) is_checked = true;
            if (!std.mem.startsWith(u8, code, "TS")) is_reported = true;
        }

        try std.testing.expectEqual(sample.is_checked, is_checked);
        try std.testing.expectEqual(sample.source.len > global.len, is_reported);
    }
}

test "a declaration Python refuses is reported as a file that does not parse" {
    const gpa = std.testing.allocator;

    const refused = "the file does not parse, so no rule checked it: " ++
        "Invalid source encoding declaration";

    var rules: Rules = try .init(gpa);
    defer rules.deinit(gpa);

    var analysis: Analysis = undefined;

    try analysis.init(gpa, std.testing.io, &Limits.default.analysis());
    defer analysis.deinit(gpa);

    var document: Document = try .init(gpa, &Limits.default.document());
    defer document.deinit(gpa);

    var settings: Settings = .default;

    settings.rules = .of_bits(std.math.maxInt(u128));

    const body = "\n\n\ndef read_value(count):\n    return read_value(count)\n";

    const samples = [_]struct { name: []const u8, source: []const u8 }{
        .{ .name = "nonsense", .source = "# coding: nonsense" ++ body },
        .{ .name = "rot13", .source = "# vim: set fileencoding=rot13 :" ++ body },
        .{ .name = "latin-1", .source = "\u{feff}# coding: latin-1" ++ body },
    };

    for (samples) |sample| {
        document.reset();

        try document.file.uri_set("declared.py");
        try document.file.text_replace(sample.source);
        document.state.language = .python;

        analysis.run(document.entry(), &rules, &settings);

        const diagnostics = &document.state.diagnostics;
        const first = &diagnostics.slice()[0];

        try std.testing.expectEqual(1, diagnostics.count());
        try std.testing.expectEqualStrings(code_unnamed, first.code);
        try std.testing.expectEqualStrings(refused, diagnostics.message_of(first));
        try std.testing.expectEqualStrings(sample.name, first.span.text(sample.source));
    }
}

test "a null byte refuses a python file at the byte ahead of every other refusal" {
    const gpa = std.testing.allocator;

    const refused = "the file does not parse, so no rule checked it: " ++
        "Source code cannot contain null bytes";

    var rules: Rules = try .init(gpa);
    defer rules.deinit(gpa);

    var analysis: Analysis = undefined;

    try analysis.init(gpa, std.testing.io, &Limits.default.analysis());
    defer analysis.deinit(gpa);

    var document: Document = try .init(gpa, &Limits.default.document());
    defer document.deinit(gpa);

    var settings: Settings = .default;

    settings.rules = .of_bits(std.math.maxInt(u128));

    const body = "def read_value(count):\n    return read_value(count)\n";

    const samples = [_]struct { offset: u32, source: []const u8 }{
        .{ .offset = 25, .source = "# coding: shift_jis\nx = 1\x00\n" },
        .{ .offset = 20, .source = "# coding: nonsense\nx\x00\n" },
        .{ .offset = 11, .source = "x = 1\ry = 2\x00\n" },
        .{ .offset = 6, .source = "x = (\n\x00\n" },
        .{ .offset = 52, .source = body ++ "\x00" },
    };

    for (samples) |sample| {
        document.reset();

        try document.file.uri_set("nulled.py");
        try document.file.text_replace(sample.source);
        document.state.language = .python;

        analysis.run(document.entry(), &rules, &settings);

        const diagnostics = &document.state.diagnostics;
        const first = &diagnostics.slice()[0];

        try std.testing.expectEqual(0, sample.source[sample.offset]);
        try std.testing.expectEqual(1, diagnostics.count());
        try std.testing.expectEqualStrings(code_unnamed, first.code);
        try std.testing.expectEqualStrings(refused, diagnostics.message_of(first));
        try std.testing.expectEqual(sample.offset, first.span.offset);
        try std.testing.expectEqual(1, first.span.length);
    }
}

test "a byte the declared encoding does not define is reported where it sits" {
    const gpa = std.testing.allocator;
    const generated = "# Generated by the protocol buffer compiler.  DO NOT EDIT!\n";
    const declared = "# coding: cp1252\nname = \"caf\x81\"\n";

    const reported = "the byte 0x81 is not defined in the cp1252 encoding the file declares, " ++
        "so no rule checked it";

    const samples = [_]struct { generated_linted: bool, original: []const u8, reported: bool }{
        .{ .generated_linted = false, .original = declared, .reported = true },
        .{ .generated_linted = false, .original = generated ++ declared, .reported = false },
        .{ .generated_linted = true, .original = generated ++ declared, .reported = true },
    };

    var document: Document = try .init(gpa, &Limits.default.document());
    defer document.deinit(gpa);

    var masked: [128]u8 = undefined;

    for (samples) |sample| {
        for (sample.original, masked[0..sample.original.len]) |byte, *held| {
            held.* = if (std.ascii.isAscii(byte)) byte else '?';
        }

        document.reset();

        try document.file.uri_set("declared.py");
        try document.file.text_replace(masked[0..sample.original.len]);
        document.state.language = .python;

        var settings: Settings = .default;
        settings.generated_linted = sample.generated_linted;

        const offset = scylla.python.encoding.undefined_at(sample.original).?;

        undefined_rejected(document.entry(), &settings, sample.original, offset);

        const diagnostics = &document.state.diagnostics;

        try std.testing.expectEqual(@intFromBool(sample.reported), diagnostics.count());

        if (!sample.reported) continue;

        const first = &diagnostics.slice()[0];

        try std.testing.expectEqualStrings(reported, diagnostics.message_of(first));
        try std.testing.expectEqualStrings("\x81", first.span.text(sample.original));
    }
}

const Placed = struct {
    message: []u8,
    range: scylla.LineIndex.Range,
};

fn placed_of(gpa: std.mem.Allocator, document: *const Document, held: *Placed) !void {
    const diagnostics = &document.state.diagnostics;

    try std.testing.expect(!diagnostics.empty());

    for (diagnostics.slice()) |row| {
        for ([_]u32{ row.span.offset, row.span.end() }) |offset| {
            const point = document.file.point_of(offset);

            try std.testing.expectEqual(offset, document.file.offset_of(point).?);
        }
    }

    const first = &diagnostics.slice()[0];

    held.* = .{
        .message = try gpa.dupe(u8, diagnostics.message_of(first)),
        .range = .{
            .end = document.file.point_of(first.span.end()),
            .start = document.file.point_of(first.span.offset),
        },
    };
}

test "an error in a file with CRLF endings is placed where it is with LF endings" {
    const gpa = std.testing.allocator;

    const samples = [_]struct { language: Language, source: []const u8, uri: []const u8 }{
        .{ .language = .go, .source = "package a\n\nvar b = \"c\n", .uri = "string.go" },
        .{ .language = .go, .source = "package a\n\nvar b = '\n", .uri = "rune.go" },
        .{ .language = .go, .source = "package a\n\nfunc b(c uin\n}\n", .uri = "newline.go" },
        .{ .language = .go, .source = "package a\n\nfunc (b *C) \n", .uri = "name.go" },
        .{ .language = .javascript, .source = "const a = 'b\nc();\n", .uri = "string.js" },
        .{ .language = .odin, .source = "package a<!--\n\nb :: 1\n", .uri = "newline.odin" },
        .{ .language = .odin, .source = "package a\n\nb := {c,\n@(d)\n", .uri = "open.odin" },
        .{ .language = .python, .source = "a = 'b\nc = 1\n", .uri = "string.py" },
        .{ .language = .python, .source = "a = (1,\nb = 2\n", .uri = "open.py" },
        .{ .language = .python, .source = "a = 1\nreturn a\n", .uri = "return.py" },
        .{ .language = .rust, .source = "fn a() {\n    let b = \"c;\n}\n", .uri = "string.rs" },
        .{ .language = .typescript, .source = "let a: = 1;\nlet b = 2;\n", .uri = "type.ts" },
        .{ .language = .typescript, .source = "let a = 1;\nlet a = 2;\n", .uri = "twice.ts" },
        .{ .language = .zig, .source = "const a = 1;\n`\nconst b = 2;\n", .uri = "tick.zig" },
        .{ .language = .zig, .source = "const a = 1;#\nconst b = 2;\n", .uri = "hash.zig" },
        .{ .language = .zig, .source = "const a = '\\\nconst b = 2;\n", .uri = "rune.zig" },
        .{ .language = .zig, .source = "const a = \"b\nconst c = 2;\n", .uri = "string.zig" },
        .{ .language = .zig, .source = "const a = 1;\nconst a = 2;\n", .uri = "twice.zig" },
    };

    var rules: Rules = try .init(gpa);
    defer rules.deinit(gpa);

    var analysis: Analysis = undefined;

    try analysis.init(gpa, std.testing.io, &Limits.default.analysis());
    defer analysis.deinit(gpa);

    var document: Document = try .init(gpa, &Limits.default.document());
    defer document.deinit(gpa);

    for (samples) |sample| {
        const paired = try std.mem.replaceOwned(u8, gpa, sample.source, "\n", "\r\n");
        defer gpa.free(paired);

        var placed: [2]Placed = undefined;

        for ([_][]const u8{ sample.source, paired }, &placed) |source, *held| {
            document.reset();

            try document.file.uri_set(sample.uri);
            try document.file.text_replace(source);
            document.state.language = sample.language;

            analysis.run(document.entry(), &rules, &.default);

            try placed_of(gpa, &document, held);
        }

        defer for (placed) |held| gpa.free(held.message);

        const message = try std.mem.replaceOwned(u8, gpa, placed[1].message, "'\\r'", "'\\n'");
        defer gpa.free(message);

        try std.testing.expectEqualStrings(placed[0].message, message);
        try std.testing.expectEqual(placed[0].range, placed[1].range);
    }
}

test "a lone carriage return is a line break only where the language reads one" {
    const gpa = std.testing.allocator;
    const python = "value_0 = 0\rvalue_1 = 1\r\r\rdef read_value(count):\r" ++
        "    return read_value(count)\r";

    const script = "const value = 1;\rthrow new Error(\"x\");\r";
    const paired = "value_0 = 0\r\nvalue_1 = 1\r\n";
    const crate = "fn main() {}\rfn other() -> u32 { 1 }\r";

    const rejected = [_]struct { language: Language, source: []const u8, uri: []const u8 }{
        .{ .language = .python, .source = python, .uri = "lone.py" },
        .{ .language = .python, .source = "value = 1\r", .uri = "last.py" },
        .{ .language = .javascript, .source = script, .uri = "lone.js" },
        .{ .language = .typescript, .source = script, .uri = "lone.ts" },
    };

    for (rejected) |sample| {
        var codes = try analyzed_codes(gpa, &.{
            .language = sample.language,
            .source = sample.source,
            .uri = sample.uri,
        });

        defer codes.deinit(gpa);

        try std.testing.expectEqual(@as(usize, 1), codes.items.len);
        try std.testing.expectEqualStrings(reject_carriage_return, codes.items[0]);
    }

    const read = [_]struct { language: Language, source: []const u8, uri: []const u8 }{
        .{ .language = .python, .source = paired, .uri = "paired.py" },
        .{ .language = .rust, .source = crate, .uri = "lone.rs" },
    };

    for (read) |sample| {
        var codes = try analyzed_codes(gpa, &.{
            .language = sample.language,
            .source = sample.source,
            .uri = sample.uri,
        });

        defer codes.deinit(gpa);

        for (codes.items) |code| {
            try std.testing.expect(!std.mem.eql(u8, code, reject_carriage_return));
        }
    }
}

test "a file that opens with an xml declaration is markup, not code" {
    try std.testing.expect(is_markup("<?xml version=\"1.0\" encoding=\"utf-8\"?>\n<TS/>\n"));
    try std.testing.expect(is_markup("\xef\xbb\xbf<?xml version=\"1.0\"?>\n"));
    try std.testing.expect(is_markup("\n  <?xml version=\"1.0\"?>\n"));
    try std.testing.expect(!is_markup("const declaration = \"<?xml\";\n"));
    try std.testing.expect(!is_markup("const x = 1;\n"));
    try std.testing.expect(!is_markup(""));
}

test "a generated marker in the head marks the file" {
    try std.testing.expect(
        is_generated(.go, "// Code generated by tool. DO NOT EDIT.\npackage main\n"),
    );

    try std.testing.expect(is_generated(.python, "\n\n\n# @generated\n"));
    try std.testing.expect(!is_generated(.rust, "fn main() {}\n"));
    try std.testing.expect(!is_generated(.rust, "1\n2\n3\n4\n5\n6\n7\n8\n// do not edit\n"));
}

test "a skipped file clears the fixes of the file analysed before it" {
    const gpa = std.testing.allocator;
    var rules: Rules = try .init(gpa);
    defer rules.deinit(gpa);

    var analysis: Analysis = undefined;

    try analysis.init(gpa, std.testing.io, &Limits.default.analysis());
    defer analysis.deinit(gpa);

    var document: Document = try .init(gpa, &Limits.default.document());
    defer document.deinit(gpa);

    var settings: Settings = .default;

    settings.rules = rules.defaults();
    settings.rules.insert(rules.registry.index_of("TS050").?);
    settings.fixable = settings.rules;

    const fixable = "# (\nvalue = 1  # tigerstyle-ignore: TS009)\n";
    const generated = "# Generated by Django 6.1 on 2026-01-01 22:35\n\nvalue = 1\n";
    const markup = "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n<root/>\n";

    const skipped = [_]struct { language: ?Language, source: []const u8, uri: []const u8 }{
        .{ .language = .python, .source = generated, .uri = "migration.py" },
        .{ .language = .python, .source = markup, .uri = "markup.py" },
        .{ .language = null, .source = fixable, .uri = "plain.txt" },
    };

    for (skipped) |sample| {
        document.reset();

        try document.file.uri_set("first.py");
        try document.file.text_replace(fixable);
        document.state.language = .python;

        analysis.run(document.entry(), &rules, &settings);

        try std.testing.expect(analysis.fixes.count() > 0);

        document.reset();

        try document.file.uri_set(sample.uri);
        try document.file.text_replace(sample.source);
        document.state.language = sample.language;

        analysis.run(document.entry(), &rules, &settings);

        try std.testing.expect(document.state.diagnostics.empty());
        try std.testing.expectEqual(@as(u32, 0), analysis.fixes.count());
    }
}

test "an analysis records each line terminator that sits inside a string or a comment" {
    const gpa = std.testing.allocator;
    var rules: Rules = try .init(gpa);
    defer rules.deinit(gpa);

    var analysis: Analysis = undefined;

    try analysis.init(gpa, std.testing.io, &Limits.default.analysis());
    defer analysis.deinit(gpa);

    var document: Document = try .init(gpa, &Limits.default.document());
    defer document.deinit(gpa);

    var settings: Settings = .default;

    settings.rules = rules.defaults();

    const crlf = "def helper():\r\n    \"\"\"Summary.\r\n\r\n    More.\r\n" ++
        "    \"\"\"\r\n    return 1  # note\r\n";

    const go = "package main\n\nvar s = `a\nb`\n\n/* one\ntwo */\n";
    const javascript = "const s = `a\n${b}\nc`;\n/* one\ntwo */\n";

    const line_feed = "def helper():\n    \"\"\"Summary.\n\n    More.\n" ++
        "    \"\"\"\n    return 1  # note\n";

    const rust = "fn main() {\n    let s = \"a\nb\";\n    /* one\n    two */\n" ++
        "    let r = r#\"x\ny\"#;\n}\n";

    const samples = [_]struct { language: Language, source: []const u8, uri: []const u8 }{
        .{ .language = .python, .source = line_feed, .uri = "a.py" },
        .{ .language = .python, .source = crlf, .uri = "b.py" },
        .{ .language = .rust, .source = rust, .uri = "c.rs" },
        .{ .language = .go, .source = go, .uri = "d.go" },
        .{ .language = .javascript, .source = javascript, .uri = "e.js" },
    };

    for (samples) |sample| {
        document.reset();

        try document.file.uri_set(sample.uri);
        try document.file.text_replace(sample.source);
        document.state.language = sample.language;

        analysis.run(document.entry(), &rules, &settings);

        try std.testing.expect(document.state.placement_known);

        const lines = document.file.lines_index();
        const tokens = analysis.tokens.const_slice();
        var enclosed_count: u32 = 0;

        for (0..lines.count()) |index| {
            const line: u32 = @intCast(index);
            const expected = terminator_enclosed_expected(lines, sample.source, tokens, line);

            try std.testing.expectEqual(expected, document.state.terminator_enclosed(line));

            if (expected) enclosed_count += 1;
        }

        try std.testing.expect(enclosed_count > 0);
    }

    document.state.language = null;
    analysis.run(document.entry(), &rules, &settings);

    try std.testing.expect(!document.state.placement_known);
}

fn terminator_enclosed_expected(
    lines: *const scylla.LineIndex,
    source: []const u8,
    tokens: []const Token,
    line: u32,
) bool {
    assert(line < lines.count());
    assert(source.len <= std.math.maxInt(u32));
    assert(tokens.len <= std.math.maxInt(u32));

    if (line + 1 == lines.count()) return false;

    const terminator_start = lines.line_span(line, source).end();
    const terminator_end = lines.line_start(line + 1);

    for (terminator_start..terminator_end) |byte| {
        for (tokens) |token| {
            switch (token.kind) {
                .comment, .string => {},
                else => continue,
            }

            if (token.offset > byte) continue;
            if (byte < token.end()) return true;
        }
    }

    return false;
}

test "a second enable after a closed region reports TS050 in zig and python" {
    const gpa = std.testing.allocator;
    const zig_source = "// tigerstyle-disable: TS022\n" ++
        "fn step(x: u32) u32 {\n    return x + 1;\n}\n" ++
        "// tigerstyle-enable: TS022\n// tigerstyle-enable: TS022\n";

    const python_source = "# tigerstyle-disable: TS022\n" ++
        "def step(x: int) -> int:\n    return x + 1\n" ++
        "# tigerstyle-enable: TS022\n# tigerstyle-enable: TS022\n";

    var rules: Rules = try .init(gpa);
    defer rules.deinit(gpa);

    var analysis: Analysis = undefined;

    try analysis.init(gpa, std.testing.io, &Limits.default.analysis());
    defer analysis.deinit(gpa);

    var document: Document = try .init(gpa, &Limits.default.document());
    defer document.deinit(gpa);

    var settings: Settings = .default;

    settings.rules = .empty;
    settings.rules.insert(rules.registry.index_of("TS022").?);
    settings.rules.insert(rules.registry.index_of("TS050").?);

    const cases = [_]struct { language: Language, source: []const u8, uri: []const u8 }{
        .{ .language = .zig, .source = zig_source, .uri = "step.zig" },
        .{ .language = .python, .source = python_source, .uri = "step.py" },
    };

    for (cases) |sample| {
        document.reset();

        try document.file.uri_set(sample.uri);
        try document.file.text_replace(sample.source);
        document.state.language = sample.language;

        analysis.run(document.entry(), &rules, &settings);

        const diagnostics = &document.state.diagnostics;

        try std.testing.expectEqual(@as(u32, 1), diagnostics.count());
        try std.testing.expectEqualStrings("TS050", diagnostics.slice()[0].code);

        try std.testing.expectEqualStrings(
            "the directive closes no region",
            diagnostics.message_of(&diagnostics.slice()[0]),
        );
    }
}

test "two directives in one comment both suppress or report independently" {
    const gpa = std.testing.allocator;
    const both_ignored = "fn step(x: u32) u32 { return x + 1; } " ++
        "// tigerstyle-ignore: TS022 // tigerstyle-ignore: TS026\n";

    const mixed_kinds = "fn step(x: u32) u32 { return x + 1; } " ++
        "// tigerstyle-ignore: TS022 // tigerstyle-disable: TS026\n";

    const python_unknown = "def step(x: int) -> int: return x + 1  " ++
        "# tigerstyle-ignore: TS022  # tigerstyle-ignore: TS999\n";

    var rules: Rules = try .init(gpa);
    defer rules.deinit(gpa);

    var analysis: Analysis = undefined;

    try analysis.init(gpa, std.testing.io, &Limits.default.analysis());
    defer analysis.deinit(gpa);

    var document: Document = try .init(gpa, &Limits.default.document());
    defer document.deinit(gpa);

    var settings: Settings = .default;

    settings.rules = .empty;
    settings.rules.insert(rules.registry.index_of("TS022").?);
    settings.rules.insert(rules.registry.index_of("TS026").?);
    settings.rules.insert(rules.registry.index_of("TS050").?);

    for ([_][]const u8{ both_ignored, mixed_kinds }) |source| {
        document.reset();

        try document.file.uri_set("step.zig");
        try document.file.text_replace(source);
        document.state.language = .zig;

        analysis.run(document.entry(), &rules, &settings);

        try std.testing.expect(document.state.diagnostics.empty());
    }

    document.reset();

    try document.file.uri_set("step.py");
    try document.file.text_replace(python_unknown);
    document.state.language = .python;

    settings.rules = .empty;
    settings.rules.insert(rules.registry.index_of("TS022").?);
    settings.rules.insert(rules.registry.index_of("TS050").?);

    analysis.run(document.entry(), &rules, &settings);

    const diagnostics = &document.state.diagnostics;

    try std.testing.expectEqual(@as(u32, 1), diagnostics.count());
    try std.testing.expectEqualStrings("TS050", diagnostics.slice()[0].code);
}

test "a directive for an off rule is quiet while an unknown code reports in one run" {
    const gpa = std.testing.allocator;
    const source = "// tigerstyle-ignore: TS022\nfn a() void {}\n" ++
        "// tigerstyle-ignore: TS999\nfn b() void {}\n";

    var rules: Rules = try .init(gpa);
    defer rules.deinit(gpa);

    var analysis: Analysis = undefined;

    try analysis.init(gpa, std.testing.io, &Limits.default.analysis());
    defer analysis.deinit(gpa);

    var document: Document = try .init(gpa, &Limits.default.document());
    defer document.deinit(gpa);

    var settings: Settings = .default;

    settings.rules = .empty;
    settings.rules.insert(rules.registry.index_of("TS050").?);

    try document.file.uri_set("off.zig");
    try document.file.text_replace(source);
    document.state.language = .zig;

    analysis.run(document.entry(), &rules, &settings);

    const diagnostics = &document.state.diagnostics;

    try std.testing.expectEqual(@as(u32, 1), diagnostics.count());
    try std.testing.expectEqualStrings("TS050", diagnostics.slice()[0].code);

    try std.testing.expectEqualStrings(
        "the directive names a code tigerstyle-lsp does not carry",
        diagnostics.message_of(&diagnostics.slice()[0]),
    );
}

test "directives for rules TS051 to TS063 are marked used before TS050 runs" {
    const gpa = std.testing.allocator;
    const source = "values = [\n    1,\n    2  # tigerstyle-ignore: TS055\n]\n";
    var rules: Rules = try .init(gpa);
    defer rules.deinit(gpa);

    var analysis: Analysis = undefined;

    try analysis.init(gpa, std.testing.io, &Limits.default.analysis());
    defer analysis.deinit(gpa);

    var document: Document = try .init(gpa, &Limits.default.document());
    defer document.deinit(gpa);

    var settings: Settings = .default;

    settings.rules = .empty;
    settings.rules.insert(rules.registry.index_of("TS050").?);
    settings.rules.insert(rules.registry.index_of("TS055").?);

    try document.file.uri_set("trail.py");
    try document.file.text_replace(source);
    document.state.language = .python;

    analysis.run(document.entry(), &rules, &settings);

    try std.testing.expect(document.state.diagnostics.empty());
}

test "TIGER-1730 an else-if chain of any length is walked to its end" {
    const gpa = std.testing.allocator;
    var rules: Rules = try .init(gpa);
    defer rules.deinit(gpa);

    var analysis: Analysis = undefined;

    try analysis.init(gpa, std.testing.io, &Limits.default.analysis());
    defer analysis.deinit(gpa);

    var document: Document = try .init(gpa, &Limits.default.document());
    defer document.deinit(gpa);

    const arms: u32 = 1_100;
    var buffer: [arms * 32]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);

    try writer.writeAll("if (kind == 0) a();\n");

    for (1..arms) |arm| try writer.print("else if (kind == {d}) a();\n", .{arm});

    const hanging_length = writer.end;

    try writer.writeAll("else c();\n");

    var settings: Settings = .default;

    settings.rules = .of_bits(0);
    settings.rules.insert(rules.registry.index_of("TS039").?);
    settings.rules.insert(rules.registry.index_of("TS058").?);

    const closed = writer.buffered();

    const cases = [_]struct { codes: []const []const u8, source: []const u8 }{
        .{ .codes = &.{ "TS039", "TS058" }, .source = closed[0..hanging_length] },
        .{ .codes = &.{"TS039"}, .source = closed },
    };

    for (cases) |case| {
        document.reset();

        try document.file.uri_set("chain.js");
        try document.file.text_replace(case.source);
        document.state.language = .javascript;

        analysis.run(document.entry(), &rules, &settings);

        const rows = document.state.diagnostics.slice();

        try std.testing.expectEqual(case.codes.len, rows.len);

        for (case.codes, rows) |code, *row| try std.testing.expectEqualStrings(code, row.code);
    }
}

test "TIGER-1686 removing a wildcard is safe only when every rule ran" {
    const gpa = std.testing.allocator;
    var rules: Rules = try .init(gpa);
    defer rules.deinit(gpa);

    var analysis: Analysis = undefined;

    try analysis.init(gpa, std.testing.io, &Limits.default.analysis());
    defer analysis.deinit(gpa);

    var document: Document = try .init(gpa, &Limits.default.document());
    defer document.deinit(gpa);

    const wildcards = [_][]const u8{
        "value = 1  # tigerstyle-ignore:\n",
        "# tigerstyle-disable:\nvalue = 1\n",
        "# tigerstyle-file-ignore: *\nvalue = 1\n",
    };

    var every: Settings = .default;

    every.rules = .with_all(rules.registry.count());

    var partial = every;

    partial.rules = partial.rules.difference_with(
        .of_bits(@as(u128, 1) << @intCast(rules.registry.index_of("TS014").?)),
    );

    const cases = [_]struct { applied: u32, settings: *const Settings }{
        .{ .applied = 1, .settings = &every },
        .{ .applied = 0, .settings = &partial },
    };

    for (cases) |case| {
        for (wildcards) |source| {
            document.reset();

            try document.file.uri_set("value.py");
            try document.file.text_replace(source);
            document.state.language = .python;

            analysis.run(document.entry(), &rules, case.settings);

            var found: u32 = 0;

            for (document.state.diagnostics.slice()) |*row| {
                if (std.mem.eql(u8, row.code, "TS050")) found += 1;
            }

            try std.testing.expectEqual(@as(u32, 1), found);

            var target: scylla.Buffer = try .init(gpa, 256);
            defer target.deinit(gpa);

            const applied = try analysis.fixes.apply(&target, source, .safe);

            try std.testing.expectEqual(case.applied, applied);
        }
    }
}

test "compile checks surface for python and zig and respect python version" {
    const gpa = std.testing.allocator;
    var rules: Rules = try .init(gpa);
    defer rules.deinit(gpa);

    var analysis: Analysis = undefined;

    try analysis.init(gpa, std.testing.io, &Limits.default.analysis());
    defer analysis.deinit(gpa);

    var document: Document = try .init(gpa, &Limits.default.document());
    defer document.deinit(gpa);

    var settings: Settings = .default;

    settings.rules = .empty;

    try document.file.uri_set("bad.py");
    try document.file.text_replace("def duplicate(x, x):\n    return x\n");
    document.state.language = .python;

    analysis.run(document.entry(), &rules, &settings);

    try std.testing.expectEqual(@as(u32, 1), document.state.diagnostics.count());

    try std.testing.expectEqualStrings(
        code_unnamed,
        document.state.diagnostics.slice()[0].code,
    );

    document.reset();

    try document.file.uri_set("undeclared.zig");
    try document.file.text_replace("pub fn run() u32 {\n    return missing;\n}\n");
    document.state.language = .zig;

    analysis.run(document.entry(), &rules, &settings);

    try std.testing.expectEqual(@as(u32, 1), document.state.diagnostics.count());

    try std.testing.expect(
        std.mem.find(
            u8,
            document.state.diagnostics.message_of(&document.state.diagnostics.slice()[0]),
            "undeclared identifier",
        ) != null,
    );

    document.reset();

    try document.file.uri_set("alias.py");
    try document.file.text_replace("type Alias = int\n");
    document.state.language = .python;
    settings.python_version = .py39;

    analysis.run(document.entry(), &rules, &settings);

    try std.testing.expectEqual(@as(u32, 1), document.state.diagnostics.count());

    document.reset();

    try document.file.uri_set("alias.py");
    try document.file.text_replace("type Alias = int\n");
    document.state.language = .python;
    settings.python_version = .py312;

    analysis.run(document.entry(), &rules, &settings);

    try std.testing.expect(document.state.diagnostics.empty());
}

test "exhausted checks and diagnostics surface concrete errors rather than generic front refusal" {
    const gpa = std.testing.allocator;
    const checks_notice = "the file needs more than 1024 compile checks, so no rule checked it";
    var rules: Rules = try .init(gpa);
    defer rules.deinit(gpa);

    var analysis: Analysis = undefined;

    try analysis.init(gpa, std.testing.io, &Limits.default.analysis());
    defer analysis.deinit(gpa);

    var document: Document = try .init(gpa, &Limits.default.document());
    defer document.deinit(gpa);

    var settings: Settings = .default;

    settings.rules = .empty;

    var breaks: std.ArrayList(u8) = .empty;
    defer breaks.deinit(gpa);

    for (0..1_030) |_| try breaks.appendSlice(gpa, "break\n");

    try document.file.uri_set("breaks.py");
    try document.file.text_replace(breaks.items);
    document.state.language = .python;
    settings.python_version = .py312;

    analysis.run(document.entry(), &rules, &settings);

    const breaks_notice = document.state.diagnostics.message_of(
        &document.state.diagnostics.slice()[0],
    );

    try std.testing.expect(document.state.diagnostics.count() > 1);
    try std.testing.expectEqualStrings(checks_notice, breaks_notice);

    for (document.state.diagnostics.slice()[1..]) |*diagnostic| {
        const message = document.state.diagnostics.message_of(diagnostic);

        try std.testing.expect(!std.mem.startsWith(u8, message, reject_capacity_prefix));
    }

    var generics: std.ArrayList(u8) = .empty;
    defer generics.deinit(gpa);

    for (0..1_030) |index| try generics.print(gpa, "def f{d}[T](): pass\n", .{index});

    document.reset();
    try document.file.uri_set("generics.py");
    try document.file.text_replace(generics.items);
    document.state.language = .python;
    settings.python_version = .py311;

    analysis.run(document.entry(), &rules, &settings);

    try std.testing.expect(!document.state.diagnostics.empty());

    const generic_message = document.state.diagnostics.message_of(
        &document.state.diagnostics.slice()[0],
    );

    try std.testing.expect(!std.mem.startsWith(u8, generic_message, reject_capacity_prefix));
    try std.testing.expect(std.mem.find(u8, generic_message, "type parameter") != null);

    var syntax_many: std.ArrayList(u8) = .empty;
    defer syntax_many.deinit(gpa);

    for (0..1_030) |_| try syntax_many.appendSlice(gpa, "def (:\n");

    document.reset();
    try document.file.uri_set("broken.py");
    try document.file.text_replace(syntax_many.items);
    document.state.language = .python;
    settings.python_version = .py312;

    analysis.run(document.entry(), &rules, &settings);

    try std.testing.expect(!document.state.diagnostics.empty());

    const syntax_message = document.state.diagnostics.message_of(
        &document.state.diagnostics.slice()[0],
    );

    try std.testing.expect(std.mem.startsWith(u8, syntax_message, reject_syntax));

    const utf7_source = "# coding: utf-7\nx = \"+!\"\n";

    document.reset();
    try document.file.uri_set("utf7.py");
    try document.file.text_replace(utf7_source);
    document.state.language = .python;

    const utf7_offset = scylla.python.encoding.undefined_at(utf7_source).?;

    Analysis.undefined_rejected(document.entry(), &settings, utf7_source, utf7_offset);
    try std.testing.expectEqual(@as(u32, 1), document.state.diagnostics.count());

    document.reset();
    try document.file.uri_set("edition.rs");
    try document.file.text_replace("//@ edition: 2021\nfn arbitrary(gen: u32) -> u32 { gen }\n");
    document.state.language = .rust;

    analysis.run(document.entry(), &rules, &settings);

    try std.testing.expect(document.state.diagnostics.empty());
}

test "a javascript file takes the goal of the package that holds it" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var rules: Rules = try .init(gpa);
    defer rules.deinit(gpa);

    var analysis: Analysis = undefined;

    try analysis.init(gpa, io, &Limits.default.analysis());
    defer analysis.deinit(gpa);

    var document: Document = try .init(gpa, &Limits.default.document());
    defer document.deinit(gpa);

    var settings: Settings = .default;

    settings.rules = rules.defaults();

    var temporary = std.testing.tmpDir(.{ .iterate = false });
    defer temporary.cleanup();

    const manifests = [_][2][]const u8{
        .{ "commonjs", "{\"type\":\"commonjs\"}" },
        .{ "module", "{\"type\":\"module\"}" },
        .{ "untyped", "{\"name\":\"a\"}" },
    };

    for (manifests) |manifest| {
        var path_buffer: [64]u8 = undefined;

        try temporary.dir.createDirPath(io, manifest[0]);
        try temporary.dir.writeFile(io, .{
            .data = manifest[1],
            .sub_path = try std.mem.print(&path_buffer, "{s}/package.json", .{manifest[0]}),
        });
    }

    const Case = struct {
        language: Language = .javascript,
        path: []const u8,
        rejected: bool,
        source: []const u8 = "if (globalThis.done) {\n    return;\n}\n",
    };

    const exported = "import held from 'held';\nexport { held };\n";

    const cases = [_]Case{
        .{ .path = "commonjs/a.js", .rejected = false },
        .{ .path = "commonjs/a.js", .rejected = false, .source = exported },
        .{ .path = "commonjs/a.mjs", .rejected = true },
        .{ .language = .typescript, .path = "commonjs/a.ts", .rejected = true },
        .{ .path = "module/a.cjs", .rejected = false },
        .{ .path = "module/a.js", .rejected = true },
        .{ .path = "module/a.js", .rejected = false, .source = exported },
        .{ .path = "untyped/a.js", .rejected = false },
    };

    for (cases) |case| {
        errdefer std.debug.print("case failed: {s}\n", .{case.path});

        var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const root = root_buffer[0..try temporary.dir.realPath(io, &root_buffer)];

        document.reset();
        try document.file.uri_set(
            try std.mem.print(&path_buffer, "{s}/{s}", .{ root, case.path }),
        );
        try document.file.text_replace(case.source);
        document.state.language = case.language;

        analysis.run(document.entry(), &rules, &settings);

        const found = document.state.diagnostics.slice();

        const rejected = found.len > 0 and std.mem.startsWith(
            u8,
            document.state.diagnostics.message_of(&found[0]),
            reject_syntax,
        );

        try std.testing.expectEqual(case.rejected, rejected);
    }
}

test "a stamp changes with the manifest that decides how the file parses" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var analysis: Analysis = undefined;

    try analysis.init(gpa, io, &Limits.default.analysis());
    defer analysis.deinit(gpa);

    var temporary = std.testing.tmpDir(.{ .iterate = false });
    defer temporary.cleanup();

    const Case = struct {
        file: []const u8,
        first: []const u8,
        language: Language,
        manifest: []const u8,
        second: []const u8,
    };

    const filler: [10_000]u8 = @splat('#');
    const cases = [_]Case{
        .{
            .file = "a.js",
            .first = "{\"type\":\"commonjs\"}",
            .language = .javascript,
            .manifest = "package.json",
            .second = "{\"type\":\"module\"}",
        },
        .{
            .file = "a.rs",
            .first = "[package]\nedition = \"2021\"\n",
            .language = .rust,
            .manifest = "Cargo.toml",
            .second = "[package]\nedition = \"2024\"\n",
        },
        .{
            .file = "b.rs",
            .first = "[package]\n" ++ filler ++ "\nedition = \"2021\"\n",
            .language = .rust,
            .manifest = "Cargo.toml",
            .second = "[package]\n" ++ filler ++ "\nedition = \"2024\"\n",
        },
    };

    for (cases) |case| {
        errdefer std.debug.print("case failed: {s}\n", .{case.file});

        var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;

        try temporary.dir.writeFile(io, .{ .data = "", .sub_path = case.file });
        try temporary.dir.writeFile(io, .{ .data = case.first, .sub_path = case.manifest });

        const path = path_buffer[0..try temporary.dir.realPathFile(io, case.file, &path_buffer)];
        const first = analysis.stamp_of(case.language, path).?;
        const again = analysis.stamp_of(case.language, path).?;

        try temporary.dir.writeFile(io, .{ .data = case.second, .sub_path = case.manifest });

        const second = analysis.stamp_of(case.language, path).?;

        try std.testing.expectEqual(first, again);
        try std.testing.expect(!std.meta.eql(first, second));
        try std.testing.expectEqual(first.size, second.size);
    }
}

test "a front end table overflow names the table and its limit" {
    const gpa = std.testing.allocator;
    var rules: Rules = try .init(gpa);
    defer rules.deinit(gpa);

    var capacity = Limits.default.analysis();

    capacity.front.semantic.?.scope_count_max = 8;

    var analysis: Analysis = undefined;

    try analysis.init(gpa, std.testing.io, &capacity);
    defer analysis.deinit(gpa);

    var document: Document = try .init(gpa, &Limits.default.document());
    defer document.deinit(gpa);

    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(gpa);

    for (0..12) |index| try source.print(gpa, "g{d} = lambda v: v\n", .{index});

    var settings: Settings = .default;

    settings.rules = rules.defaults();

    try document.file.uri_set("many_scopes.py");
    try document.file.text_replace(source.items);
    document.state.language = .python;

    analysis.run(document.entry(), &rules, &settings);

    try std.testing.expectEqual(@as(u32, 1), document.state.diagnostics.count());

    try std.testing.expectEqualStrings(
        "the file needs more than 8 scopes, so no rule checked it",
        document.state.diagnostics.message_of(&document.state.diagnostics.slice()[0]),
    );
}

test "a compile check overflow says which table filled beside the errors it kept" {
    const gpa = std.testing.allocator;

    const Case = struct {
        count: u32,
        expected: []const u8,
        language: Language,
        line: []const u8,
        prefix: []const u8 = "",
        suffix: []const u8 = "",
        uri: []const u8,
    };

    const checks_expected = "the file needs more than 1024 compile checks, so no rule checked it";

    const notes_expected =
        "the file needs more than 4096 compile check notes, so no rule checked it";

    const cases = [_]Case{
        .{
            .count = 1_025,
            .expected = checks_expected,
            .language = .python,
            .line = "return 1\n",
            .uri = "returns.py",
        },
        .{
            .count = 1_025,
            .expected = checks_expected,
            .language = .zig,
            .line = "test {\n    break;\n}\n",
            .uri = "breaks.zig",
        },
        .{
            .count = 4_200,
            .expected = notes_expected,
            .language = .zig,
            .line = "    f: u8,\n",
            .prefix = "const S = struct {\n",
            .suffix = "};\n",
            .uri = "fields.zig",
        },
    };

    for (cases) |case| {
        var source: std.ArrayList(u8) = .empty;
        defer source.deinit(gpa);

        try source.appendSlice(gpa, case.prefix);

        for (0..case.count) |_| try source.appendSlice(gpa, case.line);

        try source.appendSlice(gpa, case.suffix);

        var codes = try analyzed_codes(gpa, &.{
            .language = case.language,
            .source = source.items,
            .uri = case.uri,
        });

        defer codes.deinit(gpa);

        try std.testing.expect(codes.items.len > 1);
        try std.testing.expectEqualStrings(case.expected, codes.items[0]);
    }
}

test "a zig compile error over 1024 bytes is kept whole with its closing quote" {
    const gpa = std.testing.allocator;
    var rules: Rules = try .init(gpa);
    defer rules.deinit(gpa);

    var analysis: Analysis = undefined;

    try analysis.init(gpa, std.testing.io, &Limits.default.analysis());
    defer analysis.deinit(gpa);

    var document: Document = try .init(gpa, &Limits.default.document());
    defer document.deinit(gpa);

    const long_name: [1_100]u8 = @splat('a');
    const source = "export fn entry() void {\n    _ = " ++ long_name ++ ";\n}\n";
    var settings: Settings = .default;

    settings.rules = .empty;

    try document.file.uri_set("long_name.zig");
    try document.file.text_replace(source);
    document.state.language = .zig;

    analysis.run(document.entry(), &rules, &settings);

    try std.testing.expectEqual(@as(u32, 1), document.state.diagnostics.count());

    const message = document.state.diagnostics.message_of(&document.state.diagnostics.slice()[0]);
    const expected = "use of undeclared identifier '" ++ long_name ++ "'";

    try std.testing.expectEqualStrings(expected, message);
}

test "syntax failure warnings carry scylla diagnostic detail across languages" {
    const gpa = std.testing.allocator;

    const Case = struct {
        expected: []const u8,
        language: Language,
        source: []const u8,
        uri: []const u8,
    };

    const cases = [_]Case{
        .{
            .expected = "Unterminated string literal",
            .language = .javascript,
            .source = "let s = \"abc\n",
            .uri = "unterm.js",
        },
        .{
            .expected = "Unterminated template literal",
            .language = .javascript,
            .source = "let t = `abc\n",
            .uri = "template.js",
        },
        .{
            .expected = "Identifier directly after number",
            .language = .javascript,
            .source = "let n = 08n;\n",
            .uri = "number.js",
        },
        .{
            .expected = "found ';'",
            .language = .javascript,
            .source = "let x = 1 +;\n",
            .uri = "semi.js",
        },
        .{
            .expected = "expected ';' after statement",
            .language = .zig,
            .source = "pub fn f() void {\n    const x = 1\n}\n",
            .uri = "semi.zig",
        },
    };

    for (cases) |case| {
        var codes = try analyzed_codes(gpa, &.{
            .language = case.language,
            .source = case.source,
            .uri = case.uri,
        });

        defer codes.deinit(gpa);

        try std.testing.expectEqual(@as(usize, 1), codes.items.len);
        try std.testing.expect(std.mem.startsWith(u8, codes.items[0], reject_syntax));
        try std.testing.expect(std.mem.find(u8, codes.items[0], case.expected) != null);
    }
}
