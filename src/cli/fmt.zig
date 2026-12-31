const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const atomic_write = @import("atomic_write.zig");
const catalog = @import("../rules.zig").catalog;
const cli = @import("../config.zig").options;
const languages = @import("../linter.zig").languages;
const scan = scylla.scan;
const Buffer = scylla.Buffer;
const Configuration = @import("../config.zig").Configuration;
const Conventions = @import("../linter.zig").Conventions;
const Discovery = @import("../config.zig").Discovery;
const Document = @import("../linter.zig").Document;
const Draft = @import("../config.zig").Draft;
const Environment = std.process.Environ.Map;
const Formatters = scylla.Formatters;
const Front = scylla.Front;
const Language = scylla.Language;
const Limits = @import("../limits.zig");
const LineIndex = scylla.LineIndex;
const Log = @import("log.zig");
const Options = cli.Options;
const Piped = @import("piped.zig");
const Registry = scylla.rule.Registry;
const Reporter = @import("reporter.zig");
const Workspace = @import("workspace.zig");

check: bool,
configuration: Configuration,
diff: bool,
discovery: Discovery,
file_drafts: scylla.ArrayType(*Draft),
formatters: Formatters,
formatters_ready: bool,
ignores: Workspace.Ignores,
io: std.Io,
language: ?Language,
limits: *const Limits,
log: Log,
original: Buffer,
output: Reporter,
piped: Piped,
reformatted: u32,
refused: u32,
registry: Registry,
scratch: Buffer,
stdin_name: []const u8,
stdin_written: bool,
unchanged: u32,
workspace: Workspace,

const Formatting = @This();
pub const Error = std.mem.Allocator.Error || Configuration.LoadError || Reporter.Error;

const SourcePosition = struct {
    column: u32,
    line: u32,
};

const nest_depth_max: u32 = 8_192;
const nest_depth_python_max: u32 = 64;
const parse_message_bytes_max: u32 = 512;
const read_buffer_bytes: u32 = 1 << 12;

pub fn init(
    formatting: *Formatting,
    gpa: std.mem.Allocator,
    io: std.Io,
    options: *const Options,
    limits: *const Limits,
    environment: *const Environment,
) Error!void {
    assert(options.mode == .format);
    assert(!options.paths.empty());

    formatting.io = io;
    formatting.limits = limits;
    formatting.log = .{ .silent = options.silent };
    formatting.check = options.check;
    formatting.diff = options.diff;
    formatting.formatters_ready = false;
    formatting.language = language_of_options(options);
    formatting.piped = .{ .log = formatting.log, .state = .unread };
    formatting.stdin_name = options.stdin_filename orelse "-";
    formatting.stdin_written = stdin_written_of(options);
    formatting.reformatted = 0;
    formatting.refused = 0;
    formatting.unchanged = 0;
    formatting.registry = try catalog.registry_initialize(gpa);
    formatting.configuration = try .init(gpa, &limits.configuration());

    try formatting.configuration.load(io, &formatting.registry, options);
    formatting.language_ignored_warn(options);
    try formatting.walk(gpa, options, limits, environment);
    try formatting.reserve(gpa, options, limits, environment);
}

fn language_ignored_warn(formatting: *const Formatting, options: *const Options) void {
    assert(options.mode == .format);
    assert(!options.paths.empty());

    if (options.language == null) return;

    for (options.paths.const_slice()) |path| {
        if (!std.mem.eql(u8, path, "-")) {
            formatting.log.line(
                "--language applies only to standard input and is ignored for file paths",
                .{},
            );

            return;
        }
    }
}

