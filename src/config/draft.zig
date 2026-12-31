const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const catalog = @import("../rules.zig").catalog;
const languages = @import("../linter.zig").languages;
const python_requirement = @import("python_requirement.zig");
const Rebased = @import("rebased.zig");
const scan = scylla.scan;
const toml = @import("toml");
const Applicability = scylla.Fixes.Applicability;
const ArrayType = scylla.ArrayType;
const Buffer = scylla.Buffer;
const CodeSet = scylla.rule.CodeSet;
const GlobError = scylla.glob.Error;
const Language = scylla.Language;
const Limits = @import("../limits.zig");
const Patterns = scylla.glob.Patterns;
const PythonVersion = scylla.Front.Options.PythonVersion;
const Registry = scylla.rule.Registry;
const Scratch = scylla.glob.Patterns.Scratch;
const Selection = scylla.rule.Selection;
const Selector = scylla.rule.Selection.Selector;
const Settings = @import("../linter.zig").Settings;
const Severity = scylla.Diagnostics.Severity;
const Span = scylla.Span;
const StaticAllocator = scylla.StaticAllocator;
const Thresholds = Settings.Thresholds;
const rule_count_max = scylla.limits.rule_count_max;
const satisfies = scylla.version.satisfies;
const translated = scan.translated;
const version = @import("options.zig").version;

cache_directory: Span,
exclude_replaced: bool,
excludes: ArrayType(Span),
extend: Span,
extend_excludes: ArrayType(Span),
extend_includes: ArrayType(Span),
file_ignores: ArrayType(FileIgnore),
force_exclude: bool,
globs: Buffer,
include_replaced: bool,
includes: ArrayType(Span),
language_overrides: std.EnumArray(Language, Overrides),
language_selections: Selections,
line: u32,
lint_generated: bool,
parameter_exempt_types: ArrayType(Span),
paths: PathRoots,
patterns: Patterns,
required_version: Span,
respect_gitignore: bool,
safe_fix_selectors: ArrayType(Selector),
scratch: Scratch,
selection: Selection,
selectors: ArrayType(Selector),
severity: [rule_count_max]?Severity,
target_version: ?PythonVersion,
thresholds: Thresholds,
unsafe_fix_selectors: ArrayType(Selector),

const Draft = @This();

pub const Capacity = struct {
    glob_bytes_max: u32,
    glob_count_max: u32,
};

pub const Complaint = struct {
    column: u32,
    line: u32,
    problem: Problem,
};

pub const Error = GlobError || error{
    KeyUnknown,
    LanguageUnknown,
    PreviewInLanguage,
    SelectorUnknown,
    SeverityUnknown,
    TargetVersionUnknown,
    TooMany,
    TopLevelInLanguage,
    ValueKind,
    ValueZero,
    VersionUnsupported,
};

const FileIgnore = struct {
    codes: CodeSet,
    end: u32,
    first: u32,
    pattern: Span,
    table: FileIgnoreTable,
};

const FileIgnoreTable = enum { extending, replacing };

pub const FileIgnorePatterns = struct {
    globs: *const Buffer,
    ignores: []const FileIgnore,
    remaining: u32,

    pub const Pattern = struct {
        codes: CodeSet,
        pattern: []const u8,
    };

    pub fn next(iterator: *FileIgnorePatterns) ?Pattern {
        assert(iterator.remaining <= iterator.ignores.len);

        if (iterator.remaining == 0) return null;

        const ignore = iterator.ignores[iterator.ignores.len - iterator.remaining];

        iterator.remaining -= 1;

        assert(ignore.pattern.length > 0);

        return .{ .codes = ignore.codes, .pattern = iterator.globs.slice_of(ignore.pattern) };
    }
};

pub const GlobPatterns = struct {
    globs: *const Buffer,
    remaining: u32,
    spans: []const Span,

    pub fn next(iterator: *GlobPatterns) ?[]const u8 {
        assert(iterator.remaining <= iterator.spans.len);

        if (iterator.remaining == 0) return null;

        const span = iterator.spans[iterator.spans.len - iterator.remaining];

        iterator.remaining -= 1;

        assert(span.length > 0);

        return iterator.globs.slice_of(span);
    }
};

pub const Problem = union(enum) {
    glob: GlobError,
    key_unknown,
    language_unknown,
    preview_in_language,
    selector_unknown,
    severity_unknown,
    syntax: toml.Document.Error,
    target_version_unknown,
    too_many,
    top_level_in_language,
    value_kind,
    value_zero,
    version_unsupported,

    pub fn of(err: Error) Problem {
        const problem: Problem = switch (err) {
            error.BraceTooDeep,
            error.BraceUnclosed,
            error.BytesExhausted,
            error.ClassUnclosed,
            error.ClassesExhausted,
            error.DoubleStarComponent,
            error.Empty,
            error.EscapeUnfinished,
            error.PatternsExhausted,
            error.VariantsExhausted,
            => |glob_error| .{ .glob = glob_error },
            error.KeyUnknown => .key_unknown,
            error.LanguageUnknown => .language_unknown,
            error.PreviewInLanguage => .preview_in_language,
            error.SelectorUnknown => .selector_unknown,
            error.SeverityUnknown => .severity_unknown,
            error.TargetVersionUnknown => .target_version_unknown,
            error.TooMany => .too_many,
            error.TopLevelInLanguage => .top_level_in_language,
            error.ValueKind => .value_kind,
            error.ValueZero => .value_zero,
            error.VersionUnsupported => .version_unsupported,
        };

        assert(problem.text().len > 0);

        return problem;
    }

    pub fn text(problem: Problem) []const u8 {
        const result = switch (problem) {
            .glob => |err| scylla.glob.message(err),
            .key_unknown => "the key is not a tigerstyle-lsp option",
            .language_unknown => "the language is not one tigerstyle-lsp lints",
            .preview_in_language => "preview is a top-level key, not a per-language one",
            .selector_unknown => "the selector names no rule",
            .severity_unknown => "the severity is not error, warning, or info",
            .syntax => |err| toml.message(err),
            .target_version_unknown => "the target version is not a Python release " ++
                "tigerstyle-lsp knows",
            .too_many => "the option holds more entries than tigerstyle-lsp reserves",
            .top_level_in_language => "the key is a top-level option, not a per-language one",
            .value_kind => "the value is not of the option's kind",
            .value_zero => "the limit is zero",
            .version_unsupported => "this tigerstyle-lsp does not satisfy required_version",
        };

        assert(result.len > 0);

        return result;
    }
};

pub const Target = enum {
    exclude,
    extend_exclude,
    extend_include,
    include,
};

const Chosen = enum {
    extend_select,
    ignore,
    select,
};

const Fixes = enum {
    extend_fixable,
    fixable,
    unfixable,
};

const Key = enum {
    cache_dir,
    exclude,
    extend,
    extend_exclude,
    extend_fixable,
    extend_include,
    extend_safe_fixes,
    extend_select,
    extend_unsafe_fixes,
    fixable,
    force_exclude,
    ignore,
    include,
    lint_generated,
    parameter_exempt_types,
    preview,
    required_version,
    respect_gitignore,
    select,
    target_version,
    unfixable,
};

const Pass = enum {
    extending,
    replacing,
};

const Selections = std.EnumArray(Language, Selection);

const Overrides = struct {
    severity: [rule_count_max]?Severity,
    thresholds: Thresholds,

    const unset: Overrides = .{ .severity = @splat(null), .thresholds = .unset };
};

const GlobLists = struct {
    excludes: ArrayType(Span),
    extend_excludes: ArrayType(Span),
    extend_includes: ArrayType(Span),
    includes: ArrayType(Span),

    fn init(gpa: std.mem.Allocator, count_max: u32) std.mem.Allocator.Error!GlobLists {
        assert(count_max > 0);

        var excludes: ArrayType(Span) = try .init(gpa, count_max);
        errdefer excludes.deinit(gpa);

        var extend_excludes: ArrayType(Span) = try .init(gpa, count_max);
        errdefer extend_excludes.deinit(gpa);

        var extend_includes: ArrayType(Span) = try .init(gpa, count_max);
        errdefer extend_includes.deinit(gpa);

        const includes: ArrayType(Span) = try .init(gpa, count_max);

        return .{
            .excludes = excludes,
            .extend_excludes = extend_excludes,
            .extend_includes = extend_includes,
            .includes = includes,
        };
    }

    fn deinit(lists: *GlobLists, gpa: std.mem.Allocator) void {
        lists.excludes.deinit(gpa);
        lists.extend_excludes.deinit(gpa);
        lists.extend_includes.deinit(gpa);
        lists.includes.deinit(gpa);
        lists.* = undefined;
    }
};

const PatternPair = struct {
    patterns: Patterns,
    scratch: Scratch,

    fn init(gpa: std.mem.Allocator, capacity: Capacity) std.mem.Allocator.Error!PatternPair {
        assert(capacity.glob_bytes_max > 0);
        assert(capacity.glob_count_max > 0);

        var patterns: Patterns = try .init(gpa, .{
            .byte_count_max = capacity.glob_bytes_max,
            .class_count_max = Limits.glob_class_count_max,
            .pattern_count_max = capacity.glob_count_max,
        });

        errdefer patterns.deinit(gpa);

        const scratch = try patterns.scratch_init(gpa);

        return .{ .patterns = patterns, .scratch = scratch };
    }

    fn deinit(pair: *PatternPair, gpa: std.mem.Allocator) void {
        assert(pair.patterns.count() <= pair.patterns.rows.capacity());
        assert(pair.scratch.capacity() >= pair.patterns.tokens.capacity());

        pair.patterns.deinit(gpa);
        pair.scratch.deinit(gpa);
        pair.* = undefined;
    }
};

const Texts = struct {
    count: u32,
    spans: [text_count_max]Span,

    fn clear(texts: *Texts) void {
        texts.count = 0;

        assert(texts.const_slice().len == 0);
    }

    fn const_slice(texts: *const Texts) []const Span {
        assert(texts.count <= text_count_max);

        return texts.spans[0..texts.count];
    }

    fn push(texts: *Texts, span: Span) error{TooMany}!void {
        assert(span.length > 0);

        if (texts.count == text_count_max) return error.TooMany;

        texts.spans[texts.count] = span;
        texts.count += 1;
    }
};

const PathRoots = struct {
    base: Buffer,
    declaring: Buffer,
    extending: Buffer,
    root: Buffer,

    fn init(gpa: std.mem.Allocator) std.mem.Allocator.Error!PathRoots {
        var base: Buffer = try .init(gpa, scylla.limits.path_bytes_max);
        errdefer base.deinit(gpa);

        var declaring: Buffer = try .init(gpa, scylla.limits.path_bytes_max);
        errdefer declaring.deinit(gpa);

        var extending: Buffer = try .init(gpa, scylla.limits.path_bytes_max);
        errdefer extending.deinit(gpa);

        const root: Buffer = try .init(gpa, scylla.limits.path_bytes_max);

        assert(base.empty());
        assert(root.empty());

        return .{ .base = base, .declaring = declaring, .extending = extending, .root = root };
    }

    fn deinit(paths: *PathRoots, gpa: std.mem.Allocator) void {
        assert(paths.base.capacity() == scylla.limits.path_bytes_max);
        assert(paths.root.capacity() == scylla.limits.path_bytes_max);

        paths.base.deinit(gpa);
        paths.declaring.deinit(gpa);
        paths.extending.deinit(gpa);
        paths.root.deinit(gpa);
        paths.* = undefined;
    }

    fn clear(paths: *PathRoots) void {
        paths.declaring.clear();
        paths.extending.clear();
        paths.root.clear();

        assert(paths.root.empty());
        assert(paths.base.capacity() == scylla.limits.path_bytes_max);
    }
};

