const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const languages = @import("../linter.zig").languages;
const Arguments = scylla.Arguments;
const Draft = @import("draft.zig");
const Format = scylla.report.Format;

pub const SelftestCase = enum {
    allocate,
    deallocate,
    panic,
    reallocate,
};

pub const Invalid = struct {
    expected: []const u8,
    name: []const u8,
    value: []const u8,
};

pub const Options = struct {
    add_suppressions: bool,
    all: bool,
    baseline: ?[]const u8,
    cache_directory: ?[]const u8,
    check: bool,
    color: ?[]const u8,
    config: ?[]const u8,
    diff: bool,
    excludes: List,
    exit_non_zero_on_fix: bool,
    exit_zero: bool,
    extend_fixable: List,
    extend_includes: List,
    extend_select: List,
    fix: bool,
    fix_only: bool,
    fixable: List,
    force_exclude: bool,
    format: Format,
    ignore: List,
    includes: List,
    isolated: bool,
    language: ?[]const u8,
    lint_generated: bool,
    mode: Mode,
    no_cache: bool,
    output_file: ?[]const u8,
    paths: List,
    per_file_ignores: List,
    preview: bool,
    quiet: bool,
    respect_gitignore: ?bool,
    select: List,
    show_files: bool,
    show_fixes: bool,
    show_settings: bool,
    silent: bool,
    statistics: bool,
    stdin_filename: ?[]const u8,
    stdio: bool,
    subject: ?[]const u8,
    target_version: ?[]const u8,
    thresholds: Thresholds,
    timings: bool,
    unfixable: List,
    unsafe_fixes: bool,
    verbose: bool,
    watch: bool,
    write_baseline: ?[]const u8,

    pub fn init(gpa: std.mem.Allocator) std.mem.Allocator.Error!Options {
        var options: Options = undefined;

        options.excludes = try .init(gpa, argument_count_max);
        options.extend_fixable = try .init(gpa, argument_count_max);
        options.extend_includes = try .init(gpa, argument_count_max);
        options.extend_select = try .init(gpa, argument_count_max);
        options.fixable = try .init(gpa, argument_count_max);
        options.ignore = try .init(gpa, argument_count_max);
        options.includes = try .init(gpa, argument_count_max);
        options.paths = try .init(gpa, argument_count_max);
        options.per_file_ignores = try .init(gpa, argument_count_max);
        options.select = try .init(gpa, argument_count_max);
        options.thresholds = try .init(gpa, argument_count_max);
        options.unfixable = try .init(gpa, argument_count_max);

        options.defaults_set(&.{ .mode = .lint, .subject = null });

        assert(options.paths.empty());
        assert(options.select.capacity() == argument_count_max);

        return options;
    }

    pub fn deinit(options: *Options, gpa: std.mem.Allocator) void {
        assert(options.paths.capacity() == argument_count_max);
        assert(options.thresholds.capacity() == argument_count_max);

        options.excludes.deinit(gpa);
        options.extend_fixable.deinit(gpa);
        options.extend_includes.deinit(gpa);
        options.extend_select.deinit(gpa);
        options.fixable.deinit(gpa);
        options.ignore.deinit(gpa);
        options.includes.deinit(gpa);
        options.paths.deinit(gpa);
        options.per_file_ignores.deinit(gpa);
        options.select.deinit(gpa);
        options.thresholds.deinit(gpa);
        options.unfixable.deinit(gpa);
        options.* = undefined;
    }

    pub fn colored(
        options: *const Options,
        target: *const scylla.Terminal.Target,
        environment: *const std.process.Environ.Map,
    ) bool {
        if (options.color) |named| assert(named.len <= argument_bytes_max);
        if (options.output_file) |named| assert(named.len > 0);

        if (!options.format.colors()) return false;
        if (options.output_file != null) return false;

        const named = options.color orelse "auto";
        const chosen = scylla.Terminal.Color.of(named) orelse .auto;

        return chosen.resolved_in(target, environment);
    }

    pub fn positive_decimal_parse(text: []const u8) ?u32 {
        assert(text.len <= std.math.maxInt(u32));

        if (text.len == 0) return null;

        for (text) |byte| {
            if (!std.ascii.isDigit(byte)) return null;
        }

        const value = std.fmt.parseUnsigned(u32, text, 10) catch |err| switch (err) {
            error.InvalidCharacter => unreachable,
            error.Overflow => return null,
        };

        if (value == 0) return null;

        assert(value > 0);

        return value;
    }

    fn defaults_set(
        options: *Options,
        target: *const struct { mode: Mode, subject: ?[]const u8 },
    ) void {
        if (target.subject) |text| {
            assert(text.len <= argument_bytes_max);
            assert(target.mode == .artifacts or target.mode == .rule);
        }

        inline for (@typeInfo(Options).@"struct".field_names) |name| {
            const Field = @FieldType(Options, name);

            if (Field == bool) @field(options, name) = false;
            if (Field == ?[]const u8) @field(options, name) = null;
            if (Field == List) @field(options, name).clear();
        }

        options.format = .full;
        options.mode = target.mode;
        options.respect_gitignore = null;
        options.subject = target.subject;

        options.thresholds.clear();

        assert(!options.fix);
        assert(options.paths.empty());
    }
};

const Mode = union(enum) {
    artifacts,
    clean,
    config,
    format,
    lint,
    rule,
    selftest: SelftestCase,
    server,
    tokens,
};

const ModeTag = std.meta.Tag(Mode);
const ModeSet = std.EnumSet(ModeTag);

pub const Exit = union(enum) {
    completions: []const u8,
    help,
    invalid: Invalid,
    message: []const u8,
    missing: []const u8,
    unexpected: []const u8,
    usage,
    version,

    pub fn code(exit: *const Exit) u8 {
        const result: u8 = switch (exit.*) {
            .completions, .help, .version => exit_success,
            .invalid, .message, .missing, .unexpected, .usage => exit_usage,
        };

        assert(result == exit_success or result == exit_usage);

        return result;
    }
};

const Threshold = struct {
    key: []const u8,
    value: []const u8,
};

const List = scylla.ArrayType([]const u8);

const Next = union(enum) {
    absent,
    option: []const u8,
    text: []const u8,
};

const Thresholds = scylla.ArrayType(Threshold);

const Flag = enum {
    add_suppressions,
    all,
    check,
    diff,
    exit_non_zero_on_fix,
    exit_zero,
    fix,
    fix_only,
    force_exclude,
    isolated,
    lint_generated,
    no_cache,
    preview,
    quiet,
    show_files,
    show_fixes,
    show_settings,
    silent,
    statistics,
    stdio,
    timings,
    unsafe_fixes,
    verbose,
    watch,
};

const Value = enum {
    baseline,
    cache_directory,
    color,
    config,
    exclude,
    extend_fixable,
    extend_include,
    extend_select,
    fixable,
    format,
    ignore,
    include,
    language,
    output_file,
    per_file_ignores,
    respect_gitignore,
    select,
    stdin_filename,
    target_version,
    unfixable,
    write_baseline,
};

const Word = enum {
    artifacts,
    check,
    clean,
    completions,
    config,
    format,
    lint,
    rule,
    selftest,
    server,
    tokens,
    version,
};

const CommandSpec = struct {
    description: []const u8,
    listed: bool = true,
    name: []const u8,
    word: Word,
};

const ConflictOption = enum {
    add_suppressions,
    config,
    diff,
    exit_non_zero_on_fix,
    exit_zero,
    fix,
    fix_only,
    isolated,
    quiet,
    show_files,
    show_settings,
    silent,
    statistics,
    verbose,
    watch,
    write_baseline,

    fn given(comptime option: ConflictOption, options: *const Options) bool {
        const held = @field(options, @tagName(option));

        return switch (@TypeOf(held)) {
            bool => held,
            ?[]const u8 => held != null,
            else => comptime unreachable,
        };
    }

    fn name(comptime option: ConflictOption) []const u8 {
        comptime {
            var text: [@tagName(option).len]u8 = @tagName(option)[0..].*;

            std.mem.replaceScalar(u8, &text, '_', '-');

            const written = "--" ++ text;

            return written;
        }
    }
};

const ConflictSpec = struct {
    first: ConflictOption,
    second: ConflictOption,
};

const FlagEntry = struct {
    flag: Flag,
    modes: ModeSet,
};

const FlagSpec = struct {
    description: []const u8,
    flag: Flag,
    modes: ModeSet,
    name: []const u8,
    short: ?u8 = null,
};

const ValueEntry = struct {
    modes: ModeSet,
    value: Value,
};

const ValueSpec = struct {
    choices: ?[]const u8 = null,
    description: []const u8,
    modes: ModeSet,
    name: []const u8,
    placeholder: []const u8,
    value: Value,
};

const ThresholdEntry = struct {
    key: []const u8,
    modes: ModeSet,
};

const ThresholdSpec = struct {
    description: []const u8,
    key: []const u8,
    modes: ModeSet,
    name: []const u8,
};

const GlobalFlagSpec = struct {
    description: []const u8,
    name: []const u8,
    short: u8,
};

const ValueParts = struct {
    name: []const u8,
    value: []const u8,
};

const argument_count_max: u32 = 1 << 12;
const argument_bytes_max: u32 = 1 << 20;
pub const exit_error: u8 = 2;
pub const exit_failure: u8 = 1;
pub const exit_success: u8 = 0;
pub const exit_usage: u8 = 2;
pub const version = "0.1.0";

pub const arguments_capacity: Arguments.Capacity = .{
    .argfile_bytes_max = argument_bytes_max,
    .word_bytes_max = argument_bytes_max,
    .word_count_max = argument_count_max,
};