fn walk(
    formatting: *Formatting,
    gpa: std.mem.Allocator,
    options: *const Options,
    limits: *const Limits,
    environment: *const Environment,
) Error!void {
    formatting.workspace = try .init(gpa, &limits.workspace());
    formatting.workspace.log = formatting.log;
    formatting.ignores = try .init(gpa, limits.ignores());
    formatting.discovery = try .init(gpa, limits, options);
    formatting.ignores.base_resolve(formatting.io);
    formatting.ignores.excludes_resolve(formatting.io, formatting.log, environment);

    const discovered: Workspace.Discovered = .{
        .context = formatting.discovery_context(options, limits),
        .discovery = &formatting.discovery,
        .gpa = gpa,
    };

    const paths = options.paths.const_slice();

    formatting.ignores.apply(&formatting.configuration.draft, formatting.configuration.root());
    try formatting.workspace.collect(formatting.io, paths, &formatting.ignores, &discovered);

    const file_count = formatting.workspace.count();

    formatting.file_drafts = try .init(gpa, @max(file_count, 1));
    try formatting.file_drafts_populate(gpa, options, limits);

    assert(formatting.workspace.count() <= limits.workspace_file_count_max);
    assert(formatting.file_drafts.count() == file_count);
}

fn discovery_context(
    formatting: *Formatting,
    options: *const Options,
    limits: *const Limits,
) Discovery.Context {
    return .{
        .io = formatting.io,
        .limits = limits,
        .options = options,
        .registry = &formatting.registry,
        .root = &formatting.configuration,
    };
}

fn file_drafts_populate(
    formatting: *Formatting,
    gpa: std.mem.Allocator,
    options: *const Options,
    limits: *const Limits,
) Error!void {
    const file_count = formatting.workspace.count();
    const context = formatting.discovery_context(options, limits);

    assert(formatting.file_drafts.empty());

    var directory_previous: ?[]const u8 = null;
    var previous: *Configuration = &formatting.configuration;

    for (0..file_count) |index| {
        const path = formatting.workspace.path(@intCast(index));
        const piped = std.mem.eql(u8, path, "-");
        const named = if (piped) formatting.stdin_name else path;
        const directory: ?[]const u8 = if (std.mem.eql(u8, named, "-"))
            null
        else
            scylla.path.directory_of(named);

        if (!directories_same(&.{ .current = directory, .previous = directory_previous })) {
            previous = try formatting.discovery.found(gpa, &context, named, .file);
        }

        directory_previous = directory;

        formatting.file_drafts.push(&previous.draft);
    }

    assert(formatting.file_drafts.count() == file_count);
}

fn directories_same(options: *const struct { current: ?[]const u8, previous: ?[]const u8 }) bool {
    if (options.previous) |directory| assert(directory.len > 0);
    if (options.current) |directory| assert(directory.len > 0);

    const held = options.previous orelse return false;
    const wanted = options.current orelse return false;

    return std.mem.eql(u8, held, wanted);
}

fn needed_languages(formatting: *const Formatting) std.EnumSet(Language) {
    var set: std.EnumSet(Language) = .empty;

    for (0..formatting.workspace.count()) |index| {
        const path = formatting.workspace.path(@intCast(index));
        const piped = std.mem.eql(u8, path, "-");
        const named = if (piped) formatting.stdin_name else path;
        const detected = languages.of_path(named);
        const chosen = if (piped) (formatting.language orelse detected) else detected;

        if (chosen) |language| set.insert(language);
    }

    assert(set.subsetOf(languages.linted_set));

    return set;
}

fn reserve(
    formatting: *Formatting,
    gpa: std.mem.Allocator,
    options: *const Options,
    limits: *const Limits,
    environment: *const Environment,
) Reporter.Error!void {
    assert(limits.file_bytes_max > 0);
    assert(formatting.registry.count() > 0);

    const target: scylla.Terminal.Target = if (formatting.stdin_written)
        .{ .stderr = formatting.io }
    else
        .{ .stdout = formatting.io };

    const color = options.colored(&target, environment);
    const needed = formatting.needed_languages();

    if (needed.count() > 0) {
        const draft = &formatting.configuration.draft;
        const format_options = format_options_of(draft, &formatting.registry, .python);

        try formatting.formatters.init(gpa, &limits.formatters(), needed, &format_options);
        formatting.formatters_ready = true;
    }

    formatting.original = try .init(gpa, limits.file_bytes_max);

    formatting.output = try .init(gpa, formatting.io, &limits.reporter(), &.{
        .colored = color,
        .format = options.format,
        .output_file = options.output_file,
        .quiet = options.quiet,
        .silent = options.silent,
        .stderr = formatting.stdin_written,
    });

    formatting.scratch = try .init(gpa, limits.file_bytes_max);

    if (formatting.formatters_ready) assert(formatting.formatters.languages().eql(needed));
}