const ApplicabilitySelectors = struct {
    safe: ArrayType(Selector),
    unsafe: ArrayType(Selector),

    fn init(gpa: std.mem.Allocator) std.mem.Allocator.Error!ApplicabilitySelectors {
        var safe: ArrayType(Selector) = try .init(gpa, Limits.selector_count_max);
        errdefer safe.deinit(gpa);

        const unsafe: ArrayType(Selector) = try .init(gpa, Limits.selector_count_max);

        assert(safe.empty());
        assert(unsafe.empty());

        return .{ .safe = safe, .unsafe = unsafe };
    }

    fn deinit(selectors: *ApplicabilitySelectors, gpa: std.mem.Allocator) void {
        selectors.safe.deinit(gpa);
        selectors.unsafe.deinit(gpa);
        selectors.* = undefined;
    }
};

const ApplicabilitySets = struct {
    safe: CodeSet,
    unsafe: CodeSet,
};

const file_ignore_extend_tables = [_][]const u8{
    "extend-per-file-ignores",
    "extend_per_file_ignores",
};

const file_ignore_replace_tables = [_][]const u8{
    "per-file-ignores",
    "per_file_ignores",
};

const glob_bytes_max: u32 = 2 * scylla.limits.path_bytes_max;
const key_bytes_max = 32;
const text_count_max: u32 = 256;
const passes = [_]Pass{ .replacing, .extending };
const replacing_keys = [_][]const u8{
    "fixable",
    "per-file-ignores",
    "per_file_ignores",
    "select",
};

pub fn init(gpa: std.mem.Allocator, capacity: Capacity) std.mem.Allocator.Error!Draft {
    assert(capacity.glob_bytes_max > 0);
    assert(capacity.glob_count_max > 0);

    var lists: GlobLists = try .init(gpa, capacity.glob_count_max);
    errdefer lists.deinit(gpa);

    var file_ignores: ArrayType(FileIgnore) = try .init(gpa, capacity.glob_count_max);
    errdefer file_ignores.deinit(gpa);

    var globs: Buffer = try .init(gpa, capacity.glob_bytes_max);
    errdefer globs.deinit(gpa);

    var language_selections = try selections_initialize(gpa);
    errdefer selections_deinit(&language_selections, gpa);

    var parameter_exempt_types: ArrayType(Span) = try .init(gpa, capacity.glob_count_max);
    errdefer parameter_exempt_types.deinit(gpa);

    var paths: PathRoots = try .init(gpa);
    errdefer paths.deinit(gpa);

    var pair: PatternPair = try .init(gpa, capacity);
    errdefer pair.deinit(gpa);

    var applicability: ApplicabilitySelectors = try .init(gpa);
    errdefer applicability.deinit(gpa);

    var selection: Selection = try .init(gpa, Limits.selector_count_max);
    errdefer selection.deinit(gpa);

    const selectors: ArrayType(Selector) = try .init(gpa, Limits.selector_count_max);

    const draft: Draft = .{
        .cache_directory = .empty,
        .exclude_replaced = false,
        .excludes = lists.excludes,
        .extend = .empty,
        .extend_excludes = lists.extend_excludes,
        .extend_includes = lists.extend_includes,
        .file_ignores = file_ignores,
        .force_exclude = false,
        .globs = globs,
        .include_replaced = false,
        .includes = lists.includes,
        .language_overrides = .initFill(.unset),
        .language_selections = language_selections,
        .line = 0,
        .lint_generated = false,
        .parameter_exempt_types = parameter_exempt_types,
        .paths = paths,
        .patterns = pair.patterns,
        .required_version = .empty,
        .respect_gitignore = true,
        .safe_fix_selectors = applicability.safe,
        .scratch = pair.scratch,
        .selection = selection,
        .selectors = selectors,
        .severity = @splat(null),
        .target_version = null,
        .thresholds = .default,
        .unsafe_fix_selectors = applicability.unsafe,
    };

    assert(draft.patterns.empty());
    assert(draft.thresholds.validate());

    return draft;
}

pub fn deinit(draft: *Draft, gpa: std.mem.Allocator) void {
    assert(draft.file_ignores.count() <= draft.patterns.count());

    draft.excludes.deinit(gpa);
    draft.extend_excludes.deinit(gpa);
    draft.extend_includes.deinit(gpa);
    draft.file_ignores.deinit(gpa);
    draft.globs.deinit(gpa);
    draft.includes.deinit(gpa);
    selections_deinit(&draft.language_selections, gpa);
    draft.parameter_exempt_types.deinit(gpa);
    draft.paths.deinit(gpa);
    draft.patterns.deinit(gpa);
    draft.safe_fix_selectors.deinit(gpa);
    draft.scratch.deinit(gpa);
    draft.selection.deinit(gpa);
    draft.selectors.deinit(gpa);
    draft.unsafe_fix_selectors.deinit(gpa);
    draft.* = undefined;
}

pub fn clear(draft: *Draft) void {
    assert(draft.file_ignores.count() <= draft.patterns.count());

    draft.cache_directory = .empty;
    draft.exclude_replaced = false;

    draft.excludes.clear();
    draft.extend = .empty;

    draft.extend_excludes.clear();
    draft.extend_includes.clear();
    draft.file_ignores.clear();
    draft.force_exclude = false;

    draft.globs.clear();
    draft.include_replaced = false;

    draft.includes.clear();
    draft.language_overrides = .initFill(.unset);
    draft.line = 0;
    draft.lint_generated = false;
    draft.parameter_exempt_types.clear();
    draft.paths.clear();

    draft.patterns.clear();
    draft.required_version = .empty;
    draft.respect_gitignore = true;
    draft.safe_fix_selectors.clear();

    draft.selection.clear();
    draft.selectors.clear();
    draft.severity = @splat(null);
    draft.target_version = null;
    draft.thresholds = .default;
    draft.unsafe_fix_selectors.clear();

    for (&draft.language_selections.values) |*selection| selection.clear();

    assert(draft.patterns.empty());
    assert(draft.thresholds.validate());
}

pub fn apply(draft: *Draft, document: *const toml.Document, registry: *const Registry) Error!void {
    assert(registry.count() > 0);

    const root = document.root();

    for (passes) |pass| {
        var members = document.entries(root);

        for (0..members.remaining) |_| {
            const member = members.next() orelse break;
            if (pass_of(document.key_of(member)) != pass) continue;

            draft.line_mark(document, member);
            try draft.root_member_apply(document, member, registry);
        }

        assert(members.remaining == 0);
    }

    assert(draft.safe_fix_selectors.count() <= Limits.selector_count_max);
    assert(draft.unsafe_fix_selectors.count() <= Limits.selector_count_max);
    assert(draft.thresholds.validate());
}

pub fn settings(draft: *const Draft, language: ?Language, registry: *const Registry) Settings {
    if (language) |held| assert(languages.linted_set.contains(held));

    assert(registry.count() <= rule_count_max);

    const applicability = draft.resolve_applicability(registry);

    assert(applicability.safe.intersect_with(applicability.unsafe).is_empty());

    var result: Settings = .{
        .fixable = draft.selection.resolve_fixable(registry),
        .generated_linted = draft.lint_generated,
        .parameter_exempt_types = .{
            .bytes = draft.globs.const_slice(),
            .spans = draft.parameter_exempt_types.const_slice(),
        },
        .project_path = "",
        .python_version = draft.target_version orelse Settings.python_version_default,
        .rules = draft.selection.resolve(registry),
        .safe_fixes = applicability.safe,
        .severity = draft.severity,
        .thresholds = draft.thresholds,
        .unsafe_fixes = applicability.unsafe,
    };

    const chosen = language orelse return result;
    const overrides = draft.language_overrides.getPtrConst(chosen);
    const overlay = draft.language_selections.getPtrConst(chosen);

    assert(languages.linted_set.contains(chosen));

    result.thresholds = result.thresholds.merged(&.{ .over = overrides.thresholds });

    for (overrides.severity, 0..) |severity, rule_index| {
        if (severity) |held| result.severity[rule_index] = held;
    }

    result.rules = draft.selection.resolve_language(&.{ .over = overlay, .rules = registry });

    return result;
}

pub fn base_set(draft: *Draft, directory: []const u8) void {
    assert(directory.len <= std.math.maxInt(u32));
    assert(draft.paths.base.capacity() == scylla.limits.path_bytes_max);

    cleaned_into(directory, &draft.paths.base);
}

pub fn root_set(draft: *Draft, directory: []const u8) void {
    assert(directory.len <= std.math.maxInt(u32));
    assert(draft.paths.root.capacity() == scylla.limits.path_bytes_max);

    cleaned_into(directory, &draft.paths.root);
}

pub fn declaring_set(draft: *Draft, io: std.Io, directory: []const u8) void {
    assert(directory.len > 0);
    assert(draft.paths.root.capacity() == scylla.limits.path_bytes_max);

    draft.paths.declaring.clear();
    draft.paths.extending.clear();

    cleaned_into(directory, &draft.paths.declaring);

    const root = draft.paths.root.const_slice();

    if (std.mem.eql(u8, draft.paths.declaring.const_slice(), root)) {
        draft.paths.declaring.clear();

        return;
    }

    var working_buffer: [scylla.limits.path_bytes_max]u8 = undefined;
    const working = scylla.path.working_directory(io, &working_buffer) orelse "";
    var buffer: [scylla.limits.path_bytes_max]u8 = undefined;

    const extending = if (root.len == 0)
        working
    else
        resolved_directory(&buffer, &.{ .base = working, .directory = root });

    cleaned_into(extending, &draft.paths.extending);

    cleaned_into(
        resolved_directory(&buffer, &.{ .base = working, .directory = directory }),
        &draft.paths.declaring,
    );

    const same = std.mem.eql(
        u8,
        draft.paths.declaring.const_slice(),
        draft.paths.extending.const_slice(),
    );

    if (same) draft.paths.declaring.clear();
    if (draft.paths.extending.empty()) draft.paths.declaring.clear();
    if (draft.paths.declaring.empty()) draft.paths.extending.clear();
}

pub fn ignored_for(draft: *Draft, path: []const u8) CodeSet {
    assert(path.len <= std.math.maxInt(u32));
    assert(draft.file_ignores.count() <= draft.patterns.count());

    var scratch: [scylla.limits.path_bytes_max]u8 = undefined;
    const subject = draft.relative_path(path, &scratch);
    var codes: CodeSet = .empty;

    for (draft.file_ignores.const_slice()) |ignore| {
        assert(ignore.first < ignore.end);
        assert(ignore.end <= draft.patterns.count());

        const rows = Span.between(.{ .start = ignore.first, .stop = ignore.end });

        if (draft.patterns.matches_within(&draft.scratch, rows, subject)) {
            codes = codes.union_with(ignore.codes);
        }
    }

    return codes;
}

