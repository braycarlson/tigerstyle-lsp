const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const conventions_module = @import("../linter.zig").Conventions;
const directives = @import("directives.zig");
const line_deletions = @import("line_deletions.zig");
const Analysis = @import("analysis.zig");
const CodeTokens = @import("../linter.zig").CodeTokens;
const Context = @import("context.zig");
const Diagnostics = scylla.Diagnostics;
const Document = @import("../linter.zig").Document;
const Enclosures = @import("enclosures.zig");
const Grammar = @import("../linter.zig").Grammar;
const MacroOpeners = @import("macro_openers.zig");
const NestingLevels = @import("nesting_levels.zig");
const Fixes = scylla.Fixes;
const Frames = @import("frames.zig");
const Fronts = scylla.Fronts;
const FunctionEffects = @import("function_effects.zig");
const Imports = @import("../linter.zig").Imports;
const Index = scylla.LineIndex;
const Indexes = @import("indexes.zig");
const Language = scylla.Language;
const Limits = @import("../limits.zig");
const Pairs = scylla.Brackets;
const Regions = scylla.suppress.Regions;
const Registry = scylla.rule.Registry;
const Rules = @import("../rules.zig");
const Settings = @import("../linter.zig").Settings;
const Sink = scylla.rule.Sink;
const Span = scylla.Span;
const StaticAllocator = scylla.StaticAllocator;
const Tables = scylla.Calls;
const Token = scylla.Token;
const TokenIndex = scylla.TokenIndex;
const classify = @import("classify.zig");

pub const Findings = struct {
    diagnostics: Diagnostics,

    pub fn deinit(findings: *Findings) void {
        findings.diagnostics.deinit(std.testing.allocator);
        findings.* = undefined;
    }

    pub fn contains(findings: *const Findings, text: []const u8) bool {
        assert(text.len > 0);

        for (0..findings.count()) |index| {
            if (std.mem.eql(u8, findings.message(@intCast(index)), text)) return true;
        }

        return false;
    }

    pub fn count(findings: *const Findings) u32 {
        return findings.diagnostics.count();
    }

    pub fn empty(findings: *const Findings) bool {
        return findings.diagnostics.empty();
    }

    pub fn message(findings: *const Findings, index: u32) []const u8 {
        assert(index < findings.count());

        const row = &findings.diagnostics.slice()[index];

        return findings.diagnostics.message_of(row);
    }

    pub fn span(findings: *const Findings, index: u32) Span {
        assert(index < findings.count());

        return findings.diagnostics.slice()[index].span;
    }

    fn expect_messages(findings: *const Findings, expected: []const []const u8) !void {
        assert(expected.len <= std.math.maxInt(u32));

        const equal = equal: {
            if (findings.count() != expected.len) break :equal false;

            for (expected, 0..) |text, index| {
                if (!std.mem.eql(u8, findings.message(@intCast(index)), text)) break :equal false;
            }

            break :equal true;
        };

        if (equal) return;

        findings.print();
        std.debug.print("expected {d} findings:\n", .{expected.len});

        for (expected) |text| std.debug.print("  {s}\n", .{text});

        return error.TestUnexpectedFindings;
    }

    pub fn print(findings: *const Findings) void {
        std.debug.print("found {d} findings:\n", .{findings.count()});

        for (0..findings.count()) |index| {
            const at = findings.span(@intCast(index));

            std.debug.print("  {d}..{d} {s}\n", .{
                at.offset,
                at.end(),
                findings.message(@intCast(index)),
            });
        }
    }
};

