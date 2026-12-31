const std = @import("std");
const assert = std.debug.assert;
const json = @import("json");
const scylla = @import("scylla");
const cache = @import("cache.zig");
const cli = @import("../config.zig").options;
const coverage = @import("../rules.zig").coverage;
const languages = @import("../linter.zig").languages;
const metadata = @import("../config.zig").metadata;
const scan = scylla.scan;
const Buffer = scylla.Buffer;
const Configuration = @import("../config.zig").Configuration;
const Discovery = @import("../config.zig").Discovery;
const Draft = @import("../config.zig").Draft;
const Language = scylla.Language;
const Limits = @import("../limits.zig");
const Options = cli.Options;
const Reporter = @import("reporter.zig");
const Rule = scylla.Rule;
const Rules = @import("../rules.zig");
const Setting = scylla.config.Setting;
const Settings = @import("../linter.zig").Settings;
const Terminal = scylla.Terminal;
const Workspace = @import("workspace.zig");
const log = scylla.log;
const rule_count_max = scylla.limits.rule_count_max;

cache_directory: []const u8,
configuration: Configuration,
io: std.Io,
options: *const Options,
output: Buffer,
overflowed: bool,
rules: Rules,
target: Terminal.Target,
walked: ?Walked,

const Printer = @This();
pub const Error = Configuration.LoadError || Reporter.Error || error{
    OptionUnknown,
    RuleUnknown,
};

const Walked = struct {
    ignores: Workspace.Ignores,
    workspace: Workspace,
};

const UTF8Step = struct {
    length: u3,
    valid: bool,
};

const option_separator: [option_separator_bytes]u8 = @splat('-');
const option_separator_bytes: u32 = 72;
const utf8_replacement = "\xef\xbf\xbd";

const schema_options: json.Writer.Options = .{
    .indent = 2,
    .layout = .pretty,
    .non_finite = .refused,
    .notation = .ecmascript,
    .utf8 = .checked,
};

const schema_uri = "https://json-schema.org/draft/2020-12/schema";
const version_digits = "[0-9]+(\\.[0-9]+)*";
const version_clause = "((==|!=)\\s*" ++ version_digits ++ "(\\.\\*)?|" ++
    "(>=|<=|~=|>|<|\\^|=)?\\s*" ++ version_digits ++ ")";
const required_version_pattern = "^\\s*(" ++ version_clause ++ ")?\\s*" ++
    "(,\\s*(" ++ version_clause ++ ")?\\s*){0,15}$";
const severity_names = [_][]const u8{
    "error",
    "hint",
    "info",
    "information",
    "warn",
    "warning",
};

pub fn prints(options: *const Options) bool {
    return switch (options.mode) {
        .artifacts, .config, .rule => true,
        .lint => options.show_files or options.show_settings,
        .clean, .format, .selftest, .server, .tokens => false,
    };
}

pub fn init(
    printer: *Printer,
    gpa: std.mem.Allocator,
    io: std.Io,
    options: *const Options,
    limits: *const Limits,
    environment: *const std.process.Environ.Map,
) Error!void {
    assert(prints(options));
    assert(limits.artifact_bytes_max > 0);

    printer.cache_directory = cache.directory_default;
    printer.io = io;
    printer.options = options;
    printer.overflowed = false;
    printer.walked = null;
    printer.rules = try .init(gpa);
    printer.configuration = try .init(gpa, &limits.configuration());

    try printer.configuration.load(io, &printer.rules.registry, options);
    try artifact_subject_validate(options);
    try config_name_validate(options);
    try printer.rule_name_validate();

    printer.cache_directory = cache.directory_named(&.{ .named = options.cache_directory }) orelse
        cache.directory_named(&.{ .named = environment.get(cache.directory_variable) }) orelse
        printer.configuration.draft.cache_directory_path() orelse
        cache.directory_default;

    if (options.show_files) try printer.walk(gpa, limits, environment);

    printer.output = try .init(gpa, output_bytes_of(options, limits));
    printer.target = try Reporter.target_of(io, options.output_file);
}

fn artifact_subject_validate(options: *const Options) error{OptionUnknown}!void {
    if (options.mode != .artifacts) return;

    const subject = options.subject orelse {
        log.line("artifacts takes coverage, rules, schema, or settings", .{});

        return error.OptionUnknown;
    };

    if (std.mem.eql(u8, subject, "coverage")) return;
    if (std.mem.eql(u8, subject, "rules")) return;
    if (std.mem.eql(u8, subject, "schema")) return;
    if (std.mem.eql(u8, subject, "settings")) return;

    log.line(
        "error: unknown artifacts subject '{s}'; artifacts takes coverage, rules, schema, or " ++
            "settings",
        .{scan.utf8_or(&.{ .bytes = subject, .fallback = "<subject>" })},
    );

    return error.OptionUnknown;
}

fn output_bytes_of(options: *const Options, limits: *const Limits) u32 {
    assert(limits.artifact_bytes_max > 0);
    assert(limits.workspace_bytes_max >= limits.path_bytes_max);

    if (!options.show_files) return limits.artifact_bytes_max;

    const listing_bytes_max: u64 = @as(u64, limits.workspace_bytes_max) * utf8_replacement.len +
        limits.workspace_file_count_max;

    assert(listing_bytes_max <= std.math.maxInt(u32));

    return @max(limits.artifact_bytes_max, @as(u32, @intCast(listing_bytes_max)));
}

fn config_name_validate(options: *const Options) error{OptionUnknown}!void {
    if (options.mode != .config) return;
    if (options.show_settings) return;
    if (options.all) return;
    if (options.paths.empty()) return;

    const name = options.paths.get(0);
    if (option_named(name) != null) return;

    log.line("error: {s} names no option; run `tigerstyle-lsp config --all` to see them all", .{
        scan.utf8_or(&.{ .bytes = name, .fallback = "<line>" }),
    });

    return error.OptionUnknown;
}