fn relative_path(
    draft: *const Draft,
    path: []const u8,
    out: *[scylla.limits.path_bytes_max]u8,
) []const u8 {
    assert(path.len <= std.math.maxInt(u32));
    assert(draft.paths.root.capacity() == scylla.limits.path_bytes_max);

    var normal_buffer: [scylla.limits.path_bytes_max]u8 = undefined;
    const normal_length = scylla.path.normalised_into(&normal_buffer, path) catch return path;
    const normal = normal_buffer[0..normal_length];
    const base = draft.paths.base.const_slice();

    if (draft.paths.root.empty()) {
        if (base.len > 0) {
            if (scylla.path.contains(&.{ .directory = base, .path = normal })) {
                const length = scylla.path.relative_into(
                    out,
                    &.{ .directory = base, .path = normal },
                ) catch return normal;

                return out[0..length];
            }
        }

        @memcpy(out[0..normal.len], normal);

        return out[0..normal.len];
    }

    var root_buffer: [scylla.limits.path_bytes_max]u8 = undefined;

    const root = resolved_directory(&root_buffer, &.{
        .base = base,
        .directory = draft.paths.root.const_slice(),
    });

    var path_buffer: [scylla.limits.path_bytes_max]u8 = undefined;

    const needs_join = !scylla.path.is_absolute(normal) and base.len > 0 and
        !scylla.path.contains(&.{ .directory = root, .path = normal });

    const held = if (needs_join)
        joined_path(&path_buffer, &.{ .base = base, .relative = normal })
    else
        normal;

    const length = scylla.path.relative_into(
        out,
        &.{ .directory = root, .path = held },
    ) catch return path;

    return out[0..length];
}

fn resolved_directory(
    buffer: *[scylla.limits.path_bytes_max]u8,
    options: *const struct { base: []const u8, directory: []const u8 },
) []const u8 {
    assert(options.directory.len > 0);
    assert(options.base.len <= scylla.limits.path_bytes_max);

    if (scylla.path.is_absolute(options.directory)) return options.directory;
    if (options.base.len == 0) return options.directory;
    return joined_path(buffer, &.{ .base = options.base, .relative = options.directory });
}

fn joined_path(
    buffer: *[scylla.limits.path_bytes_max]u8,
    options: *const struct { base: []const u8, relative: []const u8 },
) []const u8 {
    assert(options.base.len > 0);
    assert(options.relative.len <= scylla.limits.path_bytes_max);

    const length = scylla.path.join(
        buffer,
        &.{ .base = options.base, .relative = options.relative },
    ) catch |err| switch (err) {
        error.Overflow => return options.relative,
    };

    return buffer[0..length];
}

fn cleaned_into(directory: []const u8, target: *Buffer) void {
    assert(directory.len <= std.math.maxInt(u32));
    assert(target.capacity() == scylla.limits.path_bytes_max);

    target.clear();

    if (directory.len == 0) return;

    var scratch: [scylla.limits.path_bytes_max]u8 = undefined;

    const length = scylla.path.normalised_into(&scratch, directory) catch |err| switch (err) {
        error.Overflow => return,
    };

    target.push(scratch[0..length]) catch unreachable;
}

pub fn cache_directory_path(draft: *const Draft) ?[]const u8 {
    if (draft.cache_directory.length == 0) return null;

    assert(draft.cache_directory.end() <= draft.globs.count());

    const path = draft.globs.slice_of(draft.cache_directory);

    assert(path.len == draft.cache_directory.length);

    return path;
}

pub fn extend_path(draft: *const Draft) ?[]const u8 {
    if (draft.extend.length == 0) return null;

    assert(draft.extend.end() <= draft.globs.count());

    const path = draft.globs.slice_of(draft.extend);

    assert(path.len == draft.extend.length);

    return path;
}

pub fn required_version_text(draft: *const Draft) ?[]const u8 {
    if (draft.required_version.length == 0) return null;

    assert(draft.required_version.end() <= draft.globs.count());

    const held = draft.globs.slice_of(draft.required_version);

    assert(held.len == draft.required_version.length);

    return held;
}

pub fn language_has_override(draft: *const Draft, language: Language) bool {
    assert(languages.linted_set.contains(language));

    const overrides = draft.language_overrides.getPtrConst(language);
    const overlay = draft.language_selections.getPtrConst(language);

    if (!std.meta.eql(overrides.thresholds, Thresholds.unset)) return true;

    for (overrides.severity) |held| {
        if (held != null) return true;
    }

    if (overlay.is_selected()) return true;
    if (overlay.count_of(.extend_select) > 0) return true;
    return overlay.count_of(.ignore) > 0;
}

pub fn file_ignore_patterns(draft: *const Draft) FileIgnorePatterns {
    const ignores = draft.file_ignores.const_slice();

    for (ignores) |ignore| {
        assert(ignore.first < ignore.end);
        assert(ignore.pattern.end() <= draft.globs.count());
    }

    return .{ .globs = &draft.globs, .ignores = ignores, .remaining = @intCast(ignores.len) };
}

pub fn glob_patterns(draft: *const Draft, target: Target) GlobPatterns {
    const spans = switch (target) {
        .exclude => draft.excludes.const_slice(),
        .extend_exclude => draft.extend_excludes.const_slice(),
        .extend_include => draft.extend_includes.const_slice(),
        .include => draft.includes.const_slice(),
    };

    for (spans) |span| {
        assert(span.length > 0);
        assert(span.end() <= draft.globs.count());
    }

    return .{ .globs = &draft.globs, .remaining = @intCast(spans.len), .spans = spans };
}

pub fn file_ignore_add(
    draft: *Draft,
    pattern: []const u8,
    codes: CodeSet,
) (GlobError || error{ TooMany, ValueKind })!void {
    if (pattern.len == 0) return error.ValueKind;

    try draft.glob_push(pattern);
    try draft.file_ignore_push(pattern, codes, .extending);

    assert(draft.file_ignores.count() <= draft.patterns.count());
}

pub fn glob_add(
    draft: *Draft,
    pattern: []const u8,
    target: Target,
) (GlobError || error{ TooMany, ValueKind })!void {
    if (pattern.len == 0) return error.ValueKind;

    const list = draft.glob_list(target);
    const span_count_before = list.count();
    var texts: Texts = undefined;

    try draft.glob_push(pattern);
    try draft.texts_of(pattern, &texts);

    for (texts.const_slice()) |span| {
        if (list.full()) return error.TooMany;

        list.push(span);
    }

    assert(list.count() == span_count_before + texts.const_slice().len);
}

pub fn threshold_set(
    draft: *Draft,
    name: []const u8,
    limit: u32,
) error{ KeyUnknown, ValueZero }!void {
    assert(name.len <= std.math.maxInt(u32));
    assert(draft.thresholds.validate());

    if (limit == 0) return error.ValueZero;

    const field = threshold_field(&draft.thresholds, name) orelse return error.KeyUnknown;

    field.* = limit;

    for (&draft.language_overrides.values) |*overrides| {
        const overridden = threshold_field(&overrides.thresholds, name).?;

        overridden.* = 0;
    }

    assert(draft.thresholds.validate());
}

pub fn target_version_parse(text: []const u8) ?PythonVersion {
    assert(text.len <= std.math.maxInt(u32));

    for (std.enums.values(PythonVersion)) |candidate| {
        if (std.ascii.eqlIgnoreCase(text, @tagName(candidate))) {
            assert(candidate.minor() >= 8);

            return candidate;
        }

        if (std.mem.eql(u8, text, candidate.name())) {
            assert(candidate.minor() >= 8);

            return candidate;
        }
    }

    return null;
}

pub fn target_version_set(draft: *Draft, text: []const u8) error{TargetVersionUnknown}!void {
    assert(text.len <= std.math.maxInt(u32));

    const parsed = target_version_parse(text) orelse return error.TargetVersionUnknown;

    draft.target_version = parsed;

    assert(draft.target_version == parsed);
}

fn line_mark(draft: *Draft, document: *const toml.Document, node: toml.Node) void {
    assert(@backingInt(node) < document.node_count);

    const position = document.position_of(node) orelse {
        draft.line = @max(draft.line, 1);

        return;
    };

    assert(position.line > 0);

    draft.line = position.line;
}

fn root_member_apply(
    draft: *Draft,
    document: *const toml.Document,
    member: toml.Node,
    registry: *const Registry,
) Error!void {
    assert(@backingInt(member) < document.node_count);
    assert(registry.count() > 0);

    const key = document.key_of(member);

    if (key.len == 0) return error.KeyUnknown;
    if (document.kind_of(member) != .table) return draft.root_apply(document, member, registry);
    if (std.mem.eql(u8, key, "language")) return draft.languages_apply(document, member, registry);

    if (std.mem.eql(u8, key, "severity")) {
        return draft.severities_apply(document, member, registry, &draft.severity);
    }

    if (file_ignore_replace_table(key)) {
        return draft.file_ignores_replace_apply(document, member, registry);
    }

    if (file_ignore_extend_table(key)) {
        return draft.file_ignores_apply(document, member, registry, .extending);
    }

    return error.KeyUnknown;
}

fn root_apply(
    draft: *Draft,
    document: *const toml.Document,
    value: toml.Node,
    registry: *const Registry,
) Error!void {
    assert(@backingInt(value) < document.node_count);

    var buffer: [key_bytes_max]u8 = undefined;
    const name = normalized(document.key_of(value), &buffer) orelse return error.KeyUnknown;
    assert(name.len > 0);

    if (threshold_field(&draft.thresholds, name)) |field| {
        field.* = try limit_of(document, value);

        assert(draft.thresholds.validate());

        return;
    }

    const key = std.meta.stringToEnum(Key, name) orelse return error.KeyUnknown;
    const selection = &draft.selection;
    const text = text_of(document, value);

    switch (key) {
        .cache_dir => draft.cache_directory = try draft.path_push(text),
        .exclude => try draft.globs_apply(document, value, .exclude),
        .extend_exclude => try draft.globs_apply(document, value, .extend_exclude),
        .extend => draft.extend = try draft.path_push(text),
        .extend_fixable => try draft.fixes_apply(document, value, registry, .extend_fixable),
        .extend_include => try draft.globs_apply(document, value, .extend_include),
        .include => try draft.globs_apply(document, value, .include),
        .extend_safe_fixes => try draft.applicability_apply(document, value, registry, .safe),
        .extend_select => {
            try draft.selection_apply(document, value, registry, selection, .extend_select);
        },
        .extend_unsafe_fixes => try draft.applicability_apply(document, value, registry, .unsafe),
        .fixable => try draft.fixes_apply(document, value, registry, .fixable),
        .force_exclude => draft.force_exclude = try boolean_of(document, value),
        .ignore => try draft.selection_apply(document, value, registry, selection, .ignore),
        .lint_generated => draft.lint_generated = try boolean_of(document, value),
        .parameter_exempt_types => try draft.names_apply(document, value),
        .preview => selection.preview.enabled = try boolean_of(document, value),
        .required_version => {
            const held = document.string_of(value) orelse return error.ValueKind;
            const check: scylla.version.Check = .{ .held = version, .requirement = held };

            const satisfied = satisfies(&check) catch |err| switch (err) {
                error.ClauseInvalid, error.ClausesExhausted => return error.ValueKind,
            };

            if (!satisfied) return error.VersionUnsupported;

            draft.required_version = if (held.len == 0) .empty else try draft.path_push(held);
        },
        .respect_gitignore => draft.respect_gitignore = try boolean_of(document, value),
        .select => try draft.selection_apply(document, value, registry, selection, .select),
        .target_version => {
            const held = document.string_of(value) orelse return error.ValueKind;

            try draft.target_version_set(held);
        },
        .unfixable => try draft.fixes_apply(document, value, registry, .unfixable),
    }
}