const Harness = struct {
    code_tokens: CodeTokens,
    comments: scylla.ArrayType(Span),
    enclosures: Enclosures,
    expectation_aliases: classify.ExpectationAliases,
    fixes: Fixes,
    frames: Frames,
    fronts: *Fronts,
    function_effects: FunctionEffects,
    imports: ?*Imports,
    indexes: Indexes,
    language: Language,
    lines: Index,
    macro_openers: MacroOpeners,
    nesting_levels: NestingLevels,
    flavor: scylla.SourceType.Flavor,
    pairs: Pairs,
    path: []const u8,
    registry: Registry,
    settings: *const Settings,
    suppressions: Regions,
    tables: Tables,
    token_index: TokenIndex,
    tokens: scylla.ArrayType(Token),

    fn init(
        harness: *Harness,
        gpa: std.mem.Allocator,
        language: Language,
        source_bytes_max: u32,
        options: struct { rule: ?*const scylla.Rule },
    ) !void {
        assert(language.lexes());
        assert(source_bytes_max > 0);
        if (options.rule) |present| assert(present.code.len > 0);

        harness.language = language;
        harness.flavor = .plain;
        harness.imports = null;
        harness.path = "";
        harness.settings = &settings;
        harness.code_tokens = try .init(gpa, limits.front.token_count_max);
        harness.comments = try .init(gpa, limits.front.token_count_max);
        harness.enclosures = try .init(gpa, limits.front.node_count_max);

        harness.fixes = try .init(gpa, .{
            .edit_count_max = limits.fix_edit_count_max,
            .fix_count_max = limits.diagnostic_count_max,
            .text_bytes_max = limits.diagnostic_bytes_max,
        });

        harness.frames = try .init(gpa, limits.front.node_count_max);
        harness.fronts = try gpa.create(Fronts);

        try harness.fronts.init(gpa, &limits.front, .initOne(language), &Analysis.front_options);
        harness.function_effects = try .init(gpa, limits.function_count_max);
        try harness.indexes.init(gpa, &limits.front);
        harness.lines = try .init(gpa, source_bytes_max + 1);
        harness.macro_openers = try .init(gpa);
        harness.nesting_levels = try .init(gpa, limits.front.node_count_max);
        harness.pairs = try .init(gpa, limits.front.token_count_max);
        harness.registry = try .init(gpa, 1);

        if (options.rule) |held| harness.registry.register(held);

        harness.suppressions = try .init(gpa, limits.suppression_count_max);

        try harness.tables.init(gpa, .{
            .edge_count_max = limits.call_edge_count_max,
            .function_count_max = limits.function_count_max,
            .node_count_max = limits.front.node_count_max,
        });

        harness.token_index = try .init(gpa, limits.front.token_count_max);
        harness.tokens = try .init(gpa, limits.front.token_count_max);
    }

    fn deinit(harness: *Harness, gpa: std.mem.Allocator) void {
        harness.code_tokens.deinit(gpa);
        harness.comments.deinit(gpa);
        harness.enclosures.deinit(gpa);
        harness.fixes.deinit(gpa);
        harness.frames.deinit(gpa);
        harness.fronts.deinit(gpa);
        gpa.destroy(harness.fronts);
        harness.indexes.deinit(gpa);
        harness.function_effects.deinit(gpa);
        harness.lines.deinit(gpa);
        harness.macro_openers.deinit(gpa);
        harness.nesting_levels.deinit(gpa);
        harness.pairs.deinit(gpa);
        harness.registry.deinit(gpa);
        harness.suppressions.deinit(gpa);
        harness.tables.deinit(gpa);
        harness.token_index.deinit(gpa);
        harness.tokens.deinit(gpa);
        harness.* = undefined;
    }

    fn context_built(harness: *Harness, source: []const u8) !Context {
        assert(source.len > 0);
        assert(source.len <= std.math.maxInt(u32));

        try harness.lines.build(source);

        const source_type: scylla.SourceType = .{
            .flavor = harness.flavor,
            .language = harness.language,
        };

        const front = try harness.fronts.parse(source_type, source);

        harness.tokens.clear();
        harness.tokens.push_slice(front.tokens());
        classify.vocabulary_bound(front, source, harness.tokens.slice());

        const stream = harness.tokens.const_slice();

        assert(stream.len == front.tokens().len);

        try harness.pairs.build(harness.language, source, stream);

        const conventions = conventions_module.of_language(harness.language);

        harness.tables.build(front, &conventions.returns());
        harness.enclosures.build(front, &harness.lines, source);
        harness.frames.reset(front);
        harness.function_effects.reset();
        harness.macro_openers.build(stream, conventions);
        harness.code_tokens.build(front.tokens());
        harness.token_index.build(stream);
        harness.expectation_aliases = .of(harness.language, source, front.bindings());
        harness.indexes.reset();
        harness.nesting_levels.reset(front);

        return .{
            .code_tokens = harness.code_tokens.slice(),
            .conventions = conventions,
            .domain_index = &harness.indexes.domain_index,
            .enclosures = &harness.enclosures,
            .expectation_aliases = &harness.expectation_aliases,
            .frames = &harness.frames,
            .front = front,
            .function_effects = &harness.function_effects,
            .grammar = Grammar.of(harness.language),
            .imports = harness.imports,
            .indexes = &harness.indexes,
            .lines = &harness.lines,
            .macro_openers = &harness.macro_openers,
            .named_nodes = &harness.indexes.named_nodes,
            .nesting_levels = &harness.nesting_levels,
            .pairs = &harness.pairs,
            .path = harness.path,
            .registry = &harness.registry,
            .settings = harness.settings,
            .source = source,
            .tables = &harness.tables,
            .token_index = &harness.token_index,
            .tokens = stream,
        };
    }

    fn run(
        harness: *Harness,
        comptime module: type,
        source: []const u8,
        diagnostics: *Diagnostics,
    ) !Context {
        assert(source.len > 0);
        assert(source.len <= std.math.maxInt(u32));

        const context = try harness.context_built(source);

        directives.scan(&harness.suppressions, &context, &harness.comments);
        harness.fixes.clear();

        var sink = Sink.init(&.{
            .applicability = null,
            .code = module.rule.code,
            .diagnostics = diagnostics,
            .file = scylla.FileID.of(0),
            .fixable = true,
            .fixes = &harness.fixes,
            .lines = &harness.lines,
            .rule_index = 0,
            .severity = module.rule.severity,
            .suppressions = &harness.suppressions,
        });

        module.run(&context, &sink);

        return context;
    }
};