fn rule_name_validate(printer: *const Printer) error{RuleUnknown}!void {
    if (printer.options.mode != .rule) return;

    const subject = printer.options.subject orelse return;

    if (printer.rules.find(subject) != null) return;
    if (printer.rules.find_name(subject) != null) return;

    log.line("no rule named {s}", .{scan.utf8_or(&.{ .bytes = subject, .fallback = "<line>" })});

    return error.RuleUnknown;
}

fn walk(
    printer: *Printer,
    gpa: std.mem.Allocator,
    limits: *const Limits,
    environment: *const std.process.Environ.Map,
) Error!void {
    assert(printer.options.show_files);
    assert(printer.walked == null);

    printer.walked = .{
        .ignores = try .init(gpa, limits.ignores()),
        .workspace = try .init(gpa, &limits.workspace()),
    };

    const walked = &printer.walked.?;

    walked.workspace.log = .{ .silent = printer.options.silent };
    walked.ignores.base_resolve(printer.io);
    walked.ignores.excludes_resolve(printer.io, walked.workspace.log, environment);

    var discovery: Discovery = try .init(gpa, limits, printer.options);

    const discovered: Workspace.Discovered = .{
        .context = .{
            .io = printer.io,
            .limits = limits,
            .options = printer.options,
            .registry = &printer.rules.registry,
            .root = &printer.configuration,
        },
        .discovery = &discovery,
        .gpa = gpa,
    };

    const paths = printer.options.paths.const_slice();

    walked.ignores.apply(&printer.configuration.draft, printer.configuration.root());
    try walked.workspace.collect(printer.io, paths, &walked.ignores, &discovered);
}

pub fn run(printer: *Printer) u8 {
    printer.output.clear();
    printer.overflowed = false;

    switch (printer.options.mode) {
        .artifacts => printer.artifacts_write(),
        .config => printer.config_write(),
        .lint => printer.lint_write(),
        .rule => printer.rule_write(),
        .clean, .format, .selftest, .server, .tokens => unreachable,
    }

    if (printer.overflowed) {
        log.line("the artifact outgrew the {d} byte buffer", .{printer.output.capacity()});
    }

    if (!printer.send()) return cli.exit_failure;
    if (printer.overflowed) return cli.exit_failure;

    if (printer.walked) |*walked| {
        if (walked.workspace.failure_count() > 0) return cli.exit_failure;
    }

    return cli.exit_success;
}

fn send(printer: *Printer) bool {
    const text = printer.output.const_slice();

    switch (printer.target) {
        .file => |held| {
            defer held.handle.close(held.io);

            held.handle.writeStreamingAll(held.io, text) catch |err| {
                log.line("the output file could not be written in full: {t}", .{err});

                return false;
            };
        },
        .stdout => |io| std.Io.File.stdout().writeStreamingAll(io, text) catch |err| {
            log.line("standard output could not be written in full: {t}", .{err});

            return false;
        },
        .memory, .stderr => unreachable,
    }

    return true;
}

fn put(printer: *Printer, comptime format: []const u8, arguments: anytype) void {
    assert(format.len > 0);

    printer.output.print_pieces(format, arguments) catch |err| switch (err) {
        error.Overflow => printer.overflowed = true,
    };
}

fn artifacts_write(printer: *Printer) void {
    assert(printer.options.mode == .artifacts);

    const subject = printer.options.subject orelse "";
    if (std.mem.eql(u8, subject, "coverage")) return printer.coverage_write();
    if (std.mem.eql(u8, subject, "rules")) return printer.rules_table();
    if (std.mem.eql(u8, subject, "schema")) return printer.schema_write();

    if (std.mem.eql(u8, subject, "settings")) {
        Setting.documentation_write(&printer.output, &metadata.options) catch {
            printer.overflowed = true;
        };

        return;
    }

    unreachable;
}

fn schema_write(printer: *Printer) void {
    assert(printer.output.empty());
    assert(printer.rules.count() > 0);

    var sink = printer.output.writer();
    var writer: json.Writer = .init(&sink.interface, schema_options);

    printer.schema_document_write(&writer) catch |err| switch (err) {
        error.WriteFailed => {
            printer.overflowed = true;

            return;
        },
        error.DepthExceeded,
        error.EnumerationUnrecognized,
        error.FloatNonFinite,
        error.RawMalformed,
        => unreachable,
    };

    writer.finish();
}

fn schema_document_write(printer: *const Printer, writer: *json.Writer) json.Writer.Error!void {
    assert(printer.rules.count() > 0);
    assert(metadata.options.len > 0);

    try writer.object_begin();
    try writer.key("$schema");
    try writer.string(schema_uri);
    try writer.key("title");
    try writer.string("tigerstyle.toml");
    try writer.key("type");
    try writer.string("object");
    try writer.key("additionalProperties");
    try writer.boolean(false);
    try printer.schema_defs_write(writer);
    try writer.key("properties");
    try writer.object_begin();

    for (&metadata.options) |*option| try schema_option_pair_write(writer, option);

    try writer.object_end();
    try writer.object_end();
}

fn schema_defs_write(printer: *const Printer, writer: *json.Writer) json.Writer.Error!void {
    assert(printer.rules.count() > 0);
    assert(severity_names.len > 0);

    try writer.key("$defs");
    try writer.object_begin();
    try schema_def_language_override_write(writer);
    try schema_def_limit_write(writer);
    try schema_def_non_empty_string_write(writer);
    try schema_def_non_empty_strings_write(writer);
    try schema_def_per_file_ignores_write(writer);
    try schema_def_required_version_write(writer);
    try printer.schema_def_selector_write(writer);
    try schema_def_selectors_write(writer);
    try schema_def_severity_write(writer);
    try printer.schema_def_severity_map_write(writer);
    try schema_def_target_version_write(writer);
    try writer.object_end();
}