fn format_options_of(
    draft: *const Draft,
    registry: *const Registry,
    language: Language,
) Formatters.Options {
    assert(languages.linted_set.contains(language));
    assert(registry.count() > 0);

    const settings = draft.settings(language, registry);
    const conventions = Conventions.of_language(language);
    const unset: Formatters.Options = .{};

    assert(settings.thresholds.line_length_max > 0);

    return .{
        .line_width = settings.thresholds.line_length_max,
        .python_version = draft.target_version orelse unset.python_version,
        .tabs = conventions.indent_with_tabs,
    };
}

fn language_of_options(options: *const Options) ?Language {
    const name = options.language orelse return null;
    const language = languages.of_name(name) orelse return null;

    assert(languages.linted_set.contains(language));

    return language;
}

fn stdin_written_of(options: *const Options) bool {
    if (options.check) return false;
    if (options.diff) return false;

    for (options.paths.const_slice()) |path| {
        if (std.mem.eql(u8, path, "-")) return true;
    }

    return false;
}

pub fn run(formatting: *Formatting) u8 {
    assert(formatting.reformatted == 0);
    assert(formatting.refused == 0);
    assert(formatting.unchanged == 0);

    for (0..formatting.workspace.count()) |index| formatting.one(@intCast(index));

    formatting.refused += formatting.workspace.failure_count();

    if (formatting.stdin_written) formatting.piped.settle(formatting.io, &formatting.original);

    formatting.empty_workspace_warn();
    formatting.summary_write();
    formatting.output.flush();

    if (formatting.stdin_written) {
        if (formatting.piped.state == .lost) return cli.exit_error;
    }

    if (formatting.refused > 0) return cli.exit_failure;
    if (formatting.reformatted == 0) return cli.exit_success;
    if (formatting.check) return cli.exit_failure;
    if (formatting.diff) return cli.exit_failure;

    return cli.exit_success;
}

fn empty_workspace_warn(formatting: *const Formatting) void {
    assert(formatting.workspace.count() <= formatting.limits.workspace_file_count_max);

    if (formatting.workspace.count() > 0) return;
    if (formatting.workspace.failure_count() > 0) return;
    if (formatting.workspace.stdin_excluded) return;
    if (formatting.output.terminal.is_silent()) return;

    formatting.log.line("warning: no files found under the given paths", .{});
}

fn summary_write(formatting: *Formatting) void {
    assert(formatting.reformatted <= formatting.workspace.count());
    assert(formatting.unchanged <= formatting.workspace.count());

    if (formatting.output.quiet) return;

    const noun = if (formatting.reformatted == 1) "file" else "files";
    const previews = formatting.check or formatting.diff;

    if (previews) {
        formatting.output.line(
            "{d} {s} would be reformatted, {d} already formatted, {d} refused",
            .{ formatting.reformatted, noun, formatting.unchanged, formatting.refused },
        );

        return;
    }

    formatting.output.line(
        "formatted {d} {s}, {d} already formatted, {d} refused",
        .{ formatting.reformatted, noun, formatting.unchanged, formatting.refused },
    );
}

fn one(formatting: *Formatting, index: u32) void {
    assert(index < formatting.workspace.count());

    const path = formatting.workspace.path(index);
    const piped = std.mem.eql(u8, path, "-");
    const echoed = if (piped) formatting.stdin_written else false;
    defer if (echoed) formatting.piped.settle(formatting.io, &formatting.original);

    const named = if (piped) formatting.stdin_name else path;
    const detected = languages.of_path(named);
    const chosen = if (piped) (formatting.language orelse detected) else detected;

    const language = chosen orelse {
        formatting.unknown_language_report(piped, named);

        return;
    };

    assert(formatting.formatters_ready);

    if (!formatting.read(index, piped)) return;

    if (!formatting.decoded(language, named)) return;
    defer formatting.original_restore(language);

    const draft = formatting.file_drafts.get(index);
    const format_options = format_options_of(draft, &formatting.registry, language);

    formatting.formatters.options = format_options;
    formatting.formatters.fronts.options.python_version = format_options.python_version;

    formatting.formatters.fronts.options.javascript_fallback_goal = if (language == .javascript)
        scylla.javascript.package_goal_for_path(formatting.io, named).fallback
    else
        .script;

    const source = formatting.original.const_slice();

    formatting.formatters.fronts.options.rust_edition = if (language == .rust)
        .resolve_path(formatting.io, &.{ .path = named, .source = source })
    else
        .default;

    const source_type = languages.source_type(language, named);
    const formatted = formatting.formatters.format(source_type, source, &formatting.scratch);

    formatted catch |err| {
        formatting.refused += 1;
        formatting.format_failure_report(language, named, err);

        return;
    };

    if (std.mem.eql(u8, formatting.scratch.const_slice(), formatting.original.const_slice())) {
        formatting.unchanged += 1;

        return;
    }

    formatting.apply(index, piped, language, named);
}