fn languages_apply(
    draft: *Draft,
    document: *const toml.Document,
    table: toml.Node,
    registry: *const Registry,
) Error!void {
    assert(document.kind_of(table) == .table);

    var members = document.entries(table);

    for (0..members.remaining) |_| {
        const member = members.next() orelse break;

        draft.line_mark(document, member);

        if (document.kind_of(member) != .table) return error.KeyUnknown;

        const name = document.key_of(member);
        const language = languages.of_name(name) orelse return error.LanguageUnknown;

        try draft.language_apply(document, member, language, registry);
    }

    assert(members.remaining == 0);
}

fn language_apply(
    draft: *Draft,
    document: *const toml.Document,
    table: toml.Node,
    language: Language,
    registry: *const Registry,
) Error!void {
    assert(document.kind_of(table) == .table);
    assert(languages.linted_set.contains(language));

    for (passes) |pass| {
        var members = document.entries(table);

        for (0..members.remaining) |_| {
            const member = members.next() orelse break;
            if (pass_of(document.key_of(member)) != pass) continue;

            try draft.language_member_apply(document, member, language, registry);
        }

        assert(members.remaining == 0);
    }
}

fn language_member_apply(
    draft: *Draft,
    document: *const toml.Document,
    member: toml.Node,
    language: Language,
    registry: *const Registry,
) Error!void {
    assert(@backingInt(member) < document.node_count);
    assert(languages.linted_set.contains(language));
    assert(registry.count() > 0);

    const overrides = draft.language_overrides.getPtr(language);
    const raw_key = document.key_of(member);
    var buffer: [key_bytes_max]u8 = undefined;

    draft.line_mark(document, member);

    if (raw_key.len > key_bytes_max) return error.KeyUnknown;

    const key = normalized(raw_key, &buffer) orelse return error.KeyUnknown;

    const severity_table = document.kind_of(member) == .table and
        std.mem.eql(u8, key, "severity");

    if (severity_table) {
        return draft.severities_apply(document, member, registry, &overrides.severity);
    }

    if (std.mem.eql(u8, key, "severity")) return error.ValueKind;
    if (std.mem.eql(u8, key, "preview")) return error.PreviewInLanguage;

    if (std.meta.stringToEnum(Chosen, key)) |chosen| {
        const selection = draft.language_selections.getPtr(language);

        return draft.selection_apply(document, member, registry, selection, chosen);
    }

    if (threshold_field(&overrides.thresholds, key)) |field| {
        field.* = try limit_of(document, member);

        return;
    }

    if (is_top_level_key(&.{ .normalized_key = key, .raw_key = raw_key })) {
        return error.TopLevelInLanguage;
    }

    return error.KeyUnknown;
}

fn is_top_level_key(
    options: *const struct { normalized_key: []const u8, raw_key: []const u8 },
) bool {
    assert(options.normalized_key.len > 0);
    assert(options.raw_key.len > 0);

    if (std.meta.stringToEnum(Key, options.normalized_key) != null) return true;
    if (file_ignore_table(options.raw_key)) return true;
    return std.mem.eql(u8, options.normalized_key, "language");
}

fn severities_apply(
    draft: *Draft,
    document: *const toml.Document,
    table: toml.Node,
    registry: *const Registry,
    severity: *[rule_count_max]?Severity,
) Error!void {
    assert(document.kind_of(table) == .table);

    var members = document.entries(table);

    for (0..members.remaining) |_| {
        const member = members.next() orelse break;

        draft.line_mark(document, member);

        const rule_index = try rule_index_of(document.key_of(member), registry);
        const named = text_of(document, member);

        assert(rule_index < registry.count());

        severity[rule_index] = Severity.of(named) orelse return error.SeverityUnknown;
    }

    assert(members.remaining == 0);
}

fn file_ignores_replace_apply(
    draft: *Draft,
    document: *const toml.Document,
    table: toml.Node,
    registry: *const Registry,
) Error!void {
    assert(document.kind_of(table) == .table);
    assert(registry.count() > 0);

    try draft.file_ignores_replaced_drop();

    return draft.file_ignores_apply(document, table, registry, .replacing);
}

fn file_ignores_replaced_drop(draft: *Draft) Error!void {
    const held_count = draft.file_ignores.count();
    var kept_count: u32 = 0;

    draft.patterns.clear();

    for (0..held_count) |index| {
        var ignore = draft.file_ignores.get(@intCast(index));

        if (ignore.table == .replacing) continue;

        assert(kept_count <= index);

        ignore.first = draft.patterns.count();
        try pattern_push_into(&draft.patterns, draft.globs.slice_of(ignore.pattern));
        ignore.end = draft.patterns.count();

        draft.file_ignores.slice()[kept_count] = ignore;
        kept_count += 1;
    }

    draft.file_ignores.truncate(kept_count);

    assert(draft.file_ignores.count() <= held_count);
}

fn file_ignores_apply(
    draft: *Draft,
    document: *const toml.Document,
    table: toml.Node,
    registry: *const Registry,
    origin: FileIgnoreTable,
) Error!void {
    assert(document.kind_of(table) == .table);

    var members = document.entries(table);

    for (0..members.remaining) |_| {
        const member = members.next() orelse break;

        draft.line_mark(document, member);
        try draft.file_ignore_apply(document, member, registry, origin);
    }

    assert(members.remaining == 0);
}

fn file_ignore_apply(
    draft: *Draft,
    document: *const toml.Document,
    value: toml.Node,
    registry: *const Registry,
    origin: FileIgnoreTable,
) Error!void {
    if (document.kind_of(value) != .array) return error.ValueKind;

    const key = document.key_of(value);
    var items = document.items(value);
    var codes: CodeSet = .empty;

    try draft.glob_push(key);

    for (0..items.remaining) |_| {
        const item = items.next() orelse break;
        const selector = try selector_of(document, item, registry);

        codes = codes.union_with(codes_matched(&selector, registry));
    }

    assert(items.remaining == 0);

    return draft.file_ignore_push(key, codes, origin);
}

fn file_ignore_push(
    draft: *Draft,
    pattern: []const u8,
    codes: CodeSet,
    origin: FileIgnoreTable,
) (GlobError || error{ TooMany, ValueKind })!void {
    assert(pattern.len > 0);

    const ignore_count_before = draft.file_ignores.count();
    var texts: Texts = undefined;

    try draft.texts_of(pattern, &texts);

    for (texts.const_slice()) |span| {
        if (draft.file_ignores.full()) return error.TooMany;

        const first = draft.patterns.count();

        try draft.pattern_push(draft.globs.slice_of(span));

        draft.file_ignores.push(.{
            .codes = codes,
            .end = draft.patterns.count(),
            .first = first,
            .pattern = span,
            .table = origin,
        });
    }

    assert(draft.file_ignores.count() == ignore_count_before + texts.const_slice().len);
}

fn applicability_apply(
    draft: *Draft,
    document: *const toml.Document,
    value: toml.Node,
    registry: *const Registry,
    graded: Applicability,
) Error!void {
    assert(@backingInt(value) < document.node_count);
    assert(graded != .display_only);

    try draft.selectors_read(document, value, registry);

    const target = switch (graded) {
        .display_only => unreachable,
        .safe => &draft.safe_fix_selectors,
        .unsafe => &draft.unsafe_fix_selectors,
    };

    const count_before = target.count();

    for (draft.selectors.const_slice()) |selector| {
        if (target.full()) return error.TooMany;

        target.push(selector);
    }

    assert(target.count() == count_before + draft.selectors.count());
}

fn resolve_applicability(draft: *const Draft, registry: *const Registry) ApplicabilitySets {
    assert(registry.count() <= rule_count_max);

    var safe: CodeSet = .empty;
    var unsafe: CodeSet = .empty;
    const safe_selectors = draft.safe_fix_selectors.const_slice();
    const unsafe_selectors = draft.unsafe_fix_selectors.const_slice();

    for (registry.slice(), 0..) |*item, rule_index| {
        const safe_strength = strongest_selector(safe_selectors, item.code);
        const unsafe_strength = strongest_selector(unsafe_selectors, item.code);

        if (unsafe_strength) |unsafe_rank| {
            const strengthens = safe_strength == null or unsafe_rank >= safe_strength.?;

            if (strengthens) {
                unsafe.insert(@intCast(rule_index));

                continue;
            }
        }

        if (safe_strength != null) safe.insert(@intCast(rule_index));
    }

    assert(safe.intersect_with(unsafe).is_empty());

    return .{ .safe = safe, .unsafe = unsafe };
}

fn strongest_selector(selectors: []const Selector, code: []const u8) ?u8 {
    assert(code.len > 0);
    assert(selectors.len <= Limits.selector_count_max);

    var chosen: ?u8 = null;

    for (selectors) |*selector| {
        if (!selector.matches(code)) continue;

        const strength = selector.length;

        if (chosen) |seen| {
            if (seen >= strength) continue;
        }

        chosen = strength;
    }

    return chosen;
}

fn fixes_apply(
    draft: *Draft,
    document: *const toml.Document,
    value: toml.Node,
    registry: *const Registry,
    fixes: Fixes,
) Error!void {
    assert(@backingInt(value) < document.node_count);

    const selection = &draft.selection;

    try draft.selectors_read(document, value, registry);

    if (fixes == .fixable) selection.replace(.fixable);

    const list: Selection.List = switch (fixes) {
        .extend_fixable => .extend_fixable,
        .fixable => .fixable,
        .unfixable => .unfixable,
    };

    try selectors_push(selection, list, draft.selectors.const_slice());

    assert(selection.count_of(list) >= draft.selectors.count());

    if (fixes == .fixable) assert(selection.count_of(list) == draft.selectors.count());
}

fn selection_apply(
    draft: *Draft,
    document: *const toml.Document,
    value: toml.Node,
    registry: *const Registry,
    selection: *Selection,
    chosen: Chosen,
) Error!void {
    assert(@backingInt(value) < document.node_count);

    try draft.selectors_read(document, value, registry);

    if (chosen == .select) selection.replace(.select);

    const list: Selection.List = switch (chosen) {
        .extend_select => .extend_select,
        .ignore => .ignore,
        .select => .select,
    };

    try selectors_push(selection, list, draft.selectors.const_slice());

    assert(selection.count_of(list) >= draft.selectors.count());

    if (chosen == .select) assert(selection.count_of(list) == draft.selectors.count());
}