fn schema_def_language_override_write(writer: *json.Writer) json.Writer.Error!void {
    assert(metadata.options.len > 0);

    try writer.key("language_override");
    try writer.object_begin();
    try writer.key("type");
    try writer.string("object");
    try writer.key("additionalProperties");
    try writer.boolean(false);
    try writer.key("properties");
    try writer.object_begin();

    for (&metadata.options) |*option| {
        if (!option_in_language_table(option)) continue;

        try schema_option_pair_write(writer, option);
    }

    try writer.object_end();
    try writer.object_end();
}

fn option_in_language_table(option: *const Setting) bool {
    assert(option.name.len > 0);

    if (option.kind == .integer) return true;
    if (std.mem.eql(u8, option.name, "extend_select")) return true;
    if (std.mem.eql(u8, option.name, "ignore")) return true;
    if (std.mem.eql(u8, option.name, "select")) return true;
    return std.mem.eql(u8, option.name, "severity");
}

fn schema_def_limit_write(writer: *json.Writer) json.Writer.Error!void {
    try writer.key("limit");
    try writer.object_begin();
    try writer.key("type");
    try writer.string("integer");
    try writer.key("minimum");
    try writer.integer(1);
    try writer.key("maximum");
    try writer.integer(std.math.maxInt(u32));
    try writer.object_end();
}

fn schema_def_non_empty_string_write(writer: *json.Writer) json.Writer.Error!void {
    try writer.key("non_empty_string");
    try writer.object_begin();
    try writer.key("type");
    try writer.string("string");
    try writer.key("minLength");
    try writer.integer(1);
    try writer.object_end();
}

fn schema_def_non_empty_strings_write(writer: *json.Writer) json.Writer.Error!void {
    try writer.key("non_empty_strings");
    try writer.object_begin();
    try writer.key("type");
    try writer.string("array");
    try writer.key("items");
    try writer.object_begin();
    try writer.key("$ref");
    try writer.string("#/$defs/non_empty_string");
    try writer.object_end();
    try writer.object_end();
}

fn schema_def_per_file_ignores_write(writer: *json.Writer) json.Writer.Error!void {
    try writer.key("per_file_ignores_map");
    try writer.object_begin();
    try writer.key("type");
    try writer.string("object");
    try writer.key("propertyNames");
    try writer.object_begin();
    try writer.key("minLength");
    try writer.integer(1);
    try writer.object_end();
    try writer.key("additionalProperties");
    try writer.object_begin();
    try writer.key("$ref");
    try writer.string("#/$defs/selectors");
    try writer.object_end();
    try writer.object_end();
}

fn schema_def_required_version_write(writer: *json.Writer) json.Writer.Error!void {
    assert(required_version_pattern.len > 0);

    try writer.key("required_version_string");
    try writer.object_begin();
    try writer.key("type");
    try writer.string("string");
    try writer.key("pattern");
    try writer.string(required_version_pattern);
    try writer.object_end();
}

fn schema_def_selector_write(
    printer: *const Printer,
    writer: *json.Writer,
) json.Writer.Error!void {
    assert(printer.rules.count() > 0);
    assert(printer.rules.count() <= rule_count_max);

    var entries: [rule_count_max * 8][]const u8 = undefined;
    var count: usize = 0;

    entries[count] = "ALL";
    count += 1;

    for (0..printer.rules.count()) |index| {
        const rule = printer.rules.at(@intCast(index));

        for (1..rule.code.len + 1) |prefix_length| {
            entries[count] = rule.code[0..prefix_length];
            count += 1;
        }

        entries[count] = rule.name;
        count += 1;
    }

    assert(count <= entries.len);

    std.sort.pdq([]const u8, entries[0..count], {}, slice_less);

    try writer.key("selector");
    try writer.object_begin();
    try writer.key("type");
    try writer.string("string");
    try writer.key("enum");
    try writer.array_begin();

    var previous: []const u8 = "";

    for (entries[0..count]) |entry| {
        if (std.mem.eql(u8, entry, previous)) continue;

        try writer.string(entry);
        previous = entry;
    }

    try writer.array_end();
    try writer.object_end();
}

fn schema_def_selectors_write(writer: *json.Writer) json.Writer.Error!void {
    try writer.key("selectors");
    try writer.object_begin();
    try writer.key("type");
    try writer.string("array");
    try writer.key("items");
    try writer.object_begin();
    try writer.key("$ref");
    try writer.string("#/$defs/selector");
    try writer.object_end();
    try writer.object_end();
}

fn schema_def_severity_write(writer: *json.Writer) json.Writer.Error!void {
    assert(severity_names.len > 0);

    try writer.key("severity");
    try writer.object_begin();
    try writer.key("type");
    try writer.string("string");
    try writer.key("enum");
    try writer.array_begin();

    for (severity_names) |name| try writer.string(name);

    try writer.array_end();
    try writer.object_end();
}

fn schema_def_severity_map_write(
    printer: *const Printer,
    writer: *json.Writer,
) json.Writer.Error!void {
    assert(printer.rules.count() > 0);
    assert(printer.rules.count() <= rule_count_max);

    var keys: [rule_count_max * 2][]const u8 = undefined;
    var count: usize = 0;

    for (0..printer.rules.count()) |index| {
        const rule = printer.rules.at(@intCast(index));

        keys[count] = rule.code;
        count += 1;
        keys[count] = rule.name;
        count += 1;
    }

    assert(count <= keys.len);

    std.sort.pdq([]const u8, keys[0..count], {}, slice_less);

    try writer.key("severity_map");
    try writer.object_begin();
    try writer.key("type");
    try writer.string("object");
    try writer.key("additionalProperties");
    try writer.boolean(false);
    try writer.key("properties");
    try writer.object_begin();

    for (keys[0..count]) |key_name| {
        try writer.key(key_name);
        try writer.object_begin();
        try writer.key("$ref");
        try writer.string("#/$defs/severity");
        try writer.object_end();
    }

    try writer.object_end();
    try writer.object_end();
}