pub const Growth = struct {
    code: []const u8,
    count: u32,
    language: Language,
    path: []const u8,
    source_of: *const fn (gpa: std.mem.Allocator, count: u32) anyerror![]u8,
};

pub const Imported = struct {
    imports: *Imports,
    path: []const u8,
};

pub const Project = struct {
    expected: []const [2]u32,
    files: []const ProjectFile,
    name: []const u8,
    source: []const u8,
};

pub const ProjectFile = struct {
    data: []const u8,
    name: []const u8,
};

pub const Steps = struct { first: []const u8, last: []const u8, next: []const u8 };

const Analyzed = struct {
    imported: ?Imported = null,
    path: []const u8 = "",
    settings: *const Settings,
};

const Pass = union(enum) {
    converged,
    fixed: []u8,
};

pub const Fixture = struct {
    context: Context,
    harness: Harness,
    scope: StaticAllocator.FreezeScope,
    static_allocator: StaticAllocator,

    pub fn init(fixture: *Fixture, language: Language, source: []const u8) !void {
        assert(language.lexes());
        assert(source.len <= std.math.maxInt(u32));

        fixture.static_allocator = .init(std.testing.allocator);
        errdefer fixture.static_allocator.deinit();

        const gpa = fixture.static_allocator.allocator();

        try fixture.harness.init(gpa, language, @intCast(source.len), .{ .rule = null });
        errdefer fixture.harness.deinit(gpa);

        fixture.scope = fixture.static_allocator.freeze_scope();
        errdefer fixture.scope.leave();

        fixture.context = try fixture.harness.context_built(source);

        assert(fixture.context.source.len == source.len);
    }

    pub fn deinit(fixture: *Fixture) void {
        const gpa = fixture.static_allocator.allocator();

        assert(fixture.context.source.len <= std.math.maxInt(u32));

        fixture.scope.leave();
        fixture.harness.deinit(gpa);
        fixture.static_allocator.deinit();
        fixture.* = undefined;
    }
};