fn selectors_read(
    draft: *Draft,
    document: *const toml.Document,
    value: toml.Node,
    registry: *const Registry,
) Error!void {
    if (document.kind_of(value) != .array) return error.ValueKind;

    var items = document.items(value);

    draft.selectors.clear();

    for (0..items.remaining) |_| {
        const item = items.next() orelse break;
        const selector = try selector_of(document, item, registry);

        if (draft.selectors.full()) return error.TooMany;

        draft.selectors.push(selector);
    }

    assert(items.remaining == 0);
    assert(draft.selectors.count() <= document.count_of(value));
}

fn globs_apply(
    draft: *Draft,
    document: *const toml.Document,
    value: toml.Node,
    target: Target,
) Error!void {
    if (document.kind_of(value) != .array) return error.ValueKind;

    const list = draft.glob_list(target);

    switch (target) {
        .exclude, .include => list.clear(),
        .extend_exclude, .extend_include => {},
    }

    draft.replaced_mark(target);

    const span_count_before = list.count();
    var items = document.items(value);

    for (0..items.remaining) |_| {
        const item = items.next() orelse break;
        const text = document.string_of(item) orelse return error.ValueKind;
        if (text.len == 0) return error.Empty;

        try draft.glob_add(text, target);
    }

    assert(items.remaining == 0);
    assert(list.count() >= span_count_before);
}

fn names_apply(draft: *Draft, document: *const toml.Document, value: toml.Node) Error!void {
    if (document.kind_of(value) != .array) return error.ValueKind;

    const list = &draft.parameter_exempt_types;
    const name_count_before = list.count();
    var items = document.items(value);

    for (0..items.remaining) |_| {
        const item = items.next() orelse break;
        const text = document.string_of(item) orelse return error.ValueKind;
        const span = try draft.path_push(text);

        if (list.full()) return error.TooMany;

        list.push(span);
    }

    assert(items.remaining == 0);
    assert(list.count() >= name_count_before);
}

fn texts_of(
    draft: *Draft,
    text: []const u8,
    texts: *Texts,
) (GlobError || error{ TooMany, ValueKind })!void {
    assert(text.len > 0);
    assert(draft.paths.declaring.empty() == draft.paths.extending.empty());

    texts.clear();

    if (draft.paths.declaring.empty()) return texts.push(try draft.path_push(text));

    const matcher: Rebased.Matcher = .{ .patterns = &draft.patterns, .scratch = &draft.scratch };
    var variant_buffer: [glob_bytes_max]u8 = undefined;

    for (0..try Rebased.variant_count(&draft.patterns, text)) |index| {
        const variant = try Rebased.variant_of(
            &draft.patterns,
            text,
            @intCast(index),
            &variant_buffer,
        );

        if (!Rebased.applies(variant)) {
            try texts.push(try draft.path_push(variant));

            continue;
        }

        var rebased: Rebased = undefined;

        try rebased.init(
            &.{
                .declaring = draft.paths.declaring.const_slice(),
                .pattern = variant,
                .root = draft.paths.extending.const_slice(),
            },
            &matcher,
        );

        try draft.rebased_push(&rebased, texts);
    }
}

fn rebased_push(
    draft: *Draft,
    rebased: *Rebased,
    texts: *Texts,
) (GlobError || error{ TooMany, ValueKind })!void {
    assert(!draft.paths.declaring.empty());
    assert(!draft.paths.extending.empty());

    var buffer: [glob_bytes_max]u8 = undefined;

    for (0..text_count_max + 1) |_| {
        if (!rebased.more()) return;

        const text = try rebased.next(&buffer);

        try texts.push(try draft.path_push(text));
    }

    return error.TooMany;
}

fn glob_push(draft: *Draft, text: []const u8) GlobError!void {
    assert(text.len <= std.math.maxInt(u32));

    const first = draft.patterns.count();

    try draft.pattern_push(text);

    draft.patterns.truncate(first);

    assert(draft.patterns.count() == first);
}

pub fn pattern_push_into(patterns: *Patterns, pattern: []const u8) GlobError!void {
    assert(pattern.len <= std.math.maxInt(u32));

    var held = pattern;
    var anchored = false;

    for (0..pattern.len + 1) |_| {
        if (std.mem.startsWith(u8, held, "./")) {
            held = held[2..];
            anchored = true;

            continue;
        }

        if (std.mem.startsWith(u8, held, "/")) {
            held = held[1..];
            anchored = true;

            continue;
        }

        break;
    }

    if (held.len == 0) return error.Empty;

    const first = patterns.count();
    errdefer patterns.truncate(first);

    if (anchored) {
        try patterns.push_anchored(held);
    } else {
        try patterns.push(held);
    }

    assert(patterns.count() > first);
}

fn pattern_push(draft: *Draft, text: []const u8) GlobError!void {
    assert(text.len <= std.math.maxInt(u32));
    assert(draft.file_ignores.count() <= draft.patterns.count());

    try pattern_push_into(&draft.patterns, text);
}

fn path_push(draft: *Draft, text: []const u8) error{ TooMany, ValueKind }!Span {
    if (text.len == 0) return error.ValueKind;

    const span = draft.globs.intern(text) catch |err| switch (err) {
        error.Overflow => return error.TooMany,
    };

    assert(span.length == text.len);
    assert(span.end() == draft.globs.count());

    return span;
}

fn glob_list(draft: *Draft, target: Target) *ArrayType(Span) {
    const list = switch (target) {
        .exclude => &draft.excludes,
        .extend_exclude => &draft.extend_excludes,
        .extend_include => &draft.extend_includes,
        .include => &draft.includes,
    };

    assert(list.capacity() == draft.file_ignores.capacity());

    return list;
}

fn replaced_mark(draft: *Draft, target: Target) void {
    switch (target) {
        .exclude => draft.exclude_replaced = true,
        .include => draft.include_replaced = true,
        .extend_exclude, .extend_include => {},
    }

    if (target == .exclude) assert(draft.exclude_replaced);
    if (target == .include) assert(draft.include_replaced);
}

fn codes_matched(selector: *const Selector, registry: *const Registry) CodeSet {
    assert(registry.count() <= rule_count_max);

    var codes: CodeSet = .empty;

    for (registry.slice(), 0..) |*item, index| {
        if (selector.matches(item.code)) codes.insert(@intCast(index));
    }

    assert(codes.count() <= registry.count());

    return codes;
}

fn file_ignore_table(table: []const u8) bool {
    assert(table.len > 0);

    return file_ignore_replace_table(table) or file_ignore_extend_table(table);
}

fn file_ignore_extend_table(table: []const u8) bool {
    assert(table.len > 0);

    for (file_ignore_extend_tables) |name| {
        if (std.mem.eql(u8, table, name)) return true;
    }

    return false;
}

fn file_ignore_replace_table(table: []const u8) bool {
    assert(table.len > 0);

    for (file_ignore_replace_tables) |name| {
        if (std.mem.eql(u8, table, name)) return true;
    }

    return false;
}

fn boolean_of(document: *const toml.Document, value: toml.Node) error{ValueKind}!bool {
    assert(@backingInt(value) < document.node_count);

    return document.boolean_of(value) orelse error.ValueKind;
}

fn limit_of(document: *const toml.Document, value: toml.Node) error{ ValueKind, ValueZero }!u32 {
    assert(@backingInt(value) < document.node_count);

    const number = document.integer_of(value) orelse return error.ValueKind;
    const limit = std.math.cast(u32, number) orelse return error.ValueKind;
    if (limit == 0) return error.ValueZero;

    assert(limit == number);

    return limit;
}

fn normalized(key: []const u8, buffer: *[key_bytes_max]u8) ?[]const u8 {
    assert(key.len <= std.math.maxInt(u32));

    if (key.len > buffer.len) return null;

    const has_dash = std.mem.findScalar(u8, key, '-') != null;

    if (has_dash) {
        const has_underscore = std.mem.findScalar(u8, key, '_') != null;
        if (has_underscore) return null;
    }

    const length: u32 = @intCast(key.len);
    const written = translated(buffer, key[0..length], .{ .from = '-', .to = '_' });

    assert(written != null);
    assert(written.? == length);

    return buffer[0..length];
}

fn pass_of(key: []const u8) Pass {
    assert(key.len <= std.math.maxInt(u32));

    for (replacing_keys) |replacing| {
        assert(replacing.len > 0);

        if (std.mem.eql(u8, key, replacing)) return .replacing;
    }

    return .extending;
}

fn rule_index_of(key: []const u8, registry: *const Registry) error{SelectorUnknown}!u32 {
    assert(key.len <= std.math.maxInt(u32));

    if (registry.index_of(key)) |by_code| {
        assert(by_code < registry.count());

        return by_code;
    }

    const by_name = registry.index_of_name(key) orelse return error.SelectorUnknown;

    assert(by_name < registry.count());
    assert(std.mem.eql(u8, registry.at(by_name).name, key));

    return by_name;
}

fn selector_of(
    document: *const toml.Document,
    value: toml.Node,
    registry: *const Registry,
) error{ SelectorUnknown, ValueKind }!Selector {
    assert(@backingInt(value) < document.node_count);
    assert(registry.count() > 0);

    const text = document.string_of(value) orelse return error.ValueKind;
    const selector = Selector.named(registry, text) orelse return error.SelectorUnknown;

    assert(!codes_matched(&selector, registry).is_empty());

    return selector;
}

fn selections_initialize(gpa: std.mem.Allocator) std.mem.Allocator.Error!Selections {
    var selections: Selections = undefined;
    var initialised: u32 = 0;
    errdefer for (selections.values[0..initialised]) |*selection| selection.deinit(gpa);

    for (&selections.values) |*selection| {
        selection.* = try .init(gpa, Limits.selector_count_max);
        initialised += 1;
    }

    assert(initialised == selections.values.len);
    assert(initialised == Language.count);

    return selections;
}

fn selections_deinit(selections: *Selections, gpa: std.mem.Allocator) void {
    assert(selections.values.len == Language.count);

    for (&selections.values) |*selection| selection.deinit(gpa);
}

fn selectors_push(
    selection: *Selection,
    list: Selection.List,
    selectors: []const Selector,
) error{TooMany}!void {
    assert(selectors.len <= Limits.selector_count_max);
    assert(list != .external);

    const selector_count_before = selection.count_of(list);

    for (selectors) |selector| {
        selection.push(list, selector) catch |err| switch (err) {
            error.SelectorsExhausted => return error.TooMany,
        };
    }

    assert(selection.count_of(list) == selector_count_before + selectors.len);
}

fn text_of(document: *const toml.Document, value: toml.Node) []const u8 {
    assert(@backingInt(value) < document.node_count);

    return document.string_of(value) orelse "";
}