const modes_all: ModeSet = .initMany(std.enums.values(ModeTag));
const modes_config: ModeSet = .initOne(.config);
const modes_configured: ModeSet = .initMany(&.{ .clean, .config, .format, .lint, .server });
const modes_format: ModeSet = .initOne(.format);
const modes_lint: ModeSet = .initOne(.lint);
const modes_lint_clean: ModeSet = .initMany(&.{ .clean, .lint });
const modes_lint_config: ModeSet = .initMany(&.{ .config, .lint });
const modes_lint_format: ModeSet = .initMany(&.{ .format, .lint });
const modes_lint_format_config: ModeSet = .initMany(&.{ .config, .format, .lint });
const modes_lint_format_tokens: ModeSet = .initMany(&.{ .format, .lint, .tokens });
const modes_server: ModeSet = .initOne(.server);
const boolean_choices = "true false yes no 1 0";
const color_choices = "always auto never";
const format_choices = "azure concise full github gitlab grouped json json-lines junit " ++
    "pylint rdjson sarif";
const language_choices = "go javascript odin python rust typescript zig";
const selftest_choices = "allocate, deallocate, panic, or reallocate";
const target_version_choices = "py38 py39 py310 py311 py312 py313 py314 py315";

const global_flag_specifications = [_]GlobalFlagSpec{
    .{ .description = "Print usage information", .name = "--help", .short = 'h' },
    .{ .description = "Print the version", .name = "--version", .short = 'V' },
};

const command_specifications = [_]CommandSpec{
    .{
        .description = "Generate documentation artifacts",
        .listed = false,
        .name = "artifacts",
        .word = .artifacts,
    },
    .{ .description = "Check the given paths", .name = "check", .word = .check },
    .{ .description = "Remove the cache directories", .name = "clean", .word = .clean },
    .{
        .description = "Print shell completion scripts",
        .name = "completions",
        .word = .completions,
    },
    .{
        .description = "Print configuration options or settings",
        .name = "config",
        .word = .config,
    },
    .{ .description = "Format the given paths", .name = "format", .word = .format },
    .{ .description = "Check the given paths", .listed = false, .name = "lint", .word = .lint },
    .{ .description = "Explain a rule", .name = "rule", .word = .rule },
    .{ .description = "Run internal self-tests", .name = "selftest", .word = .selftest },
    .{ .description = "Speak LSP over stdio", .name = "server", .word = .server },
    .{ .description = "Print the token stream of a file", .name = "tokens", .word = .tokens },
    .{ .description = "Print the version", .name = "version", .word = .version },
};

const conflict_specifications = [_]ConflictSpec{
    .{ .first = .add_suppressions, .second = .diff },
    .{ .first = .add_suppressions, .second = .fix },
    .{ .first = .add_suppressions, .second = .fix_only },
    .{ .first = .add_suppressions, .second = .show_files },
    .{ .first = .add_suppressions, .second = .show_settings },
    .{ .first = .add_suppressions, .second = .statistics },
    .{ .first = .add_suppressions, .second = .watch },
    .{ .first = .add_suppressions, .second = .write_baseline },
    .{ .first = .config, .second = .isolated },
    .{ .first = .exit_zero, .second = .exit_non_zero_on_fix },
    .{ .first = .quiet, .second = .silent },
    .{ .first = .quiet, .second = .verbose },
    .{ .first = .show_files, .second = .show_settings },
    .{ .first = .show_files, .second = .statistics },
    .{ .first = .show_files, .second = .watch },
    .{ .first = .show_files, .second = .write_baseline },
    .{ .first = .show_settings, .second = .statistics },
    .{ .first = .show_settings, .second = .watch },
    .{ .first = .show_settings, .second = .write_baseline },
    .{ .first = .silent, .second = .verbose },
    .{ .first = .statistics, .second = .diff },
    .{ .first = .statistics, .second = .watch },
    .{ .first = .statistics, .second = .write_baseline },
    .{ .first = .write_baseline, .second = .diff },
    .{ .first = .write_baseline, .second = .fix_only },
    .{ .first = .write_baseline, .second = .watch },
};

const flag_specifications = [_]FlagSpec{
    .{
        .description = "Insert a directive for each finding in place",
        .flag = .add_suppressions,
        .modes = modes_lint,
        .name = "--add-suppressions",
    },
    .{
        .description = "Print every configuration option",
        .flag = .all,
        .modes = modes_config,
        .name = "--all",
    },
    .{
        .description = "Report files that would be reformatted",
        .flag = .check,
        .modes = modes_format,
        .name = "--check",
    },
    .{
        .description = "Print what a fix or format run would change",
        .flag = .diff,
        .modes = modes_lint_format,
        .name = "--diff",
    },
    .{
        .description = "Exit 1 when a fix was applied",
        .flag = .exit_non_zero_on_fix,
        .modes = modes_lint,
        .name = "--exit-non-zero-on-fix",
    },
    .{
        .description = "Exit 0 whatever was found",
        .flag = .exit_zero,
        .modes = modes_lint,
        .name = "--exit-zero",
    },
    .{
        .description = "Apply every safe fix and rewrite the files",
        .flag = .fix,
        .modes = modes_lint,
        .name = "--fix",
    },
    .{
        .description = "Apply fixes and print nothing about remaining findings",
        .flag = .fix_only,
        .modes = modes_lint,
        .name = "--fix-only",
    },
    .{
        .description = "Apply exclusions to paths named on the command line",
        .flag = .force_exclude,
        .modes = modes_lint_format_config,
        .name = "--force-exclude",
    },
    .{
        .description = "Discover no configuration file",
        .flag = .isolated,
        .modes = modes_configured,
        .name = "--isolated",
    },
    .{
        .description = "Lint generated files and minified JavaScript files",
        .flag = .lint_generated,
        .modes = modes_lint_config,
        .name = "--lint-generated",
    },
    .{
        .description = "Read and write no clean-file cache",
        .flag = .no_cache,
        .modes = modes_lint,
        .name = "--no-cache",
    },
    .{
        .description = "Turn on rules still in preview",
        .flag = .preview,
        .modes = modes_lint_config,
        .name = "--preview",
    },
    .{
        .description = "Hold back the fix summary",
        .flag = .quiet,
        .modes = modes_lint_format,
        .name = "--quiet",
        .short = 'q',
    },
    .{
        .description = "Print the files a run would check and exit",
        .flag = .show_files,
        .modes = modes_lint,
        .name = "--show-files",
    },
    .{
        .description = "List the fixes applied per file and rule",
        .flag = .show_fixes,
        .modes = modes_lint,
        .name = "--show-fixes",
    },
    .{
        .description = "Print the resolved settings and exit",
        .flag = .show_settings,
        .modes = modes_lint_config,
        .name = "--show-settings",
    },
    .{
        .description = "Suppress findings and file errors while keeping configuration warnings",
        .flag = .silent,
        .modes = modes_lint_format_tokens,
        .name = "--silent",
        .short = 's',
    },
    .{
        .description = "Print a count per rule rather than one line per finding",
        .flag = .statistics,
        .modes = modes_lint,
        .name = "--statistics",
    },
    .{
        .description = "Accepted from editors; the server always speaks over stdio",
        .flag = .stdio,
        .modes = modes_server,
        .name = "--stdio",
    },
    .{
        .description = "Print stage and rule timings after the run",
        .flag = .timings,
        .modes = modes_lint,
        .name = "--timings",
    },
    .{
        .description = "Apply unsafe fixes as well",
        .flag = .unsafe_fixes,
        .modes = modes_lint,
        .name = "--unsafe-fixes",
    },
    .{
        .description = "Print limits and the freeze report to standard error",
        .flag = .verbose,
        .modes = modes_all,
        .name = "--verbose",
        .short = 'v',
    },
    .{
        .description = "Re-check when a file changes",
        .flag = .watch,
        .modes = modes_lint,
        .name = "--watch",
    },
};