fn unknown_language_report(formatting: *Formatting, piped: bool, named: []const u8) void {
    assert(named.len > 0);

    formatting.refused += 1;

    if (piped) {
        if (std.mem.eql(u8, named, "-")) {
            formatting.log.line(
                "standard input needs --stdin-filename or --language to choose a language",
                .{},
            );

            return;
        }

        formatting.log.line("no language formats {s}", .{
            scan.utf8_or(&.{ .bytes = named, .fallback = "<path>" }),
        });

        return;
    }

    const shown = scan.utf8_or(&.{ .bytes = named, .fallback = "<path>" });

    if (scylla.path.is_directory(formatting.io, named)) {
        formatting.log.line("error: cannot read {s}: {s}", .{
            shown,
            Document.open_failure_text(error.IsDirectory),
        });

        return;
    }

    var opened = scylla.path.open(formatting.io, named) catch |err| {
        const reason = scylla.path.error_text(
            err,
            scylla.path.platform_native,
        ) orelse @errorName(err);

        formatting.log.line("error: cannot read {s}: {s}", .{ shown, reason });

        return;
    };

    opened.close(formatting.io);
    formatting.log.line("no language formats {s}", .{shown});
}

fn format_failure_report(
    formatting: *const Formatting,
    language: Language,
    named: []const u8,
    err: Formatters.Error,
) void {
    assert(languages.linted_set.contains(language));
    assert(named.len > 0);

    const shown = scan.utf8_or(&.{ .bytes = named, .fallback = "<line>" });

    if (formatting.nests_past_bound(language)) {
        formatting.format_capacity_report(shown, error.DepthExceeded);

        return;
    }

    switch (err) {
        error.SourceInvalid => formatting.format_syntax_report(language, shown),
        error.DepthExceeded,
        error.DiagnosticsExhausted,
        error.EventsExhausted,
        error.LinesExhausted,
        error.NodesExhausted,
        error.OutputExhausted,
        error.PragmasExhausted,
        error.TagsExhausted,
        error.TokensExhausted,
        => formatting.format_capacity_report(shown, err),
    }
}

fn nests_past_bound(formatting: *const Formatting, language: Language) bool {
    assert(languages.linted_set.contains(language));
    assert(nest_depth_python_max < nest_depth_max);

    const front = formatting.formatters.fronts.front(language);
    if (Front.Diagnostic.syntax_error_first(front.diagnostics()) != null) return false;

    const bound = if (language == .python) nest_depth_python_max else nest_depth_max;
    var brackets: u32 = 0;
    var blocks: u32 = 0;

    for (front.tokens()) |token| {
        switch (token.kind) {
            .block_end => blocks -|= 1,
            .block_start => blocks += 1,
            .punctuation => |held| switch (held) {
                .bracket_close, .paren_close => brackets -|= 1,
                .bracket_open, .paren_open => brackets += 1,
                else => {},
            },
            else => {},
        }

        const depth = if (language == .python) @max(blocks, brackets) else blocks + brackets;

        if (depth > bound) return true;
    }

    return false;
}