fn schema_def_target_version_write(writer: *json.Writer) json.Writer.Error!void {
    const PythonVersion = scylla.Front.Options.PythonVersion;
    const versions = std.enums.values(PythonVersion);

    assert(versions.len > 0);

    try writer.key("target_version_string");
    try writer.object_begin();
    try writer.key("type");
    try writer.string("string");
    try writer.key("enum");
    try writer.array_begin();

    for (versions) |candidate| {
        try writer.string(@tagName(candidate));
        try writer.string(candidate.name());
    }

    try writer.array_end();
    try writer.object_end();
}

fn schema_option_pair_write(writer: *json.Writer, option: *const Setting) json.Writer.Error!void {
    assert(option.name.len > 0);
    assert(option.description.len > 0);

    var kebab: [Setting.name_bytes_max]u8 = undefined;

    try schema_property_write(writer, option, option.name);

    if (Setting.kebab_of(option.name, &kebab)) |spelled| {
        try schema_property_write(writer, option, spelled);
    }
}

fn schema_property_write(
    writer: *json.Writer,
    option: *const Setting,
    spelling: []const u8,
) json.Writer.Error!void {
    assert(spelling.len > 0);
    assert(spelling.len == option.name.len);

    try writer.key(spelling);
    try writer.object_begin();

    if (std.mem.eql(u8, option.name, "language")) {
        try schema_language_property_body(writer, option);
        try writer.object_end();

        return;
    }

    if (schema_reference_of(option)) |reference| {
        try writer.key("$ref");
        try writer.string(reference);
    } else {
        try writer.key("type");
        try writer.string("boolean");
    }

    try writer.key("description");
    try writer.string(option.description);

    if (option.default.len > 0) {
        try writer.key("default");

        switch (option.kind) {
            .boolean, .integer => try writer.raw(option.default),
            .map, .strings, .text => try writer.string(option.default),
        }
    }

    try writer.object_end();
}

fn schema_language_property_body(
    writer: *json.Writer,
    option: *const Setting,
) json.Writer.Error!void {
    assert(std.mem.eql(u8, option.name, "language"));
    assert(languages.linted.len > 0);

    try writer.key("type");
    try writer.string("object");
    try writer.key("description");
    try writer.string(option.description);
    try writer.key("additionalProperties");
    try writer.boolean(false);
    try writer.key("properties");
    try writer.object_begin();

    for (languages.linted) |language| {
        try writer.key(language.name());
        try writer.object_begin();
        try writer.key("$ref");
        try writer.string("#/$defs/language_override");
        try writer.object_end();
    }

    try writer.object_end();
}

fn schema_reference_of(option: *const Setting) ?[]const u8 {
    assert(option.name.len > 0);

    return switch (option.kind) {
        .boolean => null,
        .integer => "#/$defs/limit",
        .text => if (std.mem.eql(u8, option.name, "required_version"))
            "#/$defs/required_version_string"
        else if (std.mem.eql(u8, option.name, "target_version"))
            "#/$defs/target_version_string"
        else
            "#/$defs/non_empty_string",
        .strings => if (option_is_non_empty_strings(option.name))
            "#/$defs/non_empty_strings"
        else
            "#/$defs/selectors",
        .map => if (std.mem.eql(u8, option.name, "severity"))
            "#/$defs/severity_map"
        else
            "#/$defs/per_file_ignores_map",
    };
}

fn option_is_non_empty_strings(name: []const u8) bool {
    assert(name.len > 0);

    const names = [_][]const u8{
        "exclude",
        "extend_exclude",
        "extend_include",
        "include",
        "parameter_exempt_types",
    };

    for (names) |held| {
        if (std.mem.eql(u8, name, held)) return true;
    }

    return false;
}

fn slice_less(_: void, left: []const u8, right: []const u8) bool {
    return std.mem.lessThan(u8, left, right);
}

fn coverage_write(printer: *Printer) void {
    assert(printer.rules.count() > 0);
    assert(printer.output.empty());

    printer.put("# Coverage\n", .{});
    printer.put("\n", .{});

    printer.put(
        "The table shows which rules are checked in each language. An inapplicable rule " ++
            "checks a construct that the language does not have. The reasons are listed " ++
            "after the table.\n",
        .{},
    );

    printer.put("\n", .{});
    printer.coverage_matrix();
    printer.put("\n", .{});
    printer.put("## Gaps\n", .{});
    printer.put("\n", .{});
    printer.coverage_gaps();
}

fn coverage_matrix(printer: *Printer) void {
    assert(printer.rules.count() > 0);

    printer.put("| Rule |", .{});

    for (languages.linted) |language| {
        printer.put(" ", .{});
        printer.titled_write(language);
        printer.put(" |", .{});
    }

    printer.put("\n", .{});
    printer.put("|---|", .{});

    for (languages.linted) |_| printer.put("---|", .{});

    printer.put("\n", .{});

    var previous: []const u8 = "";

    for (0..rule_count_max) |_| {
        const rule = rule_after(&printer.rules, previous) orelse break;

        previous = rule.code;

        printer.put("| {s} |", .{rule.code});

        for (languages.linted) |language| {
            const gap = coverage.gap_of(rule.code, language);
            const state = if (gap) |found| found.support.text() else "Checked";

            printer.put(" {s}. |", .{state});
        }

        printer.put("\n", .{});
    }

    assert(previous.len > 0);
}

fn coverage_gaps(printer: *Printer) void {
    assert(coverage.gaps.len > 0);

    printer.put("| Rule | Language | Support | Reason |\n", .{});
    printer.put("|---|---|---|---|\n", .{});

    for (coverage.gaps) |gap| {
        printer.put("| {s} | {s} | {s} | {s} |\n", .{
            gap.code,
            gap.language.name(),
            gap.support.text(),
            gap.reason,
        });
    }
}