fn threshold_field(thresholds: *Thresholds, name: []const u8) ?*u32 {
    assert(name.len <= std.math.maxInt(u32));

    inline for (@typeInfo(Thresholds).@"struct".field_names) |field_name| {
        if (std.mem.eql(u8, name, field_name)) return &@field(thresholds, field_name);
    }

    return null;
}

test "a limit reads in both spellings" {
    var fixture: Fixture = undefined;

    try fixture.init();
    defer fixture.deinit();

    try fixture.accepted("line-length-max = 88\nfunction_lines_max = 60\n");

    const thresholds = fixture.settings_at(.{ .language = null }).thresholds;

    try std.testing.expectEqual(@as(u32, 88), thresholds.line_length_max);
    try std.testing.expectEqual(@as(u32, 60), thresholds.function_lines_max);
}

const TestDocument = toml.DocumentType(.{
    .line_count_max = null,
    .node_count_max = 256,
    .text_bytes_max = 4096,
});

const key_orders = [_][3]u8{
    .{ 0, 1, 2 },
    .{ 0, 2, 1 },
    .{ 1, 0, 2 },
    .{ 1, 2, 0 },
    .{ 2, 0, 1 },
    .{ 2, 1, 0 },
};

const Fixture = struct {
    document: TestDocument,
    draft: Draft,
    registry: Registry,
    static_allocator: StaticAllocator,

    fn init(fixture: *Fixture) !void {
        fixture.static_allocator = .init(std.testing.allocator);
        errdefer fixture.static_allocator.deinit();

        const gpa = fixture.static_allocator.allocator();

        fixture.registry = try catalog.registry_initialize(gpa);
        errdefer fixture.registry.deinit(gpa);

        fixture.draft = try .init(gpa, Limits.default.draft());
    }

    fn deinit(fixture: *Fixture) void {
        const gpa = fixture.static_allocator.allocator();

        fixture.draft.deinit(gpa);
        fixture.registry.deinit(gpa);
        fixture.static_allocator.deinit();
    }

    fn accepted(fixture: *Fixture, source: []const u8) !void {
        assert(source.len > 0);

        const complaint = fixture.applied(source);

        try std.testing.expect(complaint == null);
    }

    fn applied(fixture: *Fixture, source: []const u8) ?Complaint {
        assert(source.len > 0);

        fixture.document.parse(source, .{ .version = .v1_1 }) catch |err| {
            const position = fixture.document.diagnostic();

            return .{
                .column = position.column,
                .line = position.line,
                .problem = .{ .syntax = err },
            };
        };

        fixture.draft.apply(&fixture.document.base, &fixture.registry) catch |err| {
            return .{ .column = 0, .line = fixture.draft.line, .problem = .of(err) };
        };

        return null;
    }

    fn enabled(fixture: *Fixture, options: struct { language: ?Language }, code: []const u8) !bool {
        if (options.language) |held| assert(languages.linted_set.contains(held));

        assert(code.len > 0);

        const index = try fixture.row(code);

        return fixture.settings_at(.{ .language = options.language }).rules.contains(index);
    }

    fn language_of(fixture: *const Fixture, name: []const u8) !Language {
        assert(fixture.registry.count() > 0);
        assert(name.len > 0);

        return languages.of_name(name) orelse error.TestUnexpectedResult;
    }

    fn rejected(fixture: *Fixture, source: []const u8) !Complaint {
        assert(source.len > 0);

        return fixture.applied(source) orelse error.TestUnexpectedResult;
    }

    fn row(fixture: *const Fixture, code: []const u8) !u32 {
        assert(code.len > 0);

        return fixture.registry.index_of(code) orelse error.TestUnexpectedResult;
    }

    fn settings_at(fixture: *Fixture, options: struct { language: ?Language }) Settings {
        if (options.language) |held| assert(languages.linted_set.contains(held));

        var scope = fixture.static_allocator.freeze_scope();
        defer scope.leave();

        return fixture.draft.settings(options.language, &fixture.registry);
    }
};

test "a zero limit is rejected" {
    var fixture: Fixture = undefined;

    try fixture.init();
    defer fixture.deinit();

    const complaint = try fixture.rejected("line_length_max = 0\n");

    try std.testing.expectEqual(Problem.value_zero, complaint.problem);
}

test "an unknown key is rejected by name" {
    var fixture: Fixture = undefined;

    try fixture.init();
    defer fixture.deinit();

    const complaint = try fixture.rejected("nonsense = 1\n");

    try std.testing.expectEqual(Problem.key_unknown, complaint.problem);
    try std.testing.expectEqual(@as(u32, 1), complaint.line);
}

test "an empty root key is unknown, not a name to look up" {
    var fixture: Fixture = undefined;

    try fixture.init();
    defer fixture.deinit();

    const complaint = try fixture.rejected("\"\" = 1\n");

    try std.testing.expectEqual(Problem.key_unknown, complaint.problem);
    try std.testing.expectEqual(@as(u32, 1), complaint.line);
}

test "an empty table name is unknown, not a table to look up" {
    var fixture: Fixture = undefined;

    try fixture.init();
    defer fixture.deinit();

    const complaint = try fixture.rejected("[\"\"]\nx = 1\n");

    try std.testing.expectEqual(Problem.key_unknown, complaint.problem);
    try std.testing.expectEqual(@as(u32, 1), complaint.line);
}

test "select replaces the default set" {
    var fixture: Fixture = undefined;

    try fixture.init();
    defer fixture.deinit();

    try fixture.accepted("select = [\"TS004\"]\n");

    try std.testing.expect(try fixture.enabled(.{ .language = null }, "TS004"));
    try std.testing.expect(!try fixture.enabled(.{ .language = null }, "TS001"));
}

test "a severity override reads" {
    var fixture: Fixture = undefined;

    try fixture.init();
    defer fixture.deinit();

    try fixture.accepted("[severity]\nTS002 = \"error\"\nno-lambda = \"info\"\n");

    const severity = fixture.settings_at(.{ .language = null }).severity;
    const function_too_long = try fixture.row("TS002");
    const no_lambda = try fixture.row("TS015");

    try std.testing.expectEqual(@as(?Severity, .@"error"), severity[function_too_long]);
    try std.testing.expectEqual(@as(?Severity, .information), severity[no_lambda]);
}

test "a language block overrides a limit" {
    var fixture: Fixture = undefined;

    try fixture.init();
    defer fixture.deinit();

    try fixture.accepted("line_length_max = 100\n[language.python]\nline_length_max = 88\n");

    const python = try fixture.language_of("python");
    const rust = try fixture.language_of("rust");
    const thresholds_python = fixture.settings_at(.{ .language = python }).thresholds;
    const thresholds_rust = fixture.settings_at(.{ .language = rust }).thresholds;

    try std.testing.expectEqual(@as(u32, 88), thresholds_python.line_length_max);
    try std.testing.expectEqual(@as(u32, 100), thresholds_rust.line_length_max);
}

test "a limit set after the file overrides the language block as well" {
    var fixture: Fixture = undefined;

    try fixture.init();
    defer fixture.deinit();

    try fixture.accepted("[language.python]\nline_length_max = 200\nparameters_max = 9\n");
    try fixture.draft.threshold_set("line_length_max", 50);

    const python = try fixture.language_of("python");
    const thresholds_python = fixture.settings_at(.{ .language = python }).thresholds;

    try std.testing.expectEqual(@as(u32, 50), thresholds_python.line_length_max);
    try std.testing.expectEqual(@as(u32, 9), thresholds_python.parameters_max);
}

test "a global limit survives a language lookup" {
    var fixture: Fixture = undefined;

    try fixture.init();
    defer fixture.deinit();

    try fixture.accepted("nesting_depth_max = 2\n");

    const rust = try fixture.language_of("rust");
    const thresholds = fixture.settings_at(.{ .language = rust }).thresholds;

    try std.testing.expectEqual(@as(u32, 2), thresholds.nesting_depth_max);
}

test "a language block leaves the other limits global" {
    var fixture: Fixture = undefined;

    try fixture.init();
    defer fixture.deinit();

    try fixture.accepted(
        "nesting_depth_max = 2\nparameters_max = 3\n[language.rust]\nparameters_max = 9\n",
    );

    const rust = try fixture.language_of("rust");
    const thresholds = fixture.settings_at(.{ .language = rust }).thresholds;

    try std.testing.expectEqual(@as(u32, 2), thresholds.nesting_depth_max);
    try std.testing.expectEqual(@as(u32, 9), thresholds.parameters_max);
}

test "a language block replaces the selection" {
    var fixture: Fixture = undefined;

    try fixture.init();
    defer fixture.deinit();

    try fixture.accepted("[language.python]\nselect = [\"TS004\"]\n");

    const python = try fixture.language_of("python");
    const rust = try fixture.language_of("rust");

    try std.testing.expect(try fixture.enabled(.{ .language = python }, "TS004"));
    try std.testing.expect(!try fixture.enabled(.{ .language = python }, "TS001"));
    try std.testing.expect(try fixture.enabled(.{ .language = rust }, "TS001"));
}

test "a language select clears the inherited extension" {
    var fixture: Fixture = undefined;

    try fixture.init();
    defer fixture.deinit();

    try fixture.accepted("extend_select = [\"TS032\"]\n[language.python]\nselect = [\"TS004\"]\n");

    const python = try fixture.language_of("python");

    try std.testing.expect(!try fixture.enabled(.{ .language = python }, "TS032"));
}

test "a language extend select appends to the inherited set" {
    var fixture: Fixture = undefined;

    try fixture.init();
    defer fixture.deinit();

    try fixture.accepted("[language.python]\nextend_select = [\"TS004\"]\n");

    const python = try fixture.language_of("python");
    const rust = try fixture.language_of("rust");

    try std.testing.expect(try fixture.enabled(.{ .language = python }, "TS004"));
    try std.testing.expect(try fixture.enabled(.{ .language = python }, "TS001"));
    try std.testing.expect(!try fixture.enabled(.{ .language = rust }, "TS004"));
}

test "a language ignore appends to the inherited list" {
    var fixture: Fixture = undefined;

    try fixture.init();
    defer fixture.deinit();

    try fixture.accepted("ignore = [\"TS002\"]\n[language.python]\nignore = [\"TS003\"]\n");

    const python = try fixture.language_of("python");
    const rust = try fixture.language_of("rust");

    try std.testing.expect(!try fixture.enabled(.{ .language = python }, "TS002"));
    try std.testing.expect(!try fixture.enabled(.{ .language = python }, "TS003"));
    try std.testing.expect(!try fixture.enabled(.{ .language = rust }, "TS002"));
    try std.testing.expect(try fixture.enabled(.{ .language = rust }, "TS003"));
}

test "an ignore written above select still turns its rules off" {
    var fixture: Fixture = undefined;

    try fixture.init();
    defer fixture.deinit();

    try fixture.accepted("ignore = [\"TS002\"]\nselect = [\"ALL\"]\n");

    try std.testing.expect(!try fixture.enabled(.{ .language = null }, "TS002"));
    try std.testing.expect(try fixture.enabled(.{ .language = null }, "TS001"));
}