fn format_syntax_report(
    formatting: *const Formatting,
    language: Language,
    shown: []const u8,
) void {
    assert(languages.linted_set.contains(language));
    assert(shown.len > 0);

    const front = formatting.formatters.fronts.front(language);

    const first = Front.Diagnostic.syntax_error_first(front.diagnostics()) orelse {
        formatting.log.line("error: {s}: syntax error; left alone", .{shown});

        return;
    };

    const source = formatting.original.const_slice();
    const position = source_position(source, first.span.offset);
    var buffer: [parse_message_bytes_max]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);

    front.diagnostic_write(first, &writer) catch {
        formatting.log.line("error: {s}:{d}:{d}: syntax error; left alone", .{
            shown,
            position.line,
            position.column,
        });

        return;
    };

    const message = writer.buffered();

    if (message.len == 0) {
        formatting.log.line("error: {s}:{d}:{d}: syntax error; left alone", .{
            shown,
            position.line,
            position.column,
        });

        return;
    }

    formatting.log.line("error: {s}:{d}:{d}: {s}; left alone", .{
        shown,
        position.line,
        position.column,
        message,
    });
}

fn format_capacity_report(
    formatting: *const Formatting,
    shown: []const u8,
    err: Formatters.Error,
) void {
    assert(shown.len > 0);
    assert(formatting.limits.file_bytes_max > 0);

    const limits = formatting.limits;

    switch (err) {
        error.DepthExceeded => formatting.log.line(
            "error: {s} is left alone: the file nests deeper than tigerstyle-lsp formats",
            .{shown},
        ),
        error.DiagnosticsExhausted => formatting.log.line(
            "error: {s} is left alone: the file exceeded the {d} syntax error bound",
            .{ shown, limits.front.diagnostic_count_max },
        ),
        error.EventsExhausted => formatting.log.line(
            "error: {s} is left alone: the file exceeded the {d} syntax event bound",
            .{ shown, limits.front.event_count_max },
        ),
        error.LinesExhausted => formatting.log.line(
            "error: {s} is left alone: the file exceeded the {d} line bound",
            .{ shown, limits.file_line_count_max },
        ),
        error.NodesExhausted => formatting.log.line(
            "error: {s} is left alone: the file exceeded the {d} syntax node bound",
            .{ shown, limits.front.node_count_max },
        ),
        error.OutputExhausted => formatting.log.line(
            "error: {s} is left alone: the file exceeded the {d} element or {d} byte format bound",
            .{ shown, limits.format_element_count_max, limits.file_bytes_max },
        ),
        error.PragmasExhausted => formatting.log.line(
            "error: {s} is left alone: the file exceeded the {d} formatting pragma bound",
            .{ shown, limits.file_line_count_max },
        ),
        error.SourceInvalid => formatting.log.line(
            "error: {s} is left alone: syntax error",
            .{shown},
        ),
        error.TagsExhausted => formatting.log.line(
            "error: {s} is left alone: the file exceeded the {d} syntax tag bound",
            .{ shown, limits.front.tag_count_max },
        ),
        error.TokensExhausted => formatting.log.line(
            "error: {s} is left alone: the file exceeded the {d} token bound",
            .{ shown, limits.front.token_count_max },
        ),
    }
}

fn source_position(source: []const u8, offset: u32) SourcePosition {
    assert(source.len <= std.math.maxInt(u32));
    assert(offset <= source.len);

    var line: u32 = 1;
    var line_start: usize = @min(scan.mark_width(source), offset);

    for (source[0..offset], 1..) |byte, after| {
        const breaks = switch (byte) {
            '\n' => true,
            '\r' => after == source.len or source[after] != '\n',
            else => false,
        };

        if (!breaks) continue;

        line += 1;
        line_start = after;
    }

    const at_newline = offset < source.len and source[offset] == '\n';
    var text = source[line_start..offset];

    if (at_newline) {
        if (std.mem.cutSuffix(u8, text, "\r")) |held| text = held;
    }

    const column = LineIndex.Encoding.utf32.count(text) + 1;

    assert(column <= text.len + 1);
    assert(line <= offset + 1);

    return .{ .column = column, .line = line };
}