const value_specifications = [_]ValueSpec{
    .{
        .description = "Drop findings a baseline file already records",
        .modes = modes_lint,
        .name = "--baseline",
        .placeholder = "path",
        .value = .baseline,
    },
    .{
        .description = "Hold the cache under this directory",
        .modes = modes_lint_clean,
        .name = "--cache-dir",
        .placeholder = "path",
        .value = .cache_directory,
    },
    .{
        .choices = color_choices,
        .description = "Control terminal color output",
        .modes = modes_lint_format,
        .name = "--color",
        .placeholder = "when",
        .value = .color,
    },
    .{
        .description = "Read this configuration file rather than discovering one",
        .modes = modes_configured,
        .name = "--config",
        .placeholder = "path",
        .value = .config,
    },
    .{
        .description = "Skip paths a glob names",
        .modes = modes_lint_format_config,
        .name = "--exclude",
        .placeholder = "glob",
        .value = .exclude,
    },
    .{
        .description = "Skip paths a glob names beside configured exclusions",
        .modes = modes_lint_format_config,
        .name = "--extend-exclude",
        .placeholder = "glob",
        .value = .exclude,
    },
    .{
        .description = "Add rules a selector names to the fixable set",
        .modes = modes_lint_config,
        .name = "--extend-fixable",
        .placeholder = "selector",
        .value = .extend_fixable,
    },
    .{
        .description = "Check paths a glob names beside the include set",
        .modes = modes_lint_format_config,
        .name = "--extend-include",
        .placeholder = "glob",
        .value = .extend_include,
    },
    .{
        .description = "Extend per-file rule exemptions",
        .modes = modes_lint_config,
        .name = "--extend-per-file-ignores",
        .placeholder = "pattern",
        .value = .per_file_ignores,
    },
    .{
        .description = "Turn on rules a selector names beside the default set",
        .modes = modes_lint_config,
        .name = "--extend-select",
        .placeholder = "selector",
        .value = .extend_select,
    },
    .{
        .description = "Replace the fixable set with what a selector names",
        .modes = modes_lint_config,
        .name = "--fixable",
        .placeholder = "selector",
        .value = .fixable,
    },
    .{
        .choices = format_choices,
        .description = "Choose an output format",
        .modes = modes_lint,
        .name = "--format",
        .placeholder = "format",
        .value = .format,
    },
    .{
        .description = "Turn off rules a selector names",
        .modes = modes_lint_config,
        .name = "--ignore",
        .placeholder = "selector",
        .value = .ignore,
    },
    .{
        .description = "Check only paths a glob names",
        .modes = modes_lint_format_config,
        .name = "--include",
        .placeholder = "glob",
        .value = .include,
    },
    .{
        .choices = language_choices,
        .description = "The language standard input holds",
        .modes = modes_lint_format,
        .name = "--language",
        .placeholder = "language",
        .value = .language,
    },
    .{
        .description = "Write the report to a file",
        .modes = modes_lint_format_tokens,
        .name = "--output-file",
        .placeholder = "path",
        .value = .output_file,
    },
    .{
        .choices = format_choices,
        .description = "Choose an output format",
        .modes = modes_lint,
        .name = "--output-format",
        .placeholder = "format",
        .value = .format,
    },
    .{
        .description = "Rule exemptions per path glob",
        .modes = modes_lint_config,
        .name = "--per-file-ignores",
        .placeholder = "pattern",
        .value = .per_file_ignores,
    },
    .{
        .choices = boolean_choices,
        .description = "Honour .gitignore during the walk",
        .modes = modes_lint_format_config,
        .name = "--respect-gitignore",
        .placeholder = "bool",
        .value = .respect_gitignore,
    },
    .{
        .description = "Replace the default rule set with what a selector names",
        .modes = modes_lint_config,
        .name = "--select",
        .placeholder = "selector",
        .value = .select,
    },
    .{
        .description = "The path standard input stands for",
        .modes = modes_lint_format,
        .name = "--stdin-filename",
        .placeholder = "path",
        .value = .stdin_filename,
    },
    .{
        .choices = target_version_choices,
        .description = "The Python version to parse as",
        .modes = modes_lint_format_config,
        .name = "--target-version",
        .placeholder = "version",
        .value = .target_version,
    },
    .{
        .description = "Take rules a selector names out of the fixable set",
        .modes = modes_lint_config,
        .name = "--unfixable",
        .placeholder = "selector",
        .value = .unfixable,
    },
    .{
        .description = "Record findings to a baseline file and exit 0",
        .modes = modes_lint,
        .name = "--write-baseline",
        .placeholder = "path",
        .value = .write_baseline,
    },
};

const threshold_specifications = [_]ThresholdSpec{
    .{
        .description = "Minimum average assertions per function",
        .key = "assertions_per_function_min",
        .modes = modes_lint_config,
        .name = "--assertions-per-function-min",
    },
    .{
        .description = "Maximum statements between declaration and first use",
        .key = "declaration_distance_max",
        .modes = modes_lint_config,
        .name = "--declaration-distance-max",
    },
    .{
        .description = "Maximum branches in an else-if chain",
        .key = "else_if_chain_max",
        .modes = modes_lint_config,
        .name = "--else-if-chain-max",
    },
    .{
        .description = "Maximum lines per function",
        .key = "function_lines_max",
        .modes = modes_lint_config,
        .name = "--function-lines-max",
    },
    .{
        .description = "Maximum columns per line",
        .key = "line_length_max",
        .modes = modes_lint_format_config,
        .name = "--line-length-max",
    },
    .{
        .description = "Maximum block nesting depth",
        .key = "nesting_depth_max",
        .modes = modes_lint_config,
        .name = "--nesting-depth-max",
    },
    .{
        .description = "Maximum parameters per function",
        .key = "parameters_max",
        .modes = modes_lint_config,
        .name = "--parameters-max",
    },
};

const flags = flags_map_build();
const values = values_map_build();
const thresholds = thresholds_map_build();
const words = words_map_build();

pub const usage =
    \\usage:
    \\  tigerstyle-lsp check [options] [<path>...]
    \\  tigerstyle-lsp clean [--config <path>|--isolated] [<path>...]
    \\  tigerstyle-lsp completions <bash|fish|zsh>
    \\  tigerstyle-lsp config [--all|--show-settings|<key>]
    \\  tigerstyle-lsp format [--check|--diff] [<path>...]
    \\  tigerstyle-lsp rule [<code>]
    \\  tigerstyle-lsp server [--config <path>|--isolated] [--stdio]
    \\  tigerstyle-lsp tokens <path>
    \\  tigerstyle-lsp version
    \\  tigerstyle-lsp selftest <allocate|deallocate|panic|reallocate>
    \\
    \\output:
    \\      --format <f>          full (default), concise, grouped, json, json-lines, junit,
    \\                            github, gitlab, sarif, pylint, rdjson, or azure
    \\      --output-format <f>   The same option under the predecessor's name
    \\      --output-file <path>  Write the report to a file, with the colour stripped
    \\      --color <when>        always, never, or auto
    \\      --statistics          Print a count per rule rather than one line per finding
    \\      --timings             Print stage and rule timings after the run
    \\      --show-fixes          List the fixes applied per file and rule
    \\      --show-files          Print the files a run would check and exit
    \\      --show-settings       Print the resolved settings and exit
    \\  -v, --verbose             Print the limits and the freeze report to standard error
    \\  -q, --quiet               Hold back the fix summary
    \\  -s, --silent              Suppress findings and file errors; keep configuration warnings
    \\
    \\fixes:
    \\      --fix                 Apply every safe fix and rewrite the files
    \\      --unsafe-fixes        Apply the unsafe fixes too
    \\      --fix-only            Apply the fixes and print nothing about what is left
    \\      --diff                Print what a fix run would change, and change nothing
    \\      --add-suppressions    Insert a directive for each finding, in place
    \\      --fixable <s>         Replace the fixable set with what a selector names
    \\      --extend-fixable <s>  Add the rules a selector names to the fixable set
    \\      --unfixable <s>       Take the rules a selector names out of the fixable set
    \\
    \\selection:
    \\      --select <s>          Replace the default rule set with what a selector names
    \\      --extend-select <s>   Turn on the rules a selector names, beside the default set
    \\      --ignore <selector>   Turn off the rules a selector names
    \\      --preview             Turn on the rules still in preview
    \\      --per-file-ignores <pattern:RULES>
    \\                            Rule exemptions per path glob, rules separated by |
    \\
    \\configuration:
    \\      --config <path>       Read this configuration file rather than discovering one
    \\      --isolated            Discover no configuration file
    \\      --include <glob>      Check only the paths a glob names
    \\      --extend-include <glob>
    \\                            Check the paths a glob names beside the include set
    \\      --exclude <glob>      Skip the paths a glob names, beside the configured exclusions
    \\      --force-exclude       Apply the exclusions to the paths named on the command line
    \\      --lint-generated      Lint generated files and minified JavaScript files
    \\      --language <name>     The language standard input holds: go, javascript, odin,
    \\                            python, rust, typescript, or zig
    \\      --stdin-filename <p>  The path standard input stands for
    \\      --target-version <v>  The Python version to parse as: py38 through py315
    \\      --assertions-per-function-min <n>
    \\      --declaration-distance-max <n>
    \\      --else-if-chain-max <n>
    \\      --function-lines-max <n>
    \\      --line-length-max <n>
    \\      --nesting-depth-max <n>
    \\      --parameters-max <n>  The seven rule thresholds, as the config file spells them
    \\
    \\run:
    \\      --baseline <path>     Drop the findings a baseline file already records
    \\      --write-baseline <p>  Record the findings and exit 0
    \\      --watch               Re-check when a file changes
    \\      --stdio               Accepted from editors; the server always speaks over stdio
    \\      --exit-zero           Exit 0 whatever was found
    \\      --exit-non-zero-on-fix
    \\                            Exit 1 when a fix was applied
    \\  -h, --help                Print this message
    \\  -V, --version             Print the version
    \\
    \\      --respect-gitignore <bool>
    \\                            Honour .gitignore during the walk, overriding the config key
    \\
    \\cache:
    \\      --no-cache            Read and write no clean-file cache
    \\      --cache-dir <path>    Hold the cache under this directory rather than .tigerstyle_cache
    \\
    \\  @<path> expands to one argument per line from that file; expansion stops at --.
    \\
    \\  --extend-exclude and --extend-per-file-ignores are read as --exclude and
    \\  --per-file-ignores, which extend rather than replace.
    \\
    \\  Relative patterns given on the command line resolve from the working directory.
;

const completions_bash = completions_bash_build();
const completions_fish = completions_fish_build();
const completions_zsh = completions_zsh_build();

comptime {
    @setEvalBranchQuota(20_000);

    for (command_specifications) |specification| {
        assert(specification.name.len > 0);
        assert(std.mem.findScalar(u8, specification.description, '\'') == null);
    }

    for (conflict_specifications) |specification| {
        assert(specification.first != specification.second);
        assert(flags.has(specification.first.name()) or values.has(specification.first.name()));
        assert(flags.has(specification.second.name()) or values.has(specification.second.name()));
    }

    for (flag_specifications) |specification| {
        assert(std.mem.startsWith(u8, specification.name, "--"));
        assert(std.mem.findScalar(u8, specification.description, '\'') == null);
    }

    for (value_specifications) |specification| {
        assert(std.mem.startsWith(u8, specification.name, "--"));
        assert(std.mem.findScalar(u8, specification.description, '\'') == null);
    }

    for (threshold_specifications) |specification| {
        assert(std.mem.startsWith(u8, specification.name, "--"));
        assert(std.mem.findScalar(u8, specification.description, '\'') == null);
    }
}