pub const limits: Limits = limits: {
    var held = Limits.default;

    held.diagnostic_count_max = 64;
    held.front.node_count_max = 1_024;
    held.front.token_count_max = 4_096;

    break :limits held;
};

const diagnostics_capacity: Diagnostics.Capacity = .{
    .related_count_max = limits.diagnostic_count_max,
    .row_count_max = limits.diagnostic_count_max,
    .text_bytes_max = limits.diagnostic_bytes_max,
};

pub const settings: Settings = settings: {
    var held = Settings.default;

    held.rules = .of_bits(std.math.maxInt(u128));

    break :settings held;
};

const growth_attempt_count_max: u32 = 5;
const growth_factor: u32 = 4;
const growth_ratio_max: u32 = 8;
const growth_run_count: u32 = 2;

pub const stub_source = "from typing import Final, type_check_only\n\nSP: Final = 0x20\n\n\n" ++
    "class Element:\n    previousSibling: Element | None\n" ++
    "    def setIdAttributeNS(self, namespaceURI: str, localName: str) -> None: ...\n" ++
    "    def coords(self, tagOrId: str, /) -> list[float]: ...\n" ++
    "    def shorten(self, opt_str: str, max_lines: int) -> str: ...\n" ++
    "    def wrap(self, obj: object, max_width: int, /) -> str: ...\n\n\n" ++
    "@type_check_only\nclass _AbiInfo:\n    debug: bool\n";

pub fn analyze(comptime module: type, language: Language, source: []const u8) !Findings {
    assert(language.lexes());
    assert(source.len > 0);
    assert(source.len <= std.math.maxInt(u32));

    return analyze_of(module, .of(language), source, &.{ .settings = &settings });
}

pub fn analyze_at(
    comptime module: type,
    language: Language,
    options: *const struct { path: []const u8, source: []const u8 },
) !Findings {
    assert(language.lexes());
    assert(options.path.len > 0);
    assert(options.source.len > 0);
    assert(options.source.len <= std.math.maxInt(u32));

    return analyze_of(
        module,
        .of(language),
        options.source,
        &.{ .path = options.path, .settings = &settings },
    );
}

pub fn analyze_imported(
    comptime module: type,
    source: []const u8,
    imported: *const Imported,
) !Findings {
    assert(source.len > 0);
    assert(imported.path.len > 0);

    const analyzed: Analyzed = .{ .imported = imported.*, .settings = &settings };

    return analyze_of(module, .of(.zig), source, &analyzed);
}

pub fn analyze_settled(
    comptime module: type,
    language: Language,
    source: []const u8,
    held: *const Settings,
) !Findings {
    assert(language.lexes());
    assert(source.len > 0);
    assert(source.len <= std.math.maxInt(u32));

    return analyze_of(module, .of(language), source, &.{ .settings = held });
}

pub fn analyze_stub(comptime module: type, source: []const u8) !Findings {
    assert(source.len > 0);

    const source_type: scylla.SourceType = .{ .flavor = .stub, .language = .python };

    return analyze_of(module, source_type, source, &.{ .settings = &settings });
}

pub fn analyze_tsx(comptime module: type, source: []const u8) !Findings {
    assert(source.len > 0);

    const source_type: scylla.SourceType = .{ .flavor = .tsx, .language = .typescript };
    const analyzed: Analyzed = .{ .path = "view.tsx", .settings = &settings };

    return analyze_of(module, source_type, source, &analyzed);
}