test "the selection resolves the same in every key order" {
    const lines = [_][]const u8{
        "select = [\"TS001\", \"TS002\", \"TS004\"]\n",
        "extend_select = [\"TS032\"]\n",
        "ignore = [\"TS002\"]\n",
    };

    for (key_orders) |order| {
        var fixture: Fixture = undefined;

        try fixture.init();
        defer fixture.deinit();

        var buffer: [256]u8 = undefined;
        const source = try std.mem.print(&buffer, "{s}{s}{s}", .{
            lines[order[0]],
            lines[order[1]],
            lines[order[2]],
        });

        try fixture.accepted(source);

        try std.testing.expect(try fixture.enabled(.{ .language = null }, "TS001"));
        try std.testing.expect(!try fixture.enabled(.{ .language = null }, "TS002"));
        try std.testing.expect(!try fixture.enabled(.{ .language = null }, "TS003"));
        try std.testing.expect(try fixture.enabled(.{ .language = null }, "TS004"));
        try std.testing.expect(try fixture.enabled(.{ .language = null }, "TS032"));
    }
}

test "the fixable set resolves the same in every key order" {
    const lines = [_][]const u8{
        "fixable = [\"TS017\", \"TS031\"]\n",
        "extend_fixable = [\"TS055\"]\n",
        "unfixable = [\"TS017\"]\n",
    };

    for (key_orders) |order| {
        var fixture: Fixture = undefined;

        try fixture.init();
        defer fixture.deinit();

        var buffer: [256]u8 = undefined;
        const source = try std.mem.print(&buffer, "{s}{s}{s}", .{
            lines[order[0]],
            lines[order[1]],
            lines[order[2]],
        });

        try fixture.accepted(source);

        const fixable = fixture.settings_at(.{ .language = null }).fixable;

        try std.testing.expect(!fixable.contains(try fixture.row("TS017")));
        try std.testing.expect(fixable.contains(try fixture.row("TS031")));
        try std.testing.expect(fixable.contains(try fixture.row("TS055")));
        try std.testing.expect(!fixable.contains(try fixture.row("TS026")));
    }
}

test "a language ignore written above its select still turns its rules off" {
    var fixture: Fixture = undefined;

    try fixture.init();
    defer fixture.deinit();

    try fixture.accepted("[language.python]\nignore = [\"TS003\"]\nselect = [\"ALL\"]\n");

    const python = try fixture.language_of("python");
    const rust = try fixture.language_of("rust");

    try std.testing.expect(!try fixture.enabled(.{ .language = python }, "TS003"));
    try std.testing.expect(try fixture.enabled(.{ .language = python }, "TS001"));
    try std.testing.expect(try fixture.enabled(.{ .language = rust }, "TS003"));
}

test "a language block resolves under the top level preview flag" {
    var fixture: Fixture = undefined;

    try fixture.init();
    defer fixture.deinit();

    try fixture.accepted("preview = true\n[language.python]\nextend_select = [\"TS050\"]\n");

    const python = try fixture.language_of("python");

    try std.testing.expect(try fixture.enabled(.{ .language = python }, "TS050"));
}

test "preview inside a language block is refused" {
    var fixture: Fixture = undefined;

    try fixture.init();
    defer fixture.deinit();

    const complaint = try fixture.rejected("[language.python]\npreview = true\n");

    try std.testing.expectEqual(Problem.preview_in_language, complaint.problem);
}

test "a language severity block overrides one code" {
    var fixture: Fixture = undefined;

    try fixture.init();
    defer fixture.deinit();

    try fixture.accepted("[language.python.severity]\nTS002 = \"error\"\n");

    const python = try fixture.language_of("python");
    const rust = try fixture.language_of("rust");
    const function_too_long = try fixture.row("TS002");
    const settings_python = fixture.settings_at(.{ .language = python });
    const settings_rust = fixture.settings_at(.{ .language = rust });
    const severity_python = settings_python.severity[function_too_long];
    const severity_rust = settings_rust.severity[function_too_long];

    try std.testing.expectEqual(@as(?Severity, .@"error"), severity_python);
    try std.testing.expectEqual(@as(?Severity, null), severity_rust);
}

test "an unknown language is rejected" {
    var fixture: Fixture = undefined;

    try fixture.init();
    defer fixture.deinit();

    const complaint = try fixture.rejected("[language.cobol]\nline_length_max = 88\n");

    try std.testing.expectEqual(Problem.language_unknown, complaint.problem);
}

test "a per file ignore reads its codes" {
    var fixture: Fixture = undefined;

    try fixture.init();
    defer fixture.deinit();

    try fixture.accepted("[per-file-ignores]\n\"tests/*\" = [\"TS004\"]\n");

    const row = try fixture.row("TS004");

    try std.testing.expectEqual(@as(u32, 1), fixture.draft.file_ignores.count());
    try std.testing.expect(fixture.draft.file_ignores.get(0).codes.contains(row));
}

test "a required version clause is checked" {
    try std.testing.expect(try satisfies(&.{ .held = version, .requirement = ">=0.1" }));
    try std.testing.expect(try satisfies(&.{ .held = version, .requirement = ">=0.1, <9.0" }));
    try std.testing.expect(!try satisfies(&.{ .held = version, .requirement = ">=9.0" }));
    try std.testing.expect(try satisfies(&.{ .held = version, .requirement = "~=0.1" }));
}

test "an unsatisfied version is rejected" {
    var fixture: Fixture = undefined;

    try fixture.init();
    defer fixture.deinit();

    const complaint = try fixture.rejected("required_version = \">=9.0\"\n");

    try std.testing.expectEqual(Problem.version_unsupported, complaint.problem);
}

test "a per file ignore matches its paths and reads back its pattern" {
    var fixture: Fixture = undefined;

    try fixture.init();
    defer fixture.deinit();

    try fixture.accepted("[per-file-ignores]\n\"tests/*\" = [\"TS004\"]\n");

    var bit: CodeSet = .empty;

    bit.insert(try fixture.row("TS004"));

    try fixture.draft.file_ignore_add("docs/**", bit);

    var scope = fixture.static_allocator.freeze_scope();
    defer scope.leave();

    var patterns = fixture.draft.file_ignore_patterns();
    const first = patterns.next() orelse return error.TestUnexpectedResult;
    const second = patterns.next() orelse return error.TestUnexpectedResult;
    const rest = patterns.next();

    try std.testing.expectEqualStrings("tests/*", first.pattern);
    try std.testing.expectEqual(bit, first.codes);
    try std.testing.expectEqualStrings("docs/**", second.pattern);
    try std.testing.expect(rest == null);
    try std.testing.expectEqual(bit, fixture.draft.ignored_for("tests/a.py"));
    try std.testing.expectEqual(bit, fixture.draft.ignored_for("docs/guide/a.md"));
    try std.testing.expectEqual(CodeSet.empty, fixture.draft.ignored_for("src/a.py"));
}

test "the globs and the cache directory read back what was added" {
    var fixture: Fixture = undefined;

    try fixture.init();
    defer fixture.deinit();

    try fixture.accepted("exclude = [\"vendor/**\"]\ncache_dir = \".cache\"\n");
    try fixture.draft.glob_add("build/**", .exclude);
    try fixture.draft.glob_add("src/**", .include);

    const empty_glob = fixture.draft.glob_add("", .exclude);
    const zero_limit = fixture.draft.threshold_set("line_length_max", 0);
    const unknown_key = fixture.draft.threshold_set("nonsense", 3);

    try std.testing.expectError(error.ValueKind, empty_glob);
    try std.testing.expectError(error.ValueZero, zero_limit);
    try std.testing.expectError(error.KeyUnknown, unknown_key);
    try fixture.draft.threshold_set("line_length_max", 120);

    var excludes = fixture.draft.glob_patterns(.exclude);
    const vendor = excludes.next() orelse return error.TestUnexpectedResult;
    const build = excludes.next() orelse return error.TestUnexpectedResult;
    const excludes_rest = excludes.next();

    try std.testing.expectEqualStrings("vendor/**", vendor);
    try std.testing.expectEqualStrings("build/**", build);
    try std.testing.expect(excludes_rest == null);

    var includes = fixture.draft.glob_patterns(.include);
    const source = includes.next() orelse return error.TestUnexpectedResult;
    const includes_rest = includes.next();
    const cache = fixture.draft.cache_directory_path() orelse return error.TestUnexpectedResult;

    try std.testing.expectEqualStrings("src/**", source);
    try std.testing.expect(includes_rest == null);
    try std.testing.expectEqualStrings(".cache", cache);
    try std.testing.expectEqual(@as(u32, 120), fixture.draft.thresholds.line_length_max);
}

test "the parameter exempt types accumulate in both spellings and reach every language" {
    var fixture: Fixture = undefined;

    try fixture.init();
    defer fixture.deinit();

    try fixture.accepted("parameter_exempt_types = [\"CompanyRequest\"]\n");
    try fixture.accepted("parameter-exempt-types = [\"ApiKeyRequest\", \"HttpRequest\"]\n");

    const python = try fixture.language_of("python");
    const global = fixture.settings_at(.{ .language = null }).parameter_exempt_types;
    const scoped = fixture.settings_at(.{ .language = python }).parameter_exempt_types;

    try std.testing.expectEqual(@as(u32, 3), global.count());
    try std.testing.expectEqualStrings("CompanyRequest", global.at(0));
    try std.testing.expectEqualStrings("ApiKeyRequest", global.at(1));
    try std.testing.expectEqualStrings("HttpRequest", global.at(2));
    try std.testing.expect(scoped.contains("CompanyRequest"));
    try std.testing.expect(!scoped.contains("Request"));

    fixture.draft.clear();

    const cleared = fixture.settings_at(.{ .language = null }).parameter_exempt_types;

    try std.testing.expectEqual(@as(u32, 0), cleared.count());
}

test "the parameter exempt types refuse a value that is not a list of names" {
    var fixture: Fixture = undefined;

    try fixture.init();
    defer fixture.deinit();

    const scalar = try fixture.rejected("parameter_exempt_types = \"CompanyRequest\"\n");
    const number = try fixture.rejected("parameter_exempt_types = [1]\n");
    const blank = try fixture.rejected("parameter_exempt_types = [\"\"]\n");

    try std.testing.expectEqual(Problem.value_kind, scalar.problem);
    try std.testing.expectEqual(Problem.value_kind, number.problem);
    try std.testing.expectEqual(Problem.value_kind, blank.problem);
}

test "the later applicability wins and unfixable leaves the fixable set" {
    var fixture: Fixture = undefined;

    try fixture.init();
    defer fixture.deinit();

    try fixture.accepted("extend_safe_fixes = [\"TS031\"]\n" ++
        "extend_unsafe_fixes = [\"TS031\"]\n" ++
        "unfixable = [\"TS017\"]\n");

    const resolved = fixture.settings_at(.{ .language = null });
    const comment_form = try fixture.row("TS031");
    const check_return_value = try fixture.row("TS017");

    try std.testing.expect(resolved.unsafe_fixes.contains(comment_form));
    try std.testing.expect(!resolved.safe_fixes.contains(comment_form));
    try std.testing.expect(resolved.fixable.contains(comment_form));
    try std.testing.expect(!resolved.fixable.contains(check_return_value));
}