fn flags_map_build() std.StaticStringMap(FlagEntry) {
    comptime {
        var count: u32 = 0;

        for (flag_specifications) |specification| {
            count += 1;

            if (specification.short != null) count += 1;
        }

        var entries: [count]struct { []const u8, FlagEntry } = undefined;
        var index: usize = 0;

        for (flag_specifications) |specification| {
            const entry: FlagEntry = .{ .flag = specification.flag, .modes = specification.modes };

            entries[index] = .{ specification.name, entry };
            index += 1;

            if (specification.short) |letter| {
                entries[index] = .{ &[_]u8{ '-', letter }, entry };
                index += 1;
            }
        }

        assert(index == count);

        return std.StaticStringMap(FlagEntry).initComptime(entries);
    }
}

fn values_map_build() std.StaticStringMap(ValueEntry) {
    comptime {
        var entries: [value_specifications.len]struct { []const u8, ValueEntry } = undefined;

        for (value_specifications, 0..) |specification, index| {
            entries[index] = .{
                specification.name,
                .{ .modes = specification.modes, .value = specification.value },
            };
        }

        return std.StaticStringMap(ValueEntry).initComptime(entries);
    }
}

fn thresholds_map_build() std.StaticStringMap(ThresholdEntry) {
    comptime {
        var entries: [threshold_specifications.len]struct {
            []const u8,
            ThresholdEntry,
        } = undefined;

        for (threshold_specifications, 0..) |specification, index| {
            entries[index] = .{
                specification.name,
                .{ .key = specification.key, .modes = specification.modes },
            };
        }

        return std.StaticStringMap(ThresholdEntry).initComptime(entries);
    }
}

fn words_map_build() std.StaticStringMap(Word) {
    comptime {
        var entries: [command_specifications.len]struct { []const u8, Word } = undefined;

        for (command_specifications, 0..) |specification, index| {
            entries[index] = .{ specification.name, specification.word };
        }

        return std.StaticStringMap(Word).initComptime(entries);
    }
}

fn command_list_comptime() []const u8 {
    comptime {
        var text: []const u8 = "";

        for (command_specifications) |specification| {
            if (!specification.listed) continue;
            if (text.len > 0) text = text ++ " ";

            text = text ++ specification.name;
        }

        assert(text.len > 0);

        return text;
    }
}

fn option_list_comptime() []const u8 {
    comptime {
        @setEvalBranchQuota(50_000);

        const total = global_flag_specifications.len + flag_specifications.len +
            value_specifications.len +
            threshold_specifications.len;

        var names: [total][]const u8 = undefined;
        var count: usize = 0;

        for (global_flag_specifications) |specification| {
            names[count] = specification.name;
            count += 1;
        }

        for (flag_specifications) |specification| {
            names[count] = specification.name;
            count += 1;
        }

        for (value_specifications) |specification| {
            names[count] = specification.name;
            count += 1;
        }

        for (threshold_specifications) |specification| {
            names[count] = specification.name;
            count += 1;
        }

        assert(count == total);

        for (0..count) |i| {
            for (i + 1..count) |j| {
                if (std.mem.lessThan(u8, names[j], names[i])) {
                    const held = names[i];

                    names[i] = names[j];
                    names[j] = held;
                }
            }
        }

        var text: []const u8 = "";

        for (names, 0..) |name, index| {
            if (index > 0) text = text ++ " ";

            text = text ++ name;
        }

        assert(text.len > 0);

        return text;
    }
}

fn completions_bash_build() []const u8 {
    comptime {
        @setEvalBranchQuota(50_000);

        return "_tigerstyle_lsp() {\n" ++
            "  local commands='" ++ command_list_comptime() ++ "'\n" ++
            "  local options='" ++ option_list_comptime() ++ "'\n" ++
            "\n" ++
            "  if [ \"$COMP_CWORD\" -eq 1 ]; then\n" ++
            "    COMPREPLY=($(compgen -W \"$commands\" -- \"${COMP_WORDS[1]}\"))\n" ++
            "    return\n" ++
            "  fi\n" ++
            "\n" ++
            "  COMPREPLY=($(compgen -W \"$options\" -- \"${COMP_WORDS[$COMP_CWORD]}\"))\n" ++
            "}\n" ++
            "\n" ++
            "complete -F _tigerstyle_lsp tigerstyle-lsp";
    }
}

fn completions_fish_build() []const u8 {
    comptime {
        @setEvalBranchQuota(50_000);

        var text: []const u8 = "complete -c tigerstyle-lsp -f\n";

        for (command_specifications) |specification| {
            if (!specification.listed) continue;

            text = text ++ "complete -c tigerstyle-lsp -n __fish_use_subcommand -a " ++
                specification.name ++ " -d '" ++ specification.description ++ "'\n";
        }

        for (global_flag_specifications) |specification| {
            text = text ++ "complete -c tigerstyle-lsp -s " ++ &[_]u8{specification.short} ++
                " -l " ++ specification.name[2..] ++ " -d '" ++ specification.description ++ "'\n";
        }

        for (flag_specifications) |specification| {
            const short_part = if (specification.short) |letter|
                " -s " ++ &[_]u8{letter}
            else
                "";

            text = text ++ "complete -c tigerstyle-lsp" ++ short_part ++
                " -l " ++ specification.name[2..] ++ " -d '" ++ specification.description ++ "'\n";
        }

        for (value_specifications) |specification| {
            const choice_part = if (specification.choices) |choices|
                " -a '" ++ choices ++ "'"
            else
                "";

            text = text ++ "complete -c tigerstyle-lsp -l " ++ specification.name[2..] ++
                " -r" ++ choice_part ++ " -d '" ++ specification.description ++ "'\n";
        }

        for (threshold_specifications) |specification| {
            text = text ++ "complete -c tigerstyle-lsp -l " ++ specification.name[2..] ++
                " -r -d '" ++ specification.description ++ "'\n";
        }

        assert(text.len > 0);

        return text[0 .. text.len - 1];
    }
}

fn completions_zsh_build() []const u8 {
    comptime {
        @setEvalBranchQuota(50_000);

        var text: []const u8 = "#compdef tigerstyle-lsp\n\n_tigerstyle_lsp() {\n" ++
            "  local -a commands\n  commands=(" ++ command_list_comptime() ++ ")\n\n" ++
            "  _arguments \\\n    '1:command:(${commands})'";

        for (global_flag_specifications) |specification| {
            text = text ++ " \\\n    '" ++ specification.name ++ "[" ++ specification.description ++
                "]'";

            text = text ++ " \\\n    '-" ++ &[_]u8{
                specification.short,
            } ++ "[" ++ specification.description ++ "]'";
        }

        for (flag_specifications) |specification| {
            text = text ++ " \\\n    '" ++ specification.name ++ "[" ++ specification.description ++
                "]'";

            if (specification.short) |letter| {
                text = text ++ " \\\n    '-" ++ &[_]u8{
                    letter,
                } ++ "[" ++ specification.description ++ "]'";
            }
        }

        for (value_specifications) |specification| {
            const argument_part = if (specification.choices) |choices|
                ":" ++ specification.placeholder ++ ":(" ++ choices ++ ")"
            else
                ":" ++ specification.placeholder ++ ":";

            text = text ++ " \\\n    '" ++ specification.name ++ "[" ++ specification.description ++
                "]" ++
                argument_part ++ "'";
        }

        for (threshold_specifications) |specification| {
            text = text ++ " \\\n    '" ++ specification.name ++ "[" ++ specification.description ++
                "]:limit:'";
        }

        text = text ++ " \\\n    '*:file:_files'\n}\n\n_tigerstyle_lsp \"$@\"";

        assert(text.len > 0);

        return text;
    }
}

pub fn parse(options: *Options, arguments: *Arguments) ?Exit {
    assert(options.paths.empty());
    assert(arguments.count() <= argument_count_max);

    if (mode_parse(options, arguments)) |exit| return exit;

    for (0..argument_count_max) |_| {
        const word = arguments.next() orelse break;

        const option = switch (word) {
            .positional => |text| {
                if (text.len == 0) return empty_refuse(options.mode);
                if (options.paths.full()) return .{ .message = "too many paths were supplied" };

                options.paths.push(text);

                continue;
            },
            .option => |option| option,
        };

        if (option_parse(options, arguments, option)) |exit| return exit;
    } else return .{ .message = "too many arguments were supplied" };

    if (conflicts_check(options)) |exit| return exit;

    return paths_check(options);
}

fn conflicts_check(options: *const Options) ?Exit {
    assert(options.paths.count() <= argument_count_max);
    assert(options.thresholds.count() <= argument_count_max);

    inline for (conflict_specifications) |specification| {
        const conflicting = specification.first.given(options) and
            specification.second.given(options);

        if (conflicting) {
            const message = comptime specification.first.name() ++ " cannot be used with " ++
                specification.second.name();

            return .{ .message = message };
        }
    }

    if (options.statistics) {
        if (statistics_format_conflict(options.format)) |message| {
            return .{ .message = message };
        }
    }

    return null;
}

fn empty_refuse(mode: Mode) Exit {
    const exit: Exit = switch (mode) {
        .artifacts => invalid_value(&.{
            .expected = "coverage, rules, schema, or settings",
            .name = "artifacts",
            .value = "",
        }),
        .clean, .format, .lint, .tokens => .{ .message = "path must not be empty" },
        .config => invalid_value(&.{
            .expected = "the name of an option",
            .name = "config",
            .value = "",
        }),
        .rule => invalid_value(&.{
            .expected = "the code or the name of a rule",
            .name = "rule",
            .value = "",
        }),
        .selftest => invalid_value(&.{
            .expected = selftest_choices,
            .name = "selftest",
            .value = "",
        }),
        .server => .{ .unexpected = "''" },
    };

    assert(exit.code() == exit_usage);

    return exit;
}