fn analyze_of(
    comptime module: type,
    source_type: scylla.SourceType,
    source: []const u8,
    analyzed: *const Analyzed,
) !Findings {
    comptime assert(@hasDecl(module, "rule"));
    comptime assert(@hasDecl(module, "run"));
    assert(source.len > 0);
    assert(source.len <= std.math.maxInt(u32));

    const held = analyzed.settings;

    assert(source_type.valid());
    assert(held.thresholds.validate());

    var static_allocator: StaticAllocator = .init(std.testing.allocator);
    defer static_allocator.deinit();

    const gpa = static_allocator.allocator();
    var harness: Harness = undefined;

    try harness.init(
        gpa,
        source_type.language,
        @intCast(source.len),
        .{ .rule = &module.rule },
    );

    defer harness.deinit(gpa);

    harness.flavor = source_type.flavor;
    harness.path = analyzed.path;
    harness.settings = held;

    if (analyzed.imported) |imported| {
        harness.imports = imported.imports;
        harness.path = imported.path;
    }

    var findings: Findings = .{
        .diagnostics = try .init(std.testing.allocator, diagnostics_capacity),
    };

    errdefer findings.deinit();

    var scope = static_allocator.freeze_scope();
    defer scope.leave();

    _ = try harness.run(module, source, &findings.diagnostics);

    return findings;
}

pub fn expect_stub_names(
    comptime module: type,
    source: []const u8,
    names: []const []const u8,
) !void {
    assert(source.len > 0);
    assert(names.len <= std.math.maxInt(u32));

    var findings = try analyze_stub(module, source);
    defer findings.deinit();

    if (findings.count() != names.len) findings.print();

    try std.testing.expectEqual(names.len, findings.count());

    for (names, 0..) |name, index| {
        const span = findings.span(@intCast(index));

        try std.testing.expectEqualStrings(name, source[span.offset..span.end()]);
    }
}

pub fn expect_findings(
    comptime module: type,
    language: Language,
    source: []const u8,
    expected: []const []const u8,
) !void {
    assert(language.lexes());
    assert(source.len > 0);
    assert(expected.len <= std.math.maxInt(u32));

    var findings = try analyze(module, language, source);
    defer findings.deinit();

    try findings.expect_messages(expected);
}

pub fn expect_quiet(comptime module: type, language: Language, source: []const u8) !void {
    assert(language.lexes());
    assert(source.len > 0);

    try expect_findings(module, language, source, &.{});
}

pub fn expect_mangled_alike(comptime module: type, source: []const u8, count: u32) !void {
    assert(source.len > 0);
    assert(source.len <= std.math.maxInt(u32));
    assert(count <= source.len);

    const gpa = std.testing.allocator;
    const plain = try std.mem.replaceOwned(u8, gpa, source, "class A", "class _");
    defer gpa.free(plain);

    assert(plain.len == source.len);
    assert(!std.mem.eql(u8, plain, source));

    var expected = try analyze(module, .python, plain);
    defer expected.deinit();

    var findings = try analyze(module, .python, source);
    defer findings.deinit();

    const equal = equal: {
        if (expected.count() != count) break :equal false;
        if (findings.count() != count) break :equal false;

        for (0..count) |position| {
            const index: u32 = @intCast(position);
            const message = findings.message(index);
            if (!std.meta.eql(expected.span(index), findings.span(index))) break :equal false;
            if (!std.mem.eql(u8, expected.message(index), message)) break :equal false;
        }

        break :equal true;
    };

    if (equal) return;

    std.debug.print("{s}without private name mangling, ", .{source});
    expected.print();
    std.debug.print("with private name mangling, ", .{});
    findings.print();

    return error.TestUnexpectedFindings;
}

pub fn expect_spans(
    comptime module: type,
    language: Language,
    source: []const u8,
    expected: []const [2]u32,
) !void {
    assert(language.lexes());
    assert(source.len > 0);
    assert(expected.len <= std.math.maxInt(u32));

    var findings = try analyze(module, language, source);
    defer findings.deinit();

    const equal = equal: {
        if (findings.count() != expected.len) break :equal false;

        for (expected, 0..) |pair, index| {
            const at = findings.span(@intCast(index));
            if (at.offset != pair[0]) break :equal false;
            if (at.end() != pair[1]) break :equal false;
        }

        break :equal true;
    };

    if (equal) return;

    findings.print();

    return error.TestUnexpectedSpans;
}