fn titled_write(printer: *Printer, language: Language) void {
    assert(languages.linted_set.contains(language));

    const identifier = language.name();

    assert(identifier.len > 0);

    const spelled: ?[]const u8 = switch (language) {
        .go => "Go",
        .javascript => "JavaScript",
        .odin => "Odin",
        .python => "Python",
        .rust => "Rust",
        .typescript => "TypeScript",
        .zig => "Zig",
        .css, .markup => null,
    };

    if (spelled) |text| {
        printer.put("{s}", .{text});

        return;
    }

    printer.put("{c}{s}", .{ std.ascii.toUpper(identifier[0]), identifier[1..] });
}

fn rules_table(printer: *Printer) void {
    assert(printer.rules.count() > 0);

    printer.put("| Code | Name | Default | Severity | What it means | Languages |\n", .{});
    printer.put("|---|---|---|---|---|---|\n", .{});

    var previous: []const u8 = "";

    for (0..rule_count_max) |_| {
        const rule = rule_after(&printer.rules, previous) orelse break;

        previous = rule.code;

        printer.put("| {s} | `{s}` | {s} | {s} | {s} | ", .{
            rule.code,
            rule.name,
            default_text(rule),
            rule.severity.name(),
            rule.summary,
        });

        if (reached_count(rule) == languages.linted.len) {
            printer.put("All", .{});
        } else {
            printer.languages_listed(rule);
        }

        printer.put(" |\n", .{});
    }

    assert(previous.len > 0);
}

fn languages_listed(printer: *Printer, rule: *const Rule) void {
    var written: u32 = 0;

    for (languages.linted) |language| {
        if (coverage.gap_of(rule.code, language) != null) continue;

        if (written > 0) printer.put(", ", .{});

        printer.titled_write(language);
        written += 1;
    }

    assert(written < languages.linted.len);
}

fn reached_count(rule: *const Rule) u32 {
    var named: u32 = 0;

    for (languages.linted) |language| {
        if (coverage.gap_of(rule.code, language) == null) named += 1;
    }

    assert(named <= languages.linted.len);

    return named;
}

fn config_write(printer: *Printer) void {
    const options = printer.options;

    assert(options.mode == .config);

    if (options.show_settings) return printer.resolved_write();
    if (options.all) return printer.options_write();
    if (options.paths.empty()) return printer.options_write();

    const option = option_named(options.paths.get(0)).?;

    printer.option_write(option);
}

fn options_write(printer: *Printer) void {
    assert(metadata.options.len > 0);
    assert(printer.output.empty());

    for (&metadata.options, 0..) |*option, index| {
        if (index > 0) {
            printer.put("\n", .{});
            printer.put("{s}\n", .{&option_separator});
            printer.put("\n", .{});
        }

        printer.option_write(option);
    }
}

fn option_write(printer: *Printer, option: *const Setting) void {
    assert(option.name.len > 0);
    assert(option.example.len > 0);

    printer.put("{s}\n", .{option.name});
    printer.put("\n", .{});
    printer.put("{s}\n", .{option.description});
    printer.put("\n", .{});

    if (option_default_text(option)) |default_value| {
        printer.put("Default: {s}\n", .{default_value});
        printer.put("\n", .{});
    }

    printer.put("Example:\n", .{});
    printer.put("\n", .{});
    printer.put("{s}\n", .{option.example});
}

fn option_default_text(option: *const Setting) ?[]const u8 {
    assert(option.name.len > 0);

    if (option.default.len > 0) return option.default;
    if (std.mem.eql(u8, option.name, "exclude")) return "the built-in skip list";
    if (std.mem.eql(u8, option.name, "fixable")) return "ALL";
    if (std.mem.eql(u8, option.name, "select")) return "the default rule set";
    return null;
}

fn option_named(name: []const u8) ?*const Setting {
    assert(name.len <= std.math.maxInt(u32));

    var kebab: [Setting.name_bytes_max]u8 = undefined;

    for (&metadata.options) |*option| {
        if (std.mem.eql(u8, option.name, name)) return option;

        if (Setting.kebab_of(option.name, &kebab)) |spelled| {
            if (std.mem.eql(u8, spelled, name)) return option;
        }
    }

    return null;
}

fn lint_write(printer: *Printer) void {
    assert(printer.options.mode == .lint);

    if (printer.options.show_files) return printer.files_write();

    assert(printer.options.show_settings);

    printer.resolved_write();
}

fn files_write(printer: *Printer) void {
    const workspace = &printer.walked.?.workspace;

    assert(printer.options.show_files);
    assert(printer.output.empty());

    for (0..workspace.count()) |index| {
        const path = workspace.path(@intCast(index));

        utf8_lossy_push(&printer.output, path) catch |err| switch (err) {
            error.Overflow => printer.overflowed = true,
        };

        printer.put("\n", .{});
    }

    assert(!printer.overflowed);
}

fn utf8_lossy_push(target: *Buffer, bytes: []const u8) Buffer.CapacityError!void {
    assert(bytes.len <= std.math.maxInt(u32));
    assert(target.capacity() >= utf8_replacement.len);

    if (std.unicode.utf8ValidateSlice(bytes)) {
        try target.push(bytes);

        return;
    }

    var offset: usize = 0;

    for (0..bytes.len) |_| {
        if (offset >= bytes.len) break;

        const step = utf8_step(bytes, offset);
        const piece = if (step.valid) bytes[offset .. offset + step.length] else utf8_replacement;

        try target.push(piece);
        offset += step.length;
    }

    assert(offset == bytes.len);
}