fn apply(
    formatting: *Formatting,
    index: u32,
    piped: bool,
    language: Language,
    named: []const u8,
) void {
    assert(index < formatting.workspace.count());
    assert(languages.linted_set.contains(language));
    assert(named.len > 0);

    if (formatting.diff) {
        formatting.reformatted += 1;
        formatting.report_diff(named);

        return;
    }

    if (formatting.check) {
        formatting.reformatted += 1;

        formatting.output.line("{s} would be reformatted", .{
            scan.utf8_or(&.{ .bytes = named, .fallback = "<line>" }),
        });

        return;
    }

    if (!formatting.encoded(language, named)) return;

    if (!formatting.write(index, piped)) {
        formatting.refused += 1;

        return;
    }

    formatting.reformatted += 1;
}

fn decoded(formatting: *Formatting, language: Language, named: []const u8) bool {
    assert(languages.linted_set.contains(language));
    assert(named.len > 0);

    const decode = languages.decode_of(language) orelse return true;

    decode(&formatting.original) catch |err| {
        const reason = switch (err) {
            error.ByteUndefined,
            error.EncodingUnsupported,
            error.NullByte,
            => |held| Document.rejection_text(held),
            error.Overflow => Document.rejection_text(error.TextExhausted),
        };

        formatting.refused += 1;

        formatting.log.line("{s} is left alone; {s}", .{
            scan.utf8_or(&.{ .bytes = named, .fallback = "<line>" }),
            reason,
        });

        return false;
    };

    return true;
}

fn encoded(formatting: *Formatting, language: Language, named: []const u8) bool {
    assert(languages.linted_set.contains(language));
    assert(named.len > 0);

    const text = formatting.scratch.const_slice();
    const encode = languages.encode_of(language, text) orelse return true;

    encode(&formatting.scratch) catch |err| switch (err) {
        error.CharacterUndefined, error.EncodingUnsupported => {
            formatting.refused += 1;

            formatting.log.line("{s} is left alone; its encoding cannot hold the formatted text", .{
                scan.utf8_or(&.{ .bytes = named, .fallback = "<line>" }),
            });

            return false;
        },
    };

    return true;
}

fn original_restore(formatting: *Formatting, language: Language) void {
    assert(languages.linted_set.contains(language));

    const text = formatting.original.const_slice();
    const encode = languages.encode_of(language, text) orelse return;

    encode(&formatting.original) catch unreachable;

    assert(formatting.original.count() <= formatting.original.capacity());
}

fn read(formatting: *Formatting, index: u32, piped: bool) bool {
    assert(index < formatting.workspace.count());

    const path = formatting.workspace.path(index);

    formatting.original.clear();

    if (piped) return formatting.stdin_read();

    const shown = scan.utf8_or(&.{ .bytes = path, .fallback = "<path>" });

    const opened = scylla.path.open(formatting.io, path) catch |err| {
        const reason = scylla.path.error_text(
            err,
            scylla.path.platform_native,
        ) orelse @errorName(err);

        formatting.log.line("error: cannot read {s}: {s}", .{ shown, reason });

        formatting.refused += 1;

        return false;
    };

    defer opened.close(formatting.io);

    var buffer: [read_buffer_bytes]u8 = undefined;
    var reader = opened.reader(formatting.io, &buffer);

    formatting.original.read_from(&reader.interface) catch |err| {
        switch (err) {
            error.Overflow => formatting.log.line(
                "error: cannot read {s}: file outgrew the file buffer",
                .{shown},
            ),
            error.ReadFailed => formatting.log.line(
                "error: cannot read {s}: the file could not be read",
                .{shown},
            ),
        }

        formatting.refused += 1;

        return false;
    };

    assert(formatting.original.count() <= formatting.original.capacity());

    return true;
}

fn stdin_read(formatting: *Formatting) bool {
    formatting.piped.read(formatting.io, &formatting.original) catch |err| {
        switch (err) {
            error.Overflow => formatting.log.line("{s} outgrew the file buffer", .{
                scan.utf8_or(&.{ .bytes = formatting.stdin_name, .fallback = "<line>" }),
            }),
            error.ReadFailed => formatting.log.line("standard input could not be read", .{}),
        }

        formatting.refused += 1;

        return false;
    };

    assert(formatting.piped.state == .held);

    return true;
}