pub fn expect_linear(growth: *const Growth) !void {
    assert(growth.count > 0);
    assert(growth.language.lexes());

    const gpa = std.testing.allocator;
    var rules: Rules = try .init(gpa);
    defer rules.deinit(gpa);

    var analysis: Analysis = undefined;

    try analysis.init(gpa, std.testing.io, &Limits.default.analysis());
    defer analysis.deinit(gpa);

    var document: Document = try .init(gpa, &Limits.default.document());
    defer document.deinit(gpa);

    var selected: Settings = .default;

    selected.rules = .empty;
    selected.rules.insert(rules.registry.index_of(growth.code).?);

    const counts = [_]u32{ growth.count, growth.count * growth_factor };
    var elapsed: [counts.len]u64 = @splat(std.math.maxInt(u64));

    for (0..growth_attempt_count_max) |_| {
        for (counts, &elapsed) |count, *shortest| {
            const source = try growth.source_of(gpa, count);
            defer gpa.free(source);

            for (0..growth_run_count) |_| {
                document.reset();

                try document.file.uri_set(growth.path);
                try document.file.text_replace(source);

                document.state.language = growth.language;

                const clock: scylla.timing.Clock = .fine(std.testing.io);

                analysis.run(document.entry(), &rules, &selected);
                shortest.* = @min(shortest.*, clock.nanoseconds());

                try std.testing.expect(!analysis.rejected);
            }
        }

        if (elapsed[1] <= elapsed[0] * growth_ratio_max) return;
    }

    std.debug.print(
        "{s} {t}: {d} ns for {d} and {d} ns for {d}\n",
        .{ growth.code, growth.language, elapsed[0], counts[0], elapsed[1], counts[1] },
    );

    return error.TestUnexpectedGrowth;
}

pub fn expect_project_anchors(
    comptime module: type,
    language: Language,
    project: *const Project,
) !void {
    assert(language.lexes());
    assert(project.source.len > 0);

    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{ .iterate = false });
    defer temporary.cleanup();

    for (project.files) |file| {
        if (std.Io.Dir.path.dirname(file.name)) |directory| {
            try temporary.dir.createDirPath(io, directory);
        }

        try temporary.dir.writeFile(io, .{ .sub_path = file.name, .data = file.data });
    }

    const path = try std.Io.Dir.path.join(gpa, &.{
        std.testing.TmpDir.parent_dir_path,
        &temporary.sub_path,
        project.name,
    });

    defer gpa.free(path);

    var imports: Imports = undefined;

    try imports.init(gpa, io, &Imports.test_capacity);
    defer imports.deinit(gpa);

    var findings = try analyze_of(module, .of(language), project.source, &.{
        .imported = .{ .imports = &imports, .path = path },
        .settings = &settings,
    });

    defer findings.deinit();

    if (findings.count() != project.expected.len) {
        findings.print();

        return error.TestUnexpectedAnchors;
    }

    for (project.expected, 0..) |pair, index| {
        const anchor = anchor_of(project.source, findings.span(@intCast(index)).offset);

        try std.testing.expectEqual(pair[0], anchor[0]);
        try std.testing.expectEqual(pair[1], anchor[1]);
    }
}

pub fn expect_anchors(
    comptime module: type,
    language: Language,
    source: []const u8,
    expected: []const [2]u32,
) !void {
    assert(language.lexes());
    assert(source.len > 0);
    assert(expected.len <= std.math.maxInt(u32));

    var findings = try analyze(module, language, source);
    defer findings.deinit();

    if (findings.count() != expected.len) {
        findings.print();

        return error.TestUnexpectedAnchors;
    }

    for (expected, 0..) |pair, index| {
        const anchor = anchor_of(source, findings.span(@intCast(index)).offset);

        try std.testing.expectEqual(pair[0], anchor[0]);
        try std.testing.expectEqual(pair[1], anchor[1]);
    }
}