test "target version parses release names and rejects unknown values" {
    var fixture: Fixture = undefined;

    try fixture.init();
    defer fixture.deinit();

    try std.testing.expectEqual(@as(?PythonVersion, .py38), target_version_parse("py38"));
    try std.testing.expectEqual(@as(?PythonVersion, .py311), target_version_parse("PY311"));
    try std.testing.expectEqual(@as(?PythonVersion, .py312), target_version_parse("3.12"));
    try std.testing.expectEqual(@as(?PythonVersion, null), target_version_parse("py37"));
    try std.testing.expectEqual(@as(?PythonVersion, null), target_version_parse("3.16"));

    try std.testing.expectEqual(
        @as(?PythonVersion, .py39),
        python_requirement.version_lowest(">=3.9"),
    );

    try std.testing.expectEqual(
        @as(?PythonVersion, .py39),
        python_requirement.version_lowest(">3.9, <3.14"),
    );

    try std.testing.expectEqual(
        @as(?PythonVersion, .py39),
        python_requirement.version_lowest(">3.9"),
    );

    try std.testing.expectEqual(
        @as(?PythonVersion, .py310),
        python_requirement.version_lowest(">3.9, !=3.9.*"),
    );

    try std.testing.expectEqual(
        @as(?PythonVersion, .py39),
        python_requirement.version_lowest(">3.9.1"),
    );

    try std.testing.expectEqual(
        @as(?PythonVersion, .py311),
        python_requirement.version_lowest("==3.11.*"),
    );

    try std.testing.expectEqual(
        @as(?PythonVersion, .py39),
        python_requirement.version_lowest(">=3.8, !=3.8.*"),
    );

    try std.testing.expectEqual(
        @as(?PythonVersion, .py310),
        python_requirement.version_lowest(">=3.10.4"),
    );

    try std.testing.expectEqual(@as(?PythonVersion, null), python_requirement.version_lowest(""));
    try std.testing.expectEqual(null, python_requirement.version_lowest("bogus"));

    try fixture.accepted("target_version = \"py39\"\n");

    const resolved = fixture.settings_at(.{ .language = null });

    try std.testing.expectEqual(PythonVersion.py39, resolved.python_version);

    const bad_kind = try fixture.rejected("target_version = 39\n");
    const bad_value = try fixture.rejected("target_version = \"py37\"\n");

    try std.testing.expectEqual(Problem.value_kind, bad_kind.problem);
    try std.testing.expectEqual(Problem.target_version_unknown, bad_value.problem);
}

test "language table names top level and unknown keys accurately" {
    var fixture: Fixture = undefined;

    try fixture.init();
    defer fixture.deinit();

    const excluded = try fixture.rejected("[language.python]\nexclude = [\"vendor/**\"]\n");
    const generated = try fixture.rejected("[language.python]\nlint_generated = true\n");
    const fixable = try fixture.rejected("[language.python]\nfixable = [\"TS031\"]\n");
    const target = try fixture.rejected("[language.python]\ntarget_version = \"py39\"\n");
    const per_file = try fixture.rejected(
        "[language.python.per-file-ignores]\n\"a.py\" = [\"TS004\"]\n",
    );

    try std.testing.expectEqual(Problem.top_level_in_language, excluded.problem);
    try std.testing.expectEqual(Problem.top_level_in_language, generated.problem);
    try std.testing.expectEqual(Problem.top_level_in_language, fixable.problem);
    try std.testing.expectEqual(Problem.top_level_in_language, target.problem);
    try std.testing.expectEqual(Problem.top_level_in_language, per_file.problem);

    const unknown_string = try fixture.rejected("[language.python]\nnonsense = \"hi\"\n");

    try std.testing.expectEqual(Problem.key_unknown, unknown_string.problem);

    const unknown_zero = try fixture.rejected("[language.python]\nnonsense = 0\n");

    try std.testing.expectEqual(Problem.key_unknown, unknown_zero.problem);

    const bad_severity = try fixture.rejected("[language.python]\nseverity = \"error\"\n");

    try std.testing.expectEqual(Problem.value_kind, bad_severity.problem);

    const bad_limit = try fixture.rejected("[language.python]\nline_length_max = \"88\"\n");

    try std.testing.expectEqual(Problem.value_kind, bad_limit.problem);
}

test "mixed separator keys and non-string required_version are rejected" {
    var fixture: Fixture = undefined;

    try fixture.init();
    defer fixture.deinit();

    const mixed_top = try fixture.rejected("line_length-max = 50\n");
    const mixed_language = try fixture.rejected("[language.python]\nline_length-max = 50\n");
    const bad_request = try fixture.rejected("required_version = 1\n");

    try std.testing.expectEqual(Problem.key_unknown, mixed_top.problem);
    try std.testing.expectEqual(Problem.key_unknown, mixed_language.problem);
    try std.testing.expectEqual(Problem.value_kind, bad_request.problem);
}

test "per_file_ignores anchors slashed and dot-slashed globs to the config root" {
    var fixture: Fixture = undefined;

    try fixture.init();
    defer fixture.deinit();

    try fixture.accepted(
        "[per-file-ignores]\n" ++
            "\"./root.py\" = [\"TS001\"]\n" ++
            "\"/only\" = [\"TS002\"]\n" ++
            "\"sub/*.py\" = [\"TS003\"]\n" ++
            "\"anywhere.py\" = [\"TS004\"]\n",
    );

    fixture.draft.base_set("/work");
    fixture.draft.root_set("/work/proj");

    const ts001 = fixture.registry.index_of("TS001").?;
    const ts002 = fixture.registry.index_of("TS002").?;
    const ts003 = fixture.registry.index_of("TS003").?;

    try std.testing.expect(fixture.draft.ignored_for("proj/root.py").contains(ts001));
    try std.testing.expect(!fixture.draft.ignored_for("proj/sub/root.py").contains(ts001));
    try std.testing.expect(fixture.draft.ignored_for("proj/only/a.py").contains(ts002));
    try std.testing.expect(!fixture.draft.ignored_for("proj/other/only/a.py").contains(ts002));
    try std.testing.expect(fixture.draft.ignored_for("proj/sub/a.py").contains(ts003));
    try std.testing.expect(!fixture.draft.ignored_for("proj/other/sub/a.py").contains(ts003));

    const ts004 = fixture.registry.index_of("TS004").?;

    try std.testing.expect(fixture.draft.ignored_for("proj/deep/anywhere.py").contains(ts004));
}

test "extend_safe_fixes and extend_unsafe_fixes resolve by specificity and unsafe wins ties" {
    const cases = [_]struct {
        safe: []const u8,
        source: []const u8,
        unsafe: []const u8,
    }{
        .{
            .safe = "TS008",
            .source = "extend_safe_fixes = [\"TS0\"]\nextend_unsafe_fixes = [\"TS009\"]\n",
            .unsafe = "TS009",
        },
        .{
            .safe = "TS008",
            .source = "extend_unsafe_fixes = [\"TS009\"]\nextend_safe_fixes = [\"TS0\"]\n",
            .unsafe = "TS009",
        },
        .{
            .safe = "TS009",
            .source = "extend_unsafe_fixes = [\"TS0\"]\nextend_safe_fixes = [\"TS009\"]\n",
            .unsafe = "TS008",
        },
        .{
            .safe = "TS009",
            .source = "extend_safe_fixes = [\"TS009\"]\nextend_unsafe_fixes = [\"TS0\"]\n",
            .unsafe = "TS008",
        },
    };

    for (cases) |case| {
        var fixture: Fixture = undefined;

        try fixture.init();
        defer fixture.deinit();

        try fixture.accepted(case.source);

        const resolved = fixture.settings_at(.{ .language = null });
        const safe_row = try fixture.row(case.safe);
        const unsafe_row = try fixture.row(case.unsafe);

        try std.testing.expect(resolved.safe_fixes.contains(safe_row));
        try std.testing.expect(!resolved.unsafe_fixes.contains(safe_row));
        try std.testing.expect(resolved.unsafe_fixes.contains(unsafe_row));
        try std.testing.expect(!resolved.safe_fixes.contains(unsafe_row));
    }

    const ties = [_][]const u8{
        "extend_safe_fixes = [\"TS009\"]\nextend_unsafe_fixes = [\"TS009\"]\n",
        "extend_unsafe_fixes = [\"TS009\"]\nextend_safe_fixes = [\"TS009\"]\n",
    };

    for (ties) |source| {
        var fixture: Fixture = undefined;

        try fixture.init();
        defer fixture.deinit();

        try fixture.accepted(source);

        const resolved = fixture.settings_at(.{ .language = null });
        const ts009 = try fixture.row("TS009");

        try std.testing.expect(resolved.unsafe_fixes.contains(ts009));
        try std.testing.expect(!resolved.safe_fixes.contains(ts009));
    }
}

test "per_file_ignores keeps the inherited extend_per_file_ignores entries" {
    const base =
        \\[per_file_ignores]
        \\"a.py" = ["TS015"]
        \\
        \\[extend_per_file_ignores]
        \\"b.py" = ["TS015"]
        \\
    ;

    const children = [_]struct { ignores_c: bool, source: []const u8 }{
        .{ .ignores_c = true, .source = "[per_file_ignores]\n\"c.py\" = [\"TS015\"]\n" },
        .{ .ignores_c = false, .source = "[per_file_ignores]\n" },
    };

    for (children) |child| {
        var fixture: Fixture = undefined;

        try fixture.init();
        defer fixture.deinit();

        try fixture.accepted(base);
        try fixture.accepted(child.source);

        const ts015 = try fixture.row("TS015");
        const ignores_c = fixture.draft.ignored_for("c.py").contains(ts015);

        try std.testing.expect(!fixture.draft.ignored_for("a.py").contains(ts015));
        try std.testing.expect(fixture.draft.ignored_for("b.py").contains(ts015));
        try std.testing.expectEqual(child.ignores_c, ignores_c);
    }
}

test "per_file_ignores replaces inherited entries while extend_per_file_ignores keeps them" {
    var replaced: Fixture = undefined;

    try replaced.init();
    defer replaced.deinit();

    try replaced.accepted("[per_file_ignores]\n\"a.py\" = [\"TS015\"]\n");
    try replaced.accepted("[per_file_ignores]\n\"b.py\" = [\"TS015\"]\n");

    const ts015 = try replaced.row("TS015");

    try std.testing.expect(!replaced.draft.ignored_for("a.py").contains(ts015));
    try std.testing.expect(replaced.draft.ignored_for("b.py").contains(ts015));

    var extended: Fixture = undefined;

    try extended.init();
    defer extended.deinit();

    try extended.accepted("[per_file_ignores]\n\"a.py\" = [\"TS015\"]\n");
    try extended.accepted("[extend_per_file_ignores]\n\"b.py\" = [\"TS015\"]\n");

    try std.testing.expect(extended.draft.ignored_for("a.py").contains(ts015));
    try std.testing.expect(extended.draft.ignored_for("b.py").contains(ts015));
}