fn statistics_format_conflict(format: Format) ?[]const u8 {
    assert(@backingInt(format) <= @typeInfo(Format).@"enum".field_names.len);

    const conflict: ?[]const u8 = switch (format) {
        .concise, .full, .grouped, .json => null,
        .azure => "--statistics is not supported with --format azure",
        .github => "--statistics is not supported with --format github",
        .gitlab => "--statistics is not supported with --format gitlab",
        .json_lines => "--statistics is not supported with --format json-lines",
        .junit => "--statistics is not supported with --format junit",
        .pylint => "--statistics is not supported with --format pylint",
        .rdjson => "--statistics is not supported with --format rdjson",
        .sarif => "--statistics is not supported with --format sarif",
    };

    if (conflict) |message| assert(message.len > 0);

    return conflict;
}

fn option_parse(
    options: *Options,
    arguments: *Arguments,
    option: Arguments.Word.Option,
) ?Exit {
    assert(option.name.len > 0);

    if (exit_of_name(option.name)) |exit| return exit;

    const mode_tag = std.meta.activeTag(options.mode);

    if (flags.get(option.name)) |entry| {
        if (!entry.modes.contains(mode_tag)) return .{ .unexpected = option.name };
        if (option.value != null) return .{ .unexpected = option.name };

        flag_set(options, entry.flag);

        return null;
    }

    if (values.get(option.name)) |entry| {
        if (!entry.modes.contains(mode_tag)) return .{ .unexpected = option.name };

        const value = arguments.value(option.name, option.value) catch |err| switch (err) {
            error.ValueMissing => return .{ .missing = option.name },
        };

        return value_set(options, entry.value, &.{ .name = option.name, .value = value });
    }

    if (thresholds.get(option.name)) |entry| {
        if (!entry.modes.contains(mode_tag)) return .{ .unexpected = option.name };

        const value = arguments.value(option.name, option.value) catch |err| switch (err) {
            error.ValueMissing => return .{ .missing = option.name },
        };

        return threshold_set(options, entry.key, &.{ .name = option.name, .value = value });
    }

    return .{ .unexpected = option.name };
}

fn mode_parse(options: *Options, arguments: *Arguments) ?Exit {
    const first = arguments.next() orelse return .usage;

    const text = switch (first) {
        .positional => |positional| positional,
        .option => |option| return exit_of_name(option.name) orelse .{ .unexpected = option.name },
    };

    const word = words.get(text) orelse return .{ .unexpected = text };

    const mode: Mode = switch (word) {
        .artifacts => .artifacts,
        .check, .lint => .lint,
        .clean => .clean,
        .completions => return completions_of(arguments),
        .config => .config,
        .format => .format,
        .rule => .rule,
        .selftest => .{ .selftest = .allocate },
        .server => .server,
        .tokens => .tokens,
        .version => return version_parse(arguments),
    };

    options.defaults_set(&.{ .mode = mode, .subject = null });

    assert(options.paths.empty());

    return null;
}

fn version_parse(arguments: *Arguments) Exit {
    assert(arguments.consumed_count() > 0);

    const trailing = arguments.next() orelse return .version;

    return switch (trailing) {
        .positional => |text| .{ .unexpected = text },
        .option => |option| exit_of_name(option.name) orelse .{ .unexpected = option.name },
    };
}

fn completions_of(arguments: *Arguments) Exit {
    assert(arguments.consumed_count() > 0);

    const name = switch (positional_next(arguments)) {
        .absent => return .{ .missing = "completions" },
        .option => |option| return exit_of_name(option) orelse .{ .unexpected = option },
        .text => |text| text,
    };

    const script: []const u8 = if (std.mem.eql(u8, name, "bash"))
        completions_bash
    else if (std.mem.eql(u8, name, "fish"))
        completions_fish
    else if (std.mem.eql(u8, name, "zsh"))
        completions_zsh
    else
        return .{ .invalid = .{
            .expected = "bash, fish, or zsh",
            .name = "completions",
            .value = name,
        } };

    if (arguments.next()) |trailing| {
        return switch (trailing) {
            .positional => |text| .{ .unexpected = text },
            .option => |option| exit_of_name(option.name) orelse .{ .unexpected = option.name },
        };
    }

    return .{ .completions = script };
}

fn positional_next(arguments: *Arguments) Next {
    const word = arguments.next() orelse return .absent;

    const next: Next = switch (word) {
        .positional => |text| .{ .text = text },
        .option => |option| .{ .option = option.name },
    };

    assert(arguments.consumed_count() > 0);

    return next;
}

fn exit_of_name(name: []const u8) ?Exit {
    assert(name.len > 0);
    if (std.mem.eql(u8, name, "-h")) return .help;
    if (std.mem.eql(u8, name, "--help")) return .help;
    if (std.mem.eql(u8, name, "-V")) return .version;
    if (std.mem.eql(u8, name, "--version")) return .version;
    return null;
}

fn flag_set(options: *Options, flag: Flag) void {
    switch (flag) {
        inline else => |tag| {
            comptime assert(@FieldType(Options, @tagName(tag)) == bool);

            @field(options, @tagName(tag)) = true;
        },
    }
}

fn invalid_value(
    options: *const struct { expected: []const u8, name: []const u8, value: []const u8 },
) Exit {
    assert(options.name.len > 0);
    assert(options.expected.len > 0);

    return .{
        .invalid = .{ .expected = options.expected, .name = options.name, .value = options.value },
    };
}

fn value_set(options: *Options, chosen: Value, parts: *const ValueParts) ?Exit {
    assert(parts.name.len > 0);
    assert(parts.value.len <= std.math.maxInt(u32));

    switch (chosen) {
        .baseline => options.baseline = parts.value,
        .cache_directory => options.cache_directory = parts.value,
        .color => return color_set(options, parts),
        .config => return config_set(options, parts),
        .exclude => return list_push(&options.excludes, parts.value),
        .extend_fixable => return list_split(&options.extend_fixable, parts.value),
        .extend_include => return list_push(&options.extend_includes, parts.value),
        .extend_select => return list_split(&options.extend_select, parts.value),
        .fixable => return list_split(&options.fixable, parts.value),
        .format => return format_set(options, parts),
        .ignore => return list_split(&options.ignore, parts.value),
        .include => return list_push(&options.includes, parts.value),
        .language => return language_set(options, parts),
        .output_file => return output_file_set(options, parts),
        .per_file_ignores => return per_file_ignores_set(options, parts),
        .respect_gitignore => return respect_gitignore_set(options, parts),
        .select => return list_split(&options.select, parts.value),
        .stdin_filename => options.stdin_filename = parts.value,
        .target_version => return target_version_set(options, parts),
        .unfixable => return list_split(&options.unfixable, parts.value),
        .write_baseline => options.write_baseline = parts.value,
    }

    return null;
}

fn color_set(options: *Options, parts: *const ValueParts) ?Exit {
    assert(parts.name.len > 0);
    assert(parts.value.len <= std.math.maxInt(u32));

    if (scylla.Terminal.Color.of(parts.value) == null) {
        return invalid_value(&.{
            .expected = "always, never, or auto",
            .name = parts.name,
            .value = parts.value,
        });
    }

    options.color = parts.value;

    return null;
}

fn config_set(options: *Options, parts: *const ValueParts) ?Exit {
    assert(parts.name.len > 0);
    assert(parts.value.len <= std.math.maxInt(u32));

    if (parts.value.len == 0) return invalid_value(&.{
        .expected = "a non-empty path",
        .name = parts.name,
        .value = parts.value,
    });

    options.config = parts.value;

    return null;
}

fn format_set(options: *Options, parts: *const ValueParts) ?Exit {
    assert(parts.name.len > 0);
    assert(parts.value.len <= std.math.maxInt(u32));

    options.format = Format.of(parts.value) orelse {
        return invalid_value(&.{
            .expected = "a valid output format",
            .name = parts.name,
            .value = parts.value,
        });
    };

    return null;
}

fn language_set(options: *Options, parts: *const ValueParts) ?Exit {
    assert(parts.name.len > 0);
    assert(parts.value.len <= std.math.maxInt(u32));

    if (languages.of_name(parts.value) == null) {
        return invalid_value(&.{
            .expected = "go, javascript, odin, python, rust, typescript, or zig",
            .name = parts.name,
            .value = parts.value,
        });
    }

    options.language = parts.value;

    return null;
}

fn output_file_set(options: *Options, parts: *const ValueParts) ?Exit {
    assert(parts.name.len > 0);
    assert(parts.value.len <= std.math.maxInt(u32));

    if (parts.value.len == 0) return invalid_value(&.{
        .expected = "a non-empty path",
        .name = parts.name,
        .value = parts.value,
    });

    options.output_file = parts.value;

    return null;
}

fn per_file_ignores_set(options: *Options, parts: *const ValueParts) ?Exit {
    assert(parts.name.len > 0);
    assert(parts.value.len <= std.math.maxInt(u32));

    if (std.mem.findScalarLast(u8, parts.value, ':') == null) {
        return invalid_value(&.{
            .expected = "<pattern>:<rules>",
            .name = parts.name,
            .value = parts.value,
        });
    }

    return list_push(&options.per_file_ignores, parts.value);
}

fn respect_gitignore_set(options: *Options, parts: *const ValueParts) ?Exit {
    assert(parts.name.len > 0);
    assert(parts.value.len <= std.math.maxInt(u32));

    options.respect_gitignore = Arguments.boolean_of(parts.value) orelse {
        return invalid_value(&.{
            .expected = "true, false, yes, no, 1, or 0",
            .name = parts.name,
            .value = parts.value,
        });
    };

    return null;
}

fn target_version_set(options: *Options, parts: *const ValueParts) ?Exit {
    assert(parts.name.len > 0);
    assert(parts.value.len <= std.math.maxInt(u32));

    if (Draft.target_version_parse(parts.value) == null) {
        return invalid_value(&.{
            .expected = "py38 through py315",
            .name = parts.name,
            .value = parts.value,
        });
    }

    options.target_version = parts.value;

    return null;
}