fn anchor_of(source: []const u8, offset: u32) [2]u32 {
    assert(offset <= source.len);

    var line: u32 = 1;
    var column: u32 = 1;

    for (source[0..offset]) |byte| {
        if (byte == '\n') {
            line += 1;
            column = 1;

            continue;
        }

        if (byte & 0xc0 != 0x80) column += 1;
    }

    return .{ line, column };
}

pub fn expect_fixed(
    comptime module: type,
    language: Language,
    options: *const struct { expected: []const u8, source: []const u8 },
    minimum: scylla.Fixes.Applicability,
) !void {
    assert(language.lexes());
    assert(options.source.len > 0);
    assert(minimum != .display_only);

    const gpa = std.testing.allocator;
    const fixed = try fixed_of(module, language, options.source, minimum);
    defer gpa.free(fixed);

    try std.testing.expectEqualStrings(options.expected, fixed);
}

fn fixed_of(
    comptime module: type,
    language: Language,
    source: []const u8,
    minimum: scylla.Fixes.Applicability,
) ![]u8 {
    assert(language.lexes());
    assert(source.len > 0);
    assert(minimum != .display_only);

    const gpa = std.testing.allocator;
    var current = try std.testing.allocator.dupe(u8, source);
    errdefer gpa.free(current);

    for (0..limits.fix_pass_count_max) |_| {
        const next = switch (try fixed_pass(module, language, current, minimum)) {
            .converged => break,
            .fixed => |fixed| fixed,
        };

        gpa.free(current);
        current = next;
    }

    return current;
}

pub fn fixed_once(
    comptime module: type,
    language: Language,
    source: []const u8,
    minimum: scylla.Fixes.Applicability,
) ![]u8 {
    assert(language.lexes());
    assert(source.len > 0);
    assert(minimum != .display_only);

    return switch (try fixed_pass(module, language, source, minimum)) {
        .converged => try std.testing.allocator.dupe(u8, source),
        .fixed => |fixed| fixed,
    };
}

pub fn source_in_steps(gpa: std.mem.Allocator, count: u32, comptime steps: Steps) ![]u8 {
    assert(count > 0);
    assert(steps.first.len > 0);

    var source: std.ArrayList(u8) = .empty;
    errdefer source.deinit(gpa);

    try source.appendSlice(gpa, steps.first);

    for (1..count + 1) |index| {
        try source.print(gpa, steps.next, .{ .before = index - 1, .index = index });
    }

    try source.print(gpa, steps.last, .{ .count = count });

    return source.toOwnedSlice(gpa);
}

fn fixed_pass(
    comptime module: type,
    language: Language,
    source: []const u8,
    minimum: scylla.Fixes.Applicability,
) !Pass {
    assert(language.lexes());
    assert(source.len > 0);
    assert(minimum != .display_only);

    const gpa = std.testing.allocator;
    const target_bytes_max: u32 = @intCast(source.len * 2 + 4_096);
    var harness: Harness = undefined;

    try harness.init(gpa, language, target_bytes_max, .{ .rule = &module.rule });
    defer harness.deinit(gpa);

    var diagnostics: Diagnostics = try .init(gpa, diagnostics_capacity);
    defer diagnostics.deinit(gpa);

    var target: scylla.Buffer = try .init(gpa, target_bytes_max);
    defer target.deinit(gpa);

    const context = try harness.run(module, source, &diagnostics);

    diagnostics.sort();
    line_deletions.separate(&context, &diagnostics, &harness.fixes);

    const applied = harness.fixes.apply(&target, source, minimum) catch |err| switch (err) {
        error.EditsExhausted, error.TargetExhausted, error.TextExhausted => return .converged,
    };

    if (applied == 0) return .converged;
    return .{ .fixed = try std.testing.allocator.dupe(u8, target.const_slice()) };
}

fn lines_of(gpa: std.mem.Allocator, source: []const u8) !Index {
    assert(source.len < std.math.maxInt(u32));

    var lines: Index = try .init(gpa, @as(u32, @intCast(source.len)) + 1);
    errdefer lines.deinit(gpa);

    try lines.build(source);

    assert(lines.count() > 0);

    return lines;
}