fn utf8_step(bytes: []const u8, offset: usize) UTF8Step {
    assert(offset < bytes.len);
    assert(bytes.len <= std.math.maxInt(u32));

    const slice = bytes[offset..];

    const step: UTF8Step = switch (slice[0]) {
        0x00...0x7f => .{ .length = 1, .valid = true },
        0xc2...0xdf => utf8_step_two(slice),
        0xe0...0xef => utf8_step_three(slice),
        0xf0...0xf4 => utf8_step_four(slice),
        else => .{ .length = 1, .valid = false },
    };

    assert(step.length >= 1);
    assert(step.length <= slice.len);

    return step;
}

fn utf8_step_two(slice: []const u8) UTF8Step {
    assert(slice.len >= 1);
    assert(slice[0] >= 0xc2);
    assert(slice[0] <= 0xdf);

    if (slice.len >= 2) {
        if (slice[1] & 0xc0 == 0x80) return .{ .length = 2, .valid = true };
    }

    return .{ .length = 1, .valid = false };
}

fn utf8_step_three(slice: []const u8) UTF8Step {
    assert(slice.len >= 1);
    assert(slice[0] >= 0xe0);
    assert(slice[0] <= 0xef);

    if (slice.len < 2) return .{ .length = 1, .valid = false };

    const second_low: u8 = if (slice[0] == 0xe0) 0xa0 else 0x80;
    const second_high: u8 = if (slice[0] == 0xed) 0x9f else 0xbf;

    if (slice[1] < second_low) return .{ .length = 1, .valid = false };
    if (slice[1] > second_high) return .{ .length = 1, .valid = false };

    if (slice.len >= 3) {
        if (slice[2] & 0xc0 == 0x80) return .{ .length = 3, .valid = true };
    }

    return .{ .length = 2, .valid = false };
}

fn utf8_step_four(slice: []const u8) UTF8Step {
    assert(slice.len >= 1);
    assert(slice[0] >= 0xf0);
    assert(slice[0] <= 0xf4);

    if (slice.len < 2) return .{ .length = 1, .valid = false };

    const second_low: u8 = if (slice[0] == 0xf0) 0x90 else 0x80;
    const second_high: u8 = if (slice[0] == 0xf4) 0x8f else 0xbf;

    if (slice[1] < second_low) return .{ .length = 1, .valid = false };
    if (slice[1] > second_high) return .{ .length = 1, .valid = false };
    if (slice.len < 3) return .{ .length = 2, .valid = false };
    if (slice[2] & 0xc0 != 0x80) return .{ .length = 2, .valid = false };

    if (slice.len >= 4) {
        if (slice[3] & 0xc0 == 0x80) return .{ .length = 4, .valid = true };
    }

    return .{ .length = 3, .valid = false };
}

fn resolved_write(printer: *Printer) void {
    const registry = &printer.rules.registry;
    const draft = &printer.configuration.draft;
    const settings = draft.settings(null, registry);

    assert(settings.thresholds.validate());
    assert(printer.output.empty());

    const raw_target = if (printer.options.paths.empty()) "." else printer.options.paths.get(0);

    const target = if (std.mem.eql(u8, raw_target, "-"))
        (printer.options.stdin_filename orelse "-")
    else
        raw_target;

    const settings_path = printer.configuration.file_path() orelse "none";

    printer.put("Resolved settings for: {s}\n", .{
        scan.utf8_or(&.{ .bytes = target, .fallback = "<path>" }),
    });

    printer.put("Settings path: {s}\n", .{
        scan.utf8_or(&.{ .bytes = settings_path, .fallback = "<path>" }),
    });

    printer.resolved_head_write(draft, &settings);
    printer.resolved_tail_write(draft, &settings);
}

fn resolved_head_write(printer: *Printer, draft: *const Draft, settings: *const Settings) void {
    const thresholds = settings.thresholds;

    assert(thresholds.validate());
    assert(printer.cache_directory.len > 0);

    printer.put("assertions_per_function_min = {d}\n", .{thresholds.assertions_per_function_min});

    printer.put("cache_dir = {s}\n", .{
        scan.utf8_or(&.{ .bytes = printer.cache_directory, .fallback = "<path>" }),
    });

    printer.put("declaration_distance_max = {d}\n", .{thresholds.declaration_distance_max});
    printer.put("else_if_chain_max = {d}\n", .{thresholds.else_if_chain_max});
    printer.resolved_globs_write("exclude", draft, .exclude, draft.exclude_replaced);

    const extend = draft.extend_path() orelse "none";

    printer.put("extend = {s}\n", .{scan.utf8_or(&.{ .bytes = extend, .fallback = "<path>" })});
    printer.resolved_globs_write("extend_exclude", draft, .extend_exclude, true);
    printer.resolved_globs_write("extend_include", draft, .extend_include, true);
    printer.resolved_code_set_write("extend_safe_fixes", settings.safe_fixes);
    printer.resolved_code_set_write("extend_unsafe_fixes", settings.unsafe_fixes);
    printer.resolved_fixable_write(settings);
    printer.put("force_exclude = {s}\n", .{if (draft.force_exclude) "true" else "false"});
    printer.put("function_lines_max = {d}\n", .{thresholds.function_lines_max});
    printer.resolved_globs_write("include", draft, .include, draft.include_replaced);
    printer.resolved_languages_write(draft);
    printer.put("line_length_max = {d}\n", .{thresholds.line_length_max});
    printer.put("lint_generated = {s}\n", .{if (settings.generated_linted) "true" else "false"});
    printer.put("nesting_depth_max = {d}\n", .{thresholds.nesting_depth_max});
}