fn threshold_set(
    options: *Options,
    key: []const u8,
    parts: *const struct { name: []const u8, value: []const u8 },
) ?Exit {
    assert(parts.name.len > 0);
    assert(key.len > 0);

    const limit = Options.positive_decimal_parse(parts.value) orelse {
        return invalid_value(&.{
            .expected = "a positive integer",
            .name = parts.name,
            .value = parts.value,
        });
    };

    assert(limit > 0);

    if (options.thresholds.full()) return .{ .message = "too many threshold flags were supplied" };

    options.thresholds.push(.{ .key = key, .value = parts.value });

    return null;
}

fn list_push(list: *List, value: []const u8) ?Exit {
    assert(value.len <= std.math.maxInt(u32));

    if (list.full()) return .{ .message = "too many values were supplied" };

    list.push(value);

    assert(list.count() > 0);

    return null;
}

fn list_split(list: *List, value: []const u8) ?Exit {
    assert(value.len <= std.math.maxInt(u32));

    const list_count_before = list.count();

    Arguments.split_into(list, value) catch |err| switch (err) {
        error.ArgfileExhausted,
        error.CommandLineExhausted,
        error.TargetExhausted,
        error.TextExhausted,
        error.WordsExhausted,
        => return .{ .message = "too many values were supplied" },
    };

    assert(list.count() >= list_count_before);

    return null;
}

fn path_default_of(options: *const Options) []const u8 {
    if (options.stdin_filename != null) return "-";
    return ".";
}

fn paths_check(options: *Options) ?Exit {
    switch (options.mode) {
        .artifacts => return subject_check(
            options,
            true,
            "artifacts takes coverage, rules, schema, or settings",
        ),
        .clean => {},
        .config => {
            const shows = options.all or options.show_settings;

            if (shows) {
                if (!options.paths.empty()) return .{ .unexpected = options.paths.get(0) };
            } else {
                if (options.paths.count() > 1) return .{ .unexpected = options.paths.get(1) };
            }
        },
        .format, .lint => {
            if (options.paths.empty()) options.paths.push(path_default_of(options));

            if (options.watch) {
                if (reads_standard_input(options)) {
                    return .{ .message = "--watch cannot be used with standard input" };
                }
            }
        },
        .rule => return subject_check(options, false, "rule"),
        .selftest => return selftest_check(options),
        .server => {
            if (!options.paths.empty()) return .{ .unexpected = options.paths.get(0) };
        },
        .tokens => {
            if (options.paths.empty()) return .{ .message = "tokens requires a file path" };
            if (options.paths.count() > 1) return .{ .unexpected = options.paths.get(1) };
        },
    }

    if (options.mode == .lint) assert(!options.paths.empty());

    return null;
}

fn reads_standard_input(options: *const Options) bool {
    assert(!options.paths.empty());

    for (options.paths.const_slice()) |path| {
        if (std.mem.eql(u8, path, "-")) return true;
    }

    return false;
}

fn subject_check(options: *Options, required: bool, missing_message: []const u8) ?Exit {
    assert(options.mode == .artifacts or options.mode == .rule);
    assert(missing_message.len > 0);

    if (options.paths.empty()) {
        if (required) return .{ .message = missing_message };
        return null;
    }

    if (options.paths.count() > 1) return .{ .unexpected = options.paths.get(1) };

    options.subject = options.paths.get(0);
    options.paths.clear();

    assert(options.subject != null);

    return null;
}

fn selftest_check(options: *Options) ?Exit {
    assert(options.mode == .selftest);

    if (options.paths.empty()) return .{ .missing = "selftest" };
    if (options.paths.count() > 1) return .{ .unexpected = options.paths.get(1) };

    const name = options.paths.get(0);

    const case = std.meta.stringToEnum(SelftestCase, name) orelse {
        return invalid_value(&.{ .expected = selftest_choices, .name = "selftest", .value = name });
    };

    options.mode = .{ .selftest = case };
    options.paths.clear();

    assert(options.paths.empty());

    return null;
}

fn baseline_named(name: []const u8) bool {
    assert(name.len > 0);

    return std.mem.eql(u8, name, "--write-baseline");
}

fn parsed(
    expected: *const struct { exit: ?Exit },
    given: []const []const u8,
) !struct { Arguments, Options } {
    assert(given.len > 0);

    const gpa = std.testing.allocator;
    var arguments: Arguments = try .init(gpa, arguments_capacity);
    errdefer arguments.deinit(gpa);

    try arguments.load_words(std.testing.io, given);

    var options: Options = try .init(gpa);
    errdefer options.deinit(gpa);

    const exit = parse(&options, &arguments);

    try std.testing.expectEqualDeep(expected.exit, exit);

    return .{ arguments, options };
}

test "the level arguments parse into a lint run over one path" {
    const gpa = std.testing.allocator;

    var arguments, var options = try parsed(&.{ .exit = null }, &.{
        "check",
        "--isolated",
        "--no-cache",
        "--exit-zero",
        "--color",
        "never",
        "--format",
        "json",
        "--select",
        "ALL",
        "--preview",
        "a.rs",
    });

    defer arguments.deinit(gpa);
    defer options.deinit(gpa);

    try std.testing.expectEqual(Mode.lint, options.mode);
    try std.testing.expect(options.isolated);
    try std.testing.expect(options.no_cache);
    try std.testing.expect(options.exit_zero);
    try std.testing.expect(options.preview);
    try std.testing.expectEqual(Format.json, options.format);
    try std.testing.expectEqualStrings("never", options.color.?);
    try std.testing.expectEqualStrings("ALL", options.select.get(0));
    try std.testing.expectEqualStrings("a.rs", options.paths.get(0));
}

test "a flag given a value is an unexpected argument" {
    const gpa = std.testing.allocator;

    var arguments, var options = try parsed(
        &.{ .exit = .{ .unexpected = "--fix" } },
        &.{ "check", "--fix=yes" },
    );

    defer arguments.deinit(gpa);
    defer options.deinit(gpa);
}

test "tokens takes exactly one path" {
    const gpa = std.testing.allocator;

    var arguments, var options = try parsed(
        &.{ .exit = .{ .unexpected = "b.rs" } },
        &.{ "tokens", "a.rs", "b.rs" },
    );

    defer arguments.deinit(gpa);
    defer options.deinit(gpa);
}

test "a lint run with no path checks the working directory" {
    const gpa = std.testing.allocator;

    var arguments, var options = try parsed(
        &.{ .exit = null },
        &.{ "check", "--select", "TS001, ,TS002" },
    );

    defer arguments.deinit(gpa);
    defer options.deinit(gpa);

    try std.testing.expectEqualStrings(".", options.paths.get(0));
    try std.testing.expectEqual(@as(u32, 2), options.select.count());
    try std.testing.expectEqualStrings("TS002", options.select.get(1));
}

test "a threshold flag is kept under its config key" {
    const gpa = std.testing.allocator;

    var arguments, var options = try parsed(
        &.{ .exit = null },
        &.{ "check", "--parameters-max", "9" },
    );

    defer arguments.deinit(gpa);
    defer options.deinit(gpa);

    try std.testing.expectEqualStrings("parameters_max", options.thresholds.get(0).key);
    try std.testing.expectEqualStrings("9", options.thresholds.get(0).value);
}

test "an empty path is a usage error, not a path to resolve" {
    const gpa = std.testing.allocator;

    var arguments, var options = try parsed(
        &.{ .exit = .{ .message = "path must not be empty" } },
        &.{ "check", "" },
    );

    defer arguments.deinit(gpa);
    defer options.deinit(gpa);
}

test "an empty argument is refused in the words of the command that reads it" {
    const gpa = std.testing.allocator;
    const path_refused: Exit = .{ .message = "path must not be empty" };

    const cases = [_]struct {
        argv: []const []const u8,
        expected: Exit,
    }{
        .{
            .argv = &.{ "artifacts", "" },
            .expected = .{ .invalid = .{
                .expected = "coverage, rules, schema, or settings",
                .name = "artifacts",
                .value = "",
            } },
        },
        .{ .argv = &.{ "clean", "" }, .expected = path_refused },
        .{
            .argv = &.{ "config", "" },
            .expected = .{ .invalid = .{
                .expected = "the name of an option",
                .name = "config",
                .value = "",
            } },
        },
        .{ .argv = &.{ "format", "" }, .expected = path_refused },
        .{
            .argv = &.{ "rule", "" },
            .expected = .{ .invalid = .{
                .expected = "the code or the name of a rule",
                .name = "rule",
                .value = "",
            } },
        },
        .{
            .argv = &.{ "selftest", "" },
            .expected = .{ .invalid = .{
                .expected = "allocate, deallocate, panic, or reallocate",
                .name = "selftest",
                .value = "",
            } },
        },
        .{ .argv = &.{ "server", "" }, .expected = .{ .unexpected = "''" } },
        .{ .argv = &.{ "tokens", "" }, .expected = path_refused },
    };

    for (cases) |case| {
        var arguments, var options = try parsed(&.{ .exit = case.expected }, case.argv);
        defer arguments.deinit(gpa);
        defer options.deinit(gpa);
    }
}

test "an empty output file is a usage error, not a file to create" {
    const gpa = std.testing.allocator;

    var arguments, var options = try parsed(
        &.{ .exit = .{ .invalid = .{
            .expected = "a non-empty path",
            .name = "--output-file",
            .value = "",
        } } },
        &.{ "check", "--output-file", "" },
    );

    defer arguments.deinit(gpa);
    defer options.deinit(gpa);
}