fn report_diff(formatting: *Formatting, path: []const u8) void {
    assert(path.len > 0);

    const named = scan.utf8_or(&.{ .bytes = path, .fallback = "<line>" });
    const before = formatting.original.const_slice();
    const after = formatting.scratch.const_slice();

    assert(!std.mem.eql(u8, before, after));

    formatting.output.diff_write(&.{ .after = after, .before = before, .path = named });
}

fn write(formatting: *Formatting, index: u32, piped: bool) bool {
    assert(index < formatting.workspace.count());

    const path = formatting.workspace.path(index);

    assert(path.len > 0);
    assert(formatting.scratch.count() <= formatting.scratch.capacity());

    if (piped) return formatting.piped.send(formatting.io, formatting.scratch.const_slice());

    atomic_write.replace(formatting.io, formatting.log, &.{
        .content = formatting.scratch.const_slice(),
        .target = path,
    }) catch |err| {
        const shown = scan.utf8_or(&.{ .bytes = path, .fallback = "<path>" });

        formatting.log.line("error: cannot write {s}: {s}", .{
            shown,
            atomic_write.error_reason(err),
        });

        return false;
    };

    return true;
}

test "a refused file is placed by the same columns as the line index" {
    const gpa = std.testing.allocator;

    const sources = [_][]const u8{
        "",
        "\n",
        "\r\n\r\n",
        "a = 1;\r\nb = 2;",
        "caf\u{e9} = \"\u{1f600}\"; }\n\u{e9}\n",
        "\u{feff}a = = 1;\n\u{e9} = 2;\r\n",
        "a\rb = 1;\r\n",
    };

    for (sources) |source| {
        var lines: LineIndex = try .init(gpa, 8);
        defer lines.deinit(gpa);

        try lines.build(source);

        for (0..source.len + 1) |position| {
            const offset: u32 = @intCast(position);
            const inside = offset < source.len and source[offset] & 0xc0 == 0x80;
            if (inside) continue;

            const point = lines.point_clamped(source, offset, .utf32);
            const shown = source_position(source, offset);

            try std.testing.expectEqual(point.line + 1, shown.line);
            try std.testing.expectEqual(point.character + 1, shown.column);
        }
    }
}

const format_capacity_test: Formatters.Capacity = .{
    .arena_bytes_max = 1 << 16,
    .element_count_max = 1 << 14,
    .front = .{
        .diagnostic_count_max = 1 << 8,
        .event_count_max = 1 << 14,
        .node_count_max = 1 << 12,
        .semantic = null,
        .tag_count_max = 1 << 8,
        .token_count_max = 1 << 14,
    },
    .line_count_max = 1 << 12,
    .pragma_count_max = 1 << 12,
};

test "a source formats through the linted formatters" {
    const gpa = std.testing.allocator;
    const formatters = try gpa.create(Formatters);
    defer gpa.destroy(formatters);

    try formatters.init(gpa, &format_capacity_test, languages.linted_set, &.{});
    defer formatters.deinit(gpa);

    var out: Buffer = try .init(gpa, 1 << 12);
    defer out.deinit(gpa);

    const source_type = languages.source_type(.rust, "main.rs");

    try formatters.format(source_type, "fn main(){let x=1;}\n", &out);
    try std.testing.expectEqualStrings("fn main() {\n    let x = 1;\n}\n", out.const_slice());
}