fn resolved_tail_write(printer: *Printer, draft: *const Draft, settings: *const Settings) void {
    assert(settings.thresholds.validate());
    assert(printer.rules.count() > 0);

    const names = &settings.parameter_exempt_types;

    if (names.count() == 0) {
        printer.put("parameter_exempt_types = []\n", .{});
    } else {
        for (0..names.count()) |index| {
            const name = names.at(@intCast(index));

            printer.put("parameter_exempt_types = {s}\n", .{
                scan.utf8_or(&.{ .bytes = name, .fallback = "<name>" }),
            });
        }
    }

    printer.put("parameters_max = {d}\n", .{settings.thresholds.parameters_max});
    printer.resolved_per_file_ignores_write(draft);

    const preview = draft.selection.preview.enabled;

    printer.put("preview = {s}\n", .{if (preview) "true" else "false"});

    const required = draft.required_version_text() orelse "none";

    printer.put("required_version = {s}\n", .{
        scan.utf8_or(&.{ .bytes = required, .fallback = "<version>" }),
    });

    printer.put("respect_gitignore = {s}\n", .{if (draft.respect_gitignore) "true" else "false"});
    printer.resolved_code_set_write("select", settings.rules);
    printer.resolved_severities_write(settings);
    printer.put("target_version = {s}\n", .{@tagName(settings.python_version)});
    printer.resolved_unfixable_write(settings);
}

fn resolved_globs_write(
    printer: *Printer,
    key: []const u8,
    draft: *const Draft,
    target: Draft.Target,
    replaced: bool,
) void {
    assert(key.len > 0);

    var patterns = draft.glob_patterns(target);

    if (patterns.remaining == 0) {
        if (replaced) {
            printer.put("{s} = []\n", .{key});
        } else {
            printer.put("{s} = (defaults)\n", .{key});
        }

        return;
    }

    for (0..patterns.remaining) |_| {
        const pattern = patterns.next() orelse break;

        printer.put("{s} = {s}\n", .{
            key,
            scan.utf8_or(&.{ .bytes = pattern, .fallback = "<pattern>" }),
        });
    }

    assert(patterns.remaining == 0);
}

fn resolved_code_set_write(
    printer: *Printer,
    key: []const u8,
    codes: scylla.rule.CodeSet,
) void {
    assert(key.len > 0);
    assert(printer.rules.count() > 0);

    if (codes.is_empty()) {
        printer.put("{s} = []\n", .{key});

        return;
    }

    for (0..printer.rules.count()) |index| {
        if (!codes.contains(@intCast(index))) continue;

        const rule = printer.rules.at(@intCast(index));

        printer.put("{s} = {s} ({s})\n", .{ key, rule.code, rule.name });
    }
}

fn resolved_fixable_write(printer: *Printer, settings: *const Settings) void {
    assert(printer.rules.count() > 0);

    const rule_count = printer.rules.count();

    if (settings.fixable.count() >= rule_count) {
        printer.put("fixable = ALL\n", .{});

        return;
    }

    printer.resolved_code_set_write("fixable", settings.fixable);
}

fn resolved_unfixable_write(printer: *Printer, settings: *const Settings) void {
    assert(printer.rules.count() > 0);

    var withheld: scylla.rule.CodeSet = .empty;

    for (0..printer.rules.count()) |index| {
        if (!settings.fixable.contains(@intCast(index))) withheld.insert(@intCast(index));
    }

    printer.resolved_code_set_write("unfixable", withheld);
}

fn resolved_per_file_ignores_write(printer: *Printer, draft: *const Draft) void {
    assert(printer.rules.count() > 0);

    var ignores = draft.file_ignore_patterns();

    if (ignores.remaining == 0) {
        printer.put("per_file_ignores = none\n", .{});

        return;
    }

    for (0..ignores.remaining) |_| {
        const entry = ignores.next() orelse break;

        printer.put("per_file_ignores = {s}:", .{
            scan.utf8_or(&.{ .bytes = entry.pattern, .fallback = "<pattern>" }),
        });

        var written: u32 = 0;

        for (0..printer.rules.count()) |index| {
            if (!entry.codes.contains(@intCast(index))) continue;

            const rule = printer.rules.at(@intCast(index));
            const prefix: []const u8 = if (written == 0) " " else ", ";

            printer.put("{s}{s}", .{ prefix, rule.code });
            written += 1;
        }

        printer.put("\n", .{});
    }

    assert(ignores.remaining == 0);
}

fn resolved_severities_write(printer: *Printer, settings: *const Settings) void {
    assert(printer.rules.count() > 0);

    var written: u32 = 0;

    for (0..printer.rules.count()) |index| {
        const level = settings.severity[index] orelse continue;
        const rule = printer.rules.at(@intCast(index));

        printer.put("severity = {s} ({s}) = {s}\n", .{ rule.code, rule.name, level.name() });
        written += 1;
    }

    if (written == 0) printer.put("severity = none\n", .{});
}

fn resolved_languages_write(printer: *Printer, draft: *const Draft) void {
    assert(languages.linted.len > 0);

    var any = false;

    for (languages.linted) |language| {
        if (!draft.language_has_override(language)) continue;

        any = true;
        printer.resolved_language_write(draft, language);
    }

    if (!any) printer.put("language = none\n", .{});
}

fn resolved_language_write(printer: *Printer, draft: *const Draft, language: Language) void {
    assert(languages.linted_set.contains(language));
    assert(draft.language_has_override(language));

    const name = language.name();
    const overrides = draft.language_overrides.getPtrConst(language);
    const overlay = draft.language_selections.getPtrConst(language);

    inline for (@typeInfo(Settings.Thresholds).@"struct".field_names) |field_name| {
        const limit = @field(overrides.thresholds, field_name);

        if (limit > 0) printer.put("language.{s}.{s} = {d}\n", .{ name, field_name, limit });
    }

    for (0..printer.rules.count()) |index| {
        const level = overrides.severity[index] orelse continue;
        const rule = printer.rules.at(@intCast(index));

        printer.put("language.{s}.severity.{s} = {s}\n", .{ name, rule.code, level.name() });
    }

    const selection_overridden = overlay.is_selected() or overlay.count_of(.extend_select) > 0 or
        overlay.count_of(.ignore) > 0;

    if (selection_overridden) {
        const resolved = draft.settings(language, &printer.rules.registry);

        for (0..printer.rules.count()) |index| {
            if (!resolved.enables(@intCast(index))) continue;

            const rule = printer.rules.at(@intCast(index));

            printer.put("language.{s}.select = {s} ({s})\n", .{ name, rule.code, rule.name });
        }
    }
}