test "an unknown option is refused as unexpected" {
    const gpa = std.testing.allocator;

    var arguments, var options = try parsed(
        &.{ .exit = .{ .unexpected = "--bogus" } },
        &.{ "check", "--bogus", "x" },
    );

    defer arguments.deinit(gpa);
    defer options.deinit(gpa);
}

test "invalid color, language, format, threshold, and missing values name the flag" {
    const gpa = std.testing.allocator;

    const cases = [_]struct {
        argv: []const []const u8,
        expected: Exit,
    }{
        .{
            .argv = &.{ "check", "--color", "bogus", "a.rs" },
            .expected = .{ .invalid = .{
                .expected = "always, never, or auto",
                .name = "--color",
                .value = "bogus",
            } },
        },
        .{
            .argv = &.{ "check", "--color", "ALWAYS", "a.rs" },
            .expected = .{ .invalid = .{
                .expected = "always, never, or auto",
                .name = "--color",
                .value = "ALWAYS",
            } },
        },
        .{
            .argv = &.{ "check", "--language", "bogus", "-" },
            .expected = .{ .invalid = .{
                .expected = "go, javascript, odin, python, rust, typescript, or zig",
                .name = "--language",
                .value = "bogus",
            } },
        },
        .{
            .argv = &.{ "check", "--select" },
            .expected = .{ .missing = "--select" },
        },
        .{
            .argv = &.{ "check", "--format", "bogus", "a.rs" },
            .expected = .{ .invalid = .{
                .expected = "a valid output format",
                .name = "--format",
                .value = "bogus",
            } },
        },
        .{
            .argv = &.{ "check", "--line-length-max", "abc", "a.rs" },
            .expected = .{ .invalid = .{
                .expected = "a positive integer",
                .name = "--line-length-max",
                .value = "abc",
            } },
        },
        .{
            .argv = &.{ "check", "--line-length-max", "0", "a.rs" },
            .expected = .{ .invalid = .{
                .expected = "a positive integer",
                .name = "--line-length-max",
                .value = "0",
            } },
        },
        .{
            .argv = &.{ "check", "--line-length-max", "1_0", "a.rs" },
            .expected = .{ .invalid = .{
                .expected = "a positive integer",
                .name = "--line-length-max",
                .value = "1_0",
            } },
        },
        .{
            .argv = &.{ "check", "--line-length-max", "1__0", "a.rs" },
            .expected = .{ .invalid = .{
                .expected = "a positive integer",
                .name = "--line-length-max",
                .value = "1__0",
            } },
        },
        .{
            .argv = &.{ "check", "--parameters-max", "1_2", "a.rs" },
            .expected = .{ .invalid = .{
                .expected = "a positive integer",
                .name = "--parameters-max",
                .value = "1_2",
            } },
        },
        .{
            .argv = &.{ "check", "--line-length-max", "+10", "a.rs" },
            .expected = .{ .invalid = .{
                .expected = "a positive integer",
                .name = "--line-length-max",
                .value = "+10",
            } },
        },
        .{
            .argv = &.{ "check", "--respect-gitignore", "maybe", "a.rs" },
            .expected = .{ .invalid = .{
                .expected = "true, false, yes, no, 1, or 0",
                .name = "--respect-gitignore",
                .value = "maybe",
            } },
        },
        .{
            .argv = &.{ "check", "--per-file-ignores", "nocolon", "a.rs" },
            .expected = .{ .invalid = .{
                .expected = "<pattern>:<rules>",
                .name = "--per-file-ignores",
                .value = "nocolon",
            } },
        },
    };

    for (cases) |case| {
        var arguments, var options = try parsed(&.{ .exit = case.expected }, case.argv);
        defer arguments.deinit(gpa);
        defer options.deinit(gpa);
    }
}

test "every subcommand refuses unsupported flags and extra positionals" {
    const gpa = std.testing.allocator;

    const cases = [_]struct {
        argv: []const []const u8,
        unexpected: []const u8,
    }{
        .{ .argv = &.{ "format", "--fix", "b.rs" }, .unexpected = "--fix" },
        .{
            .argv = &.{ "format", "--select", "TS001", "--check", "b.rs" },
            .unexpected = "--select",
        },
        .{
            .argv = &.{ "format", "--format", "json", "--check", "b.rs" },
            .unexpected = "--format",
        },
        .{ .argv = &.{ "check", "--check", "b.rs" }, .unexpected = "--check" },
        .{ .argv = &.{ "check", "--all", "b.rs" }, .unexpected = "--all" },
        .{ .argv = &.{ "rule", "TS001", "--format", "json" }, .unexpected = "--format" },
        .{ .argv = &.{ "clean", "--fix" }, .unexpected = "--fix" },
        .{ .argv = &.{ "tokens", "--fix", "b.rs" }, .unexpected = "--fix" },
        .{
            .argv = &.{ "tokens", "--stdin-filename", "a.py", "-" },
            .unexpected = "--stdin-filename",
        },
        .{ .argv = &.{ "config", "--fix" }, .unexpected = "--fix" },
        .{ .argv = &.{ "version", "--fix" }, .unexpected = "--fix" },
        .{ .argv = &.{ "server", "--fix" }, .unexpected = "--fix" },
        .{ .argv = &.{ "rule", "TS015", "TS001" }, .unexpected = "TS001" },
        .{ .argv = &.{ "config", "line_length_max", "select" }, .unexpected = "select" },
        .{ .argv = &.{ "artifacts", "schema", "extra" }, .unexpected = "extra" },
        .{ .argv = &.{ "version", "extra" }, .unexpected = "extra" },
        .{ .argv = &.{ "completions", "bash", "extra" }, .unexpected = "extra" },
    };

    for (cases) |case| {
        var arguments, var options = try parsed(
            &.{ .exit = .{ .unexpected = case.unexpected } },
            case.argv,
        );

        defer arguments.deinit(gpa);
        defer options.deinit(gpa);
    }
}

test "each subcommand accepts the options it reads" {
    const gpa = std.testing.allocator;

    const accepted = [_][]const []const u8{
        &.{ "clean", "--config", "tigerstyle.toml" },
        &.{ "clean", "--isolated" },
        &.{ "server", "--isolated" },
        &.{ "server", "--config", "tigerstyle.toml" },
        &.{ "server", "--stdio" },
        &.{ "server", "--stdio", "--config", "tigerstyle.toml" },
        &.{ "server", "--isolated", "--stdio" },
        &.{ "format", "--line-length-max", "80", "b.rs" },
        &.{ "config", "--exclude", "a", "--extend-include", "b", "--include", "c" },
        &.{ "config", "--force-exclude", "--lint-generated", "--respect-gitignore", "true" },
        &.{ "config", "--select", "TS001", "--ignore", "TS002", "--extend-select", "TS003" },
        &.{ "config", "--fixable", "TS001", "--unfixable", "TS002" },
        &.{ "config", "--per-file-ignores", "a:TS001", "--parameters-max", "3" },
        &.{ "check", "--line-length-max", "80", "--parameters-max", "3", "b.rs" },
    };

    for (accepted) |argv| {
        var arguments, var options = try parsed(&.{ .exit = null }, argv);
        defer arguments.deinit(gpa);
        defer options.deinit(gpa);
    }

    const refused = [_]struct { argv: []const []const u8, unexpected: []const u8 }{
        .{
            .argv = &.{ "format", "--parameters-max", "3", "b.rs" },
            .unexpected = "--parameters-max",
        },
        .{
            .argv = &.{ "server", "--line-length-max", "80" },
            .unexpected = "--line-length-max",
        },
        .{ .argv = &.{ "check", "--stdio", "b.rs" }, .unexpected = "--stdio" },
        .{ .argv = &.{ "server", "--exclude", "a" }, .unexpected = "--exclude" },
        .{ .argv = &.{ "tokens", "--isolated", "b.rs" }, .unexpected = "--isolated" },
    };

    for (refused) |case| {
        var arguments, var options = try parsed(
            &.{ .exit = .{ .unexpected = case.unexpected } },
            case.argv,
        );

        defer arguments.deinit(gpa);
        defer options.deinit(gpa);
    }
}

test "shell completions cover every command and every option from the parse tables" {
    const scripts = [_][]const u8{ completions_bash, completions_fish, completions_zsh };

    for (command_specifications) |specification| {
        if (!specification.listed) continue;

        for (scripts) |script| {
            try std.testing.expect(std.mem.find(u8, script, specification.name) != null);
        }

        try std.testing.expect(std.mem.find(u8, usage, specification.name) != null);
    }

    for (global_flag_specifications) |specification| {
        try std.testing.expect(std.mem.find(u8, completions_bash, specification.name) != null);
        try std.testing.expect(std.mem.find(u8, completions_fish, specification.name[2..]) != null);
        try std.testing.expect(std.mem.find(u8, completions_zsh, specification.name) != null);
    }

    for (flag_specifications) |specification| {
        try std.testing.expect(std.mem.find(u8, completions_bash, specification.name) != null);
        try std.testing.expect(std.mem.find(u8, completions_fish, specification.name[2..]) != null);
        try std.testing.expect(std.mem.find(u8, completions_zsh, specification.name) != null);
    }

    for (value_specifications) |specification| {
        try std.testing.expect(std.mem.find(u8, completions_bash, specification.name) != null);
        try std.testing.expect(std.mem.find(u8, completions_fish, specification.name[2..]) != null);
        try std.testing.expect(std.mem.find(u8, completions_zsh, specification.name) != null);
    }

    for (threshold_specifications) |specification| {
        try std.testing.expect(std.mem.find(u8, completions_bash, specification.name) != null);
        try std.testing.expect(std.mem.find(u8, completions_fish, specification.name[2..]) != null);
        try std.testing.expect(std.mem.find(u8, completions_zsh, specification.name) != null);
    }
}