test "python formatting forwards target version into scylla formatters" {
    const gpa = std.testing.allocator;
    const formatters = try gpa.create(Formatters);
    defer gpa.destroy(formatters);

    var out: Buffer = try .init(gpa, 1 << 12);
    defer out.deinit(gpa);

    const source_type = languages.source_type(.python, "sample.py");
    const t_string = "x=t'hello {name}'\n";

    try formatters.init(gpa, &format_capacity_test, .initOne(.python), &.{
        .python_version = .py314,
    });

    defer formatters.deinit(gpa);

    try formatters.format(source_type, t_string, &out);
    try std.testing.expectEqualStrings("x = t\"hello {name}\"\n", out.const_slice());

    const formatters_38 = try gpa.create(Formatters);
    defer gpa.destroy(formatters_38);

    try formatters_38.init(gpa, &format_capacity_test, .initOne(.python), &.{
        .python_version = .py38,
    });

    defer formatters_38.deinit(gpa);

    const formatters_310 = try gpa.create(Formatters);
    defer gpa.destroy(formatters_310);

    try formatters_310.init(gpa, &format_capacity_test, .initOne(.python), &.{
        .python_version = .py310,
    });

    defer formatters_310.deinit(gpa);

    const long_with = "with open_first_context_manager_here() as first_resource, " ++
        "open_second_context_manager_here() as second_resource:\n    pass\n";

    out.clear();
    try formatters_38.format(source_type, long_with, &out);
    try std.testing.expect(std.mem.find(u8, out.const_slice(), "with (") == null);

    out.clear();
    try formatters_310.format(source_type, long_with, &out);
    try std.testing.expect(std.mem.find(u8, out.const_slice(), "with (") != null);
}

test "python is formatted for 3.10 until a version is set" {
    const gpa = std.testing.allocator;
    var registry = try catalog.registry_initialize(gpa);
    defer registry.deinit(gpa);

    var draft: Draft = try .init(gpa, Limits.default.draft());
    defer draft.deinit(gpa);

    const formatters = try gpa.create(Formatters);
    defer gpa.destroy(formatters);

    try formatters.init(gpa, &format_capacity_test, .initOne(.python), &.{});
    defer formatters.deinit(gpa);

    var out: Buffer = try .init(gpa, 1 << 12);
    defer out.deinit(gpa);

    const grouped = "try:\n    pass\nexcept (A, B):\n    pass\n";
    const bare = "try:\n    pass\nexcept A, B:\n    pass\n";

    const rows = [_]struct { expected: []const u8, version: ?[]const u8 }{
        .{ .expected = grouped, .version = null },
        .{ .expected = grouped, .version = "py313" },
        .{ .expected = bare, .version = "py314" },
        .{ .expected = bare, .version = "py315" },
    };

    for (rows) |row| {
        if (row.version) |version| try draft.target_version_set(version);

        out.clear();
        formatters.options = format_options_of(&draft, &registry, .python);
        try formatters.format(languages.source_type(.python, "sample.py"), grouped, &out);
        try std.testing.expectEqualStrings(row.expected, out.const_slice());
    }
}

test "format options derive tabs and line width from conventions and resolved settings" {
    const gpa = std.testing.allocator;
    var registry = try catalog.registry_initialize(gpa);
    defer registry.deinit(gpa);

    var draft: Draft = try .init(gpa, Limits.default.draft());
    defer draft.deinit(gpa);

    try draft.threshold_set("line_length_max", 79);

    const odin_options = format_options_of(&draft, &registry, .odin);
    const go_options = format_options_of(&draft, &registry, .go);
    const python_options = format_options_of(&draft, &registry, .python);

    try std.testing.expect(odin_options.tabs);
    try std.testing.expect(go_options.tabs);
    try std.testing.expect(!python_options.tabs);
    try std.testing.expectEqual(@as(?u32, 79), odin_options.line_width);
    try std.testing.expectEqual(@as(?u32, 79), python_options.line_width);

    const formatters = try gpa.create(Formatters);
    defer gpa.destroy(formatters);

    try formatters.init(gpa, &format_capacity_test, .initMany(&.{ .odin, .python }), &.{});
    defer formatters.deinit(gpa);

    var out: Buffer = try .init(gpa, 1 << 12);
    defer out.deinit(gpa);

    formatters.options = odin_options;
    try formatters.format(
        languages.source_type(.odin, "sample.odin"),
        "package p\n\nmain :: proc() {\n    x := 1\n}\n",
        &out,
    );

    try std.testing.expectEqualStrings(
        "package p\n\nmain :: proc() {\n\tx := 1\n}\n",
        out.const_slice(),
    );

    out.clear();
    formatters.options = python_options;
    try formatters.format(
        languages.source_type(.python, "sample.py"),
        "def f():\n    result = some_function_name(argument_one, argument_two, " ++
            "argument_three_xxxxxxxx)\n",
        &out,
    );

    try std.testing.expect(std.mem.find(u8, out.const_slice(), "(\n") != null);
}