fn rule_write(printer: *Printer) void {
    assert(printer.options.mode == .rule);

    const subject = printer.options.subject orelse return printer.rules_list();
    const found = printer.rules.find(subject) orelse printer.rules.find_name(subject);
    const rule = found.?;

    printer.put("{s} {s}\n", .{ rule.code, rule.name });
    printer.put("\n", .{});
    printer.put("{s}\n", .{rule.description});
    printer.put("\n", .{});
    printer.rule_languages_write(rule);
    printer.put("severity: {s}\n", .{rule.severity.name()});
    printer.put("default: {s}\n", .{default_text(rule)});
    printer.put("group: {s}\n", .{rule.group.name()});

    for (coverage.gaps) |gap| {
        if (!std.mem.eql(u8, gap.code, rule.code)) continue;

        printer.put("{s}: {s}\n", .{ gap.language.name(), gap.reason });
    }

    printer.rule_citations_write(rule);
}

fn rules_list(printer: *Printer) void {
    assert(printer.rules.count() > 0);
    assert(printer.output.empty());

    for (0..printer.rules.count()) |index| {
        const rule = printer.rules.at(@intCast(index));

        printer.put("{s} {s}\n", .{ rule.code, rule.name });
    }
}

fn rule_languages_write(printer: *Printer, rule: *const Rule) void {
    assert(rule.code.len > 0);

    printer.put("languages:", .{});

    for (languages.linted) |language| {
        if (coverage.gap_of(rule.code, language) != null) continue;

        printer.put(" {s}", .{language.name()});
    }

    printer.put("\n", .{});
}

fn rule_citations_write(printer: *Printer, rule: *const Rule) void {
    assert(rule.code.len > 0);

    if (rule.citations.len > 0) printer.put("\n", .{});

    for (rule.citations) |citation| {
        if (std.mem.eql(u8, citation.standard, "TigerStyle")) {
            printer.put("TigerStyle: {s}\n", .{citation.text});
        } else {
            printer.put("{s}\n", .{citation.text});
        }
    }
}

fn rule_after(rules: *const Rules, previous: []const u8) ?*const Rule {
    assert(previous.len <= scylla.limits.rule_code_bytes_max);

    var found: ?*const Rule = null;

    for (0..rules.count()) |index| {
        const rule = rules.at(@intCast(index));
        if (std.mem.order(u8, rule.code, previous) != .gt) continue;

        const held = found orelse {
            found = rule;

            continue;
        };

        if (std.mem.order(u8, rule.code, held.code) == .lt) found = rule;
    }

    if (found) |rule| assert(std.mem.order(u8, rule.code, previous) == .gt);

    return found;
}

fn default_text(rule: *const Rule) []const u8 {
    assert(rule.code.len > 0);

    if (rule.is_preview()) return "preview";
    if (rule.default_on) return "on";
    return "opt-in";
}

test "every schema key is written once" {
    const name_bytes_max = scylla.limits.config_name_bytes_max;
    var buffers: [metadata.options.len][name_bytes_max]u8 = undefined;
    var keys: [metadata.options.len * 2][]const u8 = undefined;
    var key_count: u32 = 0;

    for (metadata.options, &buffers) |option, *buffer| {
        keys[key_count] = option.name;
        key_count += 1;

        if (Setting.kebab_of(option.name, buffer)) |spelled| {
            keys[key_count] = spelled;
            key_count += 1;
        }
    }

    try std.testing.expect(key_count >= metadata.options.len);

    for (keys[0..key_count], 0..) |key, index| {
        for (keys[index + 1 .. key_count]) |other| {
            try std.testing.expect(!std.mem.eql(u8, key, other));
        }
    }
}

test "utf8_lossy_push replaces only invalid sequences and keeps the rest of the path" {
    const gpa = std.testing.allocator;
    var buffer: Buffer = try .init(gpa, 64);
    defer buffer.deinit(gpa);

    const Case = struct {
        expected: []const u8,
        input: []const u8,
    };

    const cases = [_]Case{
        .{ .expected = "dir/caf\xc3\xa9.py", .input = "dir/caf\xc3\xa9.py" },
        .{ .expected = "bad\xef\xbf\xbd.py", .input = "bad\xff.py" },
        .{ .expected = "bad\xef\xbf\xbd\xef\xbf\xbd.py", .input = "bad\xff\xfe.py" },
        .{ .expected = "a\xef\xbf\xbdb", .input = "a\xe2\x82b" },
        .{ .expected = "a\xef\xbf\xbd\xef\xbf\xbdb", .input = "a\xc0\x80b" },
        .{ .expected = "a\xef\xbf\xbd\xef\xbf\xbd\xef\xbf\xbdb", .input = "a\xed\xa0\x80b" },
        .{ .expected = "a\xef\xbf\xbdb", .input = "a\xf0\x90\x80b" },
        .{
            .expected = "a\xef\xbf\xbd\xef\xbf\xbd\xef\xbf\xbd\xef\xbf\xbdb",
            .input = "a\xf4\x90\x80\x80b",
        },
    };

    for (cases) |case| {
        buffer.clear();
        try utf8_lossy_push(&buffer, case.input);
        try std.testing.expectEqualStrings(case.expected, buffer.const_slice());
    }

    var tiny: Buffer = try .init(gpa, 3);
    defer tiny.deinit(gpa);

    try std.testing.expectError(error.Overflow, utf8_lossy_push(&tiny, "a\xff"));
}