test "color auto resolves against the passed output target stream" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var options: Options = try .init(gpa);
    defer options.deinit(gpa);

    var empty_map: std.process.Environ.Map = .init(gpa);
    defer empty_map.deinit();

    var forced_map: std.process.Environ.Map = .init(gpa);
    defer forced_map.deinit();

    try forced_map.put("FORCE_COLOR", "1");

    var temporary = std.testing.tmpDir(.{ .iterate = false });
    defer temporary.cleanup();

    const regular = try temporary.dir.createFile(io, "report.txt", .{ .truncate = true });
    defer regular.close(io);

    const file_target: scylla.Terminal.Target = .{ .file = .{ .handle = regular, .io = io } };
    const stderr_target: scylla.Terminal.Target = .{ .stderr = io };
    const stdout_target: scylla.Terminal.Target = .{ .stdout = io };
    const stderr_tty = try std.Io.File.stderr().isTty(io);
    const stdout_tty = try std.Io.File.stdout().isTty(io);

    try std.testing.expect(!options.colored(&file_target, &empty_map));
    try std.testing.expect(options.colored(&file_target, &forced_map));
    try std.testing.expectEqual(stderr_tty, options.colored(&stderr_target, &empty_map));
    try std.testing.expectEqual(stdout_tty, options.colored(&stdout_target, &empty_map));

    options.output_file = "report.txt";
    try std.testing.expect(!options.colored(&file_target, &forced_map));
    options.output_file = null;

    options.format = .json;
    try std.testing.expect(!options.colored(&file_target, &forced_map));
    options.format = .full;

    if (comptime @import("builtin").os.tag == .linux) {
        const linux = std.os.linux;
        const ptmx_rc = linux.open("/dev/ptmx", .{ .ACCMODE = .RDWR, .NOCTTY = true }, 0);

        if (linux.errno(ptmx_rc) == .SUCCESS) {
            const ptmx: std.posix.fd_t = @intCast(ptmx_rc);
            defer _ = linux.close(ptmx);

            var unlock: i32 = 0;
            const tiocsptlck: u32 = 0x4004_5431;
            const tiocgptpeer: u32 = 0x5441;

            if (linux.errno(linux.ioctl(ptmx, tiocsptlck, @intFromPtr(&unlock))) == .SUCCESS) {
                const open_flags: u32 = @bitCast(linux.O{ .ACCMODE = .RDWR, .NOCTTY = true });
                const peer_rc = linux.ioctl(ptmx, tiocgptpeer, open_flags);

                if (linux.errno(peer_rc) == .SUCCESS) {
                    const slave: std.Io.File = .{ .handle = @intCast(peer_rc), .flags = .{
                        .nonblocking = false,
                    } };

                    defer slave.close(io);

                    const tty_target: scylla.Terminal.Target = .{
                        .file = .{ .handle = slave, .io = io },
                    };

                    try std.testing.expect(options.colored(&tty_target, &empty_map));
                    try std.testing.expect(!options.colored(&file_target, &empty_map));
                }
            }
        }
    }
}

test "conflicting flags and unsupported statistics formats are refused" {
    const gpa = std.testing.allocator;

    const cases = [_]struct {
        argv: []const []const u8,
        expected: Exit,
    }{
        .{
            .argv = &.{ "check", "--isolated", "--config", "a.toml", "a.py" },
            .expected = .{ .message = "--config cannot be used with --isolated" },
        },
        .{
            .argv = &.{ "check", "--config", "a.toml", "--isolated", "a.py" },
            .expected = .{ .message = "--config cannot be used with --isolated" },
        },
        .{
            .argv = &.{ "check", "--add-suppressions", "--diff", "a.py" },
            .expected = .{ .message = "--add-suppressions cannot be used with --diff" },
        },
        .{
            .argv = &.{ "check", "--add-suppressions", "--fix", "a.py" },
            .expected = .{ .message = "--add-suppressions cannot be used with --fix" },
        },
        .{
            .argv = &.{ "check", "--add-suppressions", "--fix-only", "a.py" },
            .expected = .{ .message = "--add-suppressions cannot be used with --fix-only" },
        },
        .{
            .argv = &.{ "check", "--write-baseline", "b.txt", "--add-suppressions", "a.py" },
            .expected = .{ .message = "--add-suppressions cannot be used with --write-baseline" },
        },
        .{
            .argv = &.{ "check", "--exit-zero", "--exit-non-zero-on-fix", "--fix", "a.py" },
            .expected = .{ .message = "--exit-zero cannot be used with --exit-non-zero-on-fix" },
        },
        .{
            .argv = &.{ "check", "--statistics", "--format", "sarif", "a.py" },
            .expected = .{ .message = "--statistics is not supported with --format sarif" },
        },
        .{
            .argv = &.{ "check", "--statistics", "--format", "json-lines", "a.py" },
            .expected = .{ .message = "--statistics is not supported with --format json-lines" },
        },
        .{
            .argv = &.{ "check", "--statistics", "--format", "github", "a.py" },
            .expected = .{ .message = "--statistics is not supported with --format github" },
        },
        .{
            .argv = &.{ "check", "--statistics", "--format", "gitlab", "a.py" },
            .expected = .{ .message = "--statistics is not supported with --format gitlab" },
        },
        .{
            .argv = &.{ "check", "--statistics", "--format", "junit", "a.py" },
            .expected = .{ .message = "--statistics is not supported with --format junit" },
        },
        .{
            .argv = &.{ "check", "--statistics", "--format", "pylint", "a.py" },
            .expected = .{ .message = "--statistics is not supported with --format pylint" },
        },
        .{
            .argv = &.{ "check", "--statistics", "--format", "rdjson", "a.py" },
            .expected = .{ .message = "--statistics is not supported with --format rdjson" },
        },
        .{
            .argv = &.{ "check", "--statistics", "--format", "azure", "a.py" },
            .expected = .{ .message = "--statistics is not supported with --format azure" },
        },
        .{
            .argv = &.{ "check", "--config", "", "a.py" },
            .expected = .{ .invalid = .{
                .expected = "a non-empty path",
                .name = "--config",
                .value = "",
            } },
        },
    };

    for (cases) |case| {
        var arguments, var options = try parsed(&.{ .exit = case.expected }, case.argv);
        defer arguments.deinit(gpa);
        defer options.deinit(gpa);
    }

    for ([_][]const u8{ "full", "concise", "grouped", "json" }) |format| {
        var arguments, var options = try parsed(
            &.{ .exit = null },
            &.{ "check", "--statistics", "--format", format, "a.py" },
        );

        defer arguments.deinit(gpa);
        defer options.deinit(gpa);
    }
}

test "a flag that would drop what another asks for is refused in either order" {
    const gpa = std.testing.allocator;

    const pairs = [_][2][]const u8{
        .{ "--add-suppressions", "--show-files" },
        .{ "--add-suppressions", "--show-settings" },
        .{ "--add-suppressions", "--statistics" },
        .{ "--add-suppressions", "--watch" },
        .{ "--quiet", "--silent" },
        .{ "--quiet", "--verbose" },
        .{ "--show-files", "--show-settings" },
        .{ "--show-files", "--statistics" },
        .{ "--show-files", "--watch" },
        .{ "--show-files", "--write-baseline" },
        .{ "--show-settings", "--statistics" },
        .{ "--show-settings", "--watch" },
        .{ "--show-settings", "--write-baseline" },
        .{ "--silent", "--verbose" },
        .{ "--statistics", "--diff" },
        .{ "--statistics", "--watch" },
        .{ "--statistics", "--write-baseline" },
        .{ "--write-baseline", "--diff" },
        .{ "--write-baseline", "--fix-only" },
        .{ "--write-baseline", "--watch" },
    };

    inline for (pairs) |pair| {
        const expected: Exit = .{ .message = pair[0] ++ " cannot be used with " ++ pair[1] };
        const first = if (comptime baseline_named(pair[0])) pair[0] ++ "=b.txt" else pair[0];
        const second = if (comptime baseline_named(pair[1])) pair[1] ++ "=b.txt" else pair[1];

        const orders = [_][]const []const u8{
            &.{ "check", first, second, "a.py" },
            &.{ "check", second, "a.py", first },
        };

        for (orders) |argv| {
            var arguments, var options = try parsed(&.{ .exit = expected }, argv);
            defer arguments.deinit(gpa);
            defer options.deinit(gpa);
        }
    }

    const accepted = [_][]const []const u8{
        &.{ "check", "--diff", "--fix", "a.py" },
        &.{ "check", "--diff", "--watch", "a.py" },
        &.{ "check", "--fix", "--show-files", "a.py" },
        &.{ "check", "--fix", "--statistics", "a.py" },
        &.{ "check", "--fix", "--write-baseline=b.txt", "a.py" },
        &.{ "check", "--output-file=o.txt", "--show-files", "a.py" },
        &.{ "check", "--quiet", "--statistics", "a.py" },
        &.{ "check", "--silent", "--watch", "a.py" },
    };

    for (accepted) |argv| {
        var arguments, var options = try parsed(&.{ .exit = null }, argv);
        defer arguments.deinit(gpa);
        defer options.deinit(gpa);
    }
}

test "a watch run over standard input is refused" {
    const gpa = std.testing.allocator;
    const expected: Exit = .{ .message = "--watch cannot be used with standard input" };

    const refused = [_][]const []const u8{
        &.{ "check", "--watch", "-" },
        &.{ "check", "--watch", "a.py", "-" },
        &.{ "check", "--stdin-filename", "a.py", "--watch" },
    };

    for (refused) |argv| {
        var arguments, var options = try parsed(&.{ .exit = expected }, argv);
        defer arguments.deinit(gpa);
        defer options.deinit(gpa);
    }

    var arguments, var options = try parsed(&.{ .exit = null }, &.{ "check", "--watch", "a.py" });
    defer arguments.deinit(gpa);
    defer options.deinit(gpa);
}
