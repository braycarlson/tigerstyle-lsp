const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const toml = @import("toml");
const catalog = @import("../rules.zig").catalog;
const Draft = @import("draft.zig");
const Limits = @import("../limits.zig");
const Setting = scylla.config.Setting;

pub const options = [_]Setting{
    .{
        .default = "2",
        .description = "The minimum average number of assertions per function in a file.",
        .example = "assertions_per_function_min = 2",
        .kind = .integer,
        .name = "assertions_per_function_min",
    },
    .{
        .default = ".tigerstyle_cache",
        .description = "The directory of the cache. The cache lists the files that have no " ++
            "findings.",
        .example = "cache_dir = \".tigerstyle_cache\"",
        .kind = .text,
        .name = "cache_dir",
    },
    .{
        .default = "5",
        .description = "The maximum number of statements between a declaration and its first use.",
        .example = "declaration_distance_max = 5",
        .kind = .integer,
        .name = "declaration_distance_max",
    },
    .{
        .default = "3",
        .description = "The maximum number of branches in an else-if chain.",
        .example = "else_if_chain_max = 3",
        .kind = .integer,
        .name = "else_if_chain_max",
    },
    .{
        .default = "",
        .description = "The glob patterns of the files to skip. They replace the default patterns.",
        .example = "exclude = [\"vendor/**\"]",
        .kind = .strings,
        .name = "exclude",
    },
    .{
        .default = "",
        .description = "The path of a configuration file to inherit from. The settings of that " ++
            "file are applied first. A relative pattern is resolved against the directory of " ++
            "the file that declares it.",
        .example = "extend = \"../tigerstyle.toml\"",
        .kind = .text,
        .name = "extend",
    },
    .{
        .default = "",
        .description = "The glob patterns of additional files to skip.",
        .example = "extend_exclude = [\"corpus/**\"]",
        .kind = .strings,
        .name = "extend_exclude",
    },
    .{
        .default = "",
        .description = "Additional rules whose fixes can be applied, besides the rules in fixable.",
        .example = "extend_fixable = [\"TS031\"]",
        .kind = .strings,
        .name = "extend_fixable",
    },
    .{
        .default = "",
        .description = "The glob patterns of additional files to lint, besides the files in " ++
            "include. Only files with the extension of a supported language are read.",
        .example = "extend_include = [\"scripts/**\"]",
        .kind = .strings,
        .name = "extend_include",
    },
    .{
        .default = "",
        .description = "Additional rules to ignore in specific files, besides the rules in " ++
            "per_file_ignores.",
        .example = "[extend-per-file-ignores]\n\"tests/*\" = [\"TS004\"]",
        .kind = .map,
        .name = "extend_per_file_ignores",
    },
    .{
        .default = "",
        .description = "Additional rules whose fixes are treated as safe. If a rule matches " ++
            "both extend_safe_fixes and extend_unsafe_fixes, the more specific selector is " ++
            "used. If both are equally specific, extend_unsafe_fixes is used.",
        .example = "extend_safe_fixes = [\"TS031\"]",
        .kind = .strings,
        .name = "extend_safe_fixes",
    },
    .{
        .default = "",
        .description = "Additional rules to enable, besides the default set.",
        .example = "extend_select = [\"TS032\", \"TS037\"]",
        .kind = .strings,
        .name = "extend_select",
    },
    .{
        .default = "",
        .description = "Additional rules whose fixes are treated as unsafe. If a rule matches " ++
            "both extend_safe_fixes and extend_unsafe_fixes, the more specific selector is " ++
            "used. If both are equally specific, extend_unsafe_fixes is used.",
        .example = "extend_unsafe_fixes = [\"TS017\"]",
        .kind = .strings,
        .name = "extend_unsafe_fixes",
    },
    .{
        .default = "",
        .description = "The rules whose fixes can be applied. They replace the default set.",
        .example = "fixable = [\"TS031\"]",
        .kind = .strings,
        .name = "fixable",
    },
    .{
        .default = "false",
        .description = "Apply the exclude patterns to paths that are passed on the command " ++
            "line. The language server always applies them to the documents of the project.",
        .example = "force_exclude = true",
        .kind = .boolean,
        .name = "force_exclude",
    },
    .{
        .default = "70",
        .description = "The maximum number of lines in a function.",
        .example = "function_lines_max = 70",
        .kind = .integer,
        .name = "function_lines_max",
    },
    .{
        .default = "",
        .description = "The rules to disable. If a rule also matches select or extend_select, " ++
            "the more specific selector is used. If both are equally specific, the rule is " ++
            "disabled. A select in a child configuration, in a language block or on the command " ++
            "line clears the inherited ignore entries.",
        .example = "ignore = [\"TS042\"]",
        .kind = .strings,
        .name = "ignore",
    },
    .{
        .default = "",
        .description = "The glob patterns of the files to lint. They replace the default " ++
            "patterns. Only files with the extension of a supported language are read: cjs, " ++
            "cts, go, js, jsx, mjs, mts, odin, py, pyi, pyw, rs, ts, tsx and zig.",
        .example = "include = [\"src/**\"]",
        .kind = .strings,
        .name = "include",
    },
    .{
        .default = "",
        .description = "The settings for one language. You can override the limits, the " ++
            "severities, select, extend_select and ignore. A limit on the command line " ++
            "overrides both the top-level value and the value for the language.",
        .example = "[language.python]\nline_length_max = 88",
        .kind = .map,
        .name = "language",
    },
    .{
        .default = "100",
        .description = "The maximum number of columns in a line.",
        .example = "line_length_max = 100",
        .kind = .integer,
        .name = "line_length_max",
    },
    .{
        .default = "false",
        .description = "Lint generated files and minified JavaScript files.",
        .example = "lint_generated = true",
        .kind = .boolean,
        .name = "lint_generated",
    },
    .{
        .default = "4",
        .description = "The maximum nesting depth of a block in a function.",
        .example = "nesting_depth_max = 4",
        .kind = .integer,
        .name = "nesting_depth_max",
    },
    .{
        .default = "",
        .description = "The parameter types that TS022 does not report. Use it for types that " ++
            "are validated by the code that creates them.",
        .example = "parameter_exempt_types = [\"CompanyRequest\"]",
        .kind = .strings,
        .name = "parameter_exempt_types",
    },
    .{
        .default = "7",
        .description = "The maximum number of parameters of a function.",
        .example = "parameters_max = 7",
        .kind = .integer,
        .name = "parameters_max",
    },
    .{
        .default = "",
        .description = "The rules to ignore in specific files. The entries replace the " ++
            "per_file_ignores entries of an extended configuration. Its extend_per_file_ignores " ++
            "entries remain in effect.",
        .example = "[per-file-ignores]\n\"tests/*\" = [\"TS004\"]",
        .kind = .map,
        .name = "per_file_ignores",
    },
    .{
        .default = "false",
        .description = "Enable the rules that are in preview.",
        .example = "preview = true",
        .kind = .boolean,
        .name = "preview",
    },
    .{
        .default = "",
        .description = "The versions of tigerstyle-lsp that this configuration supports. The " ++
            "value contains up to 16 clauses, separated by commas, and the version must satisfy " ++
            "all of them. A clause is a version with an optional operator: ==, !=, <, <=, >, " ++
            ">=, ~=, ^ or =. An equality check compares only the parts that you write. For " ++
            "example, ==1.2 matches 1.2.3. The operators == and != also accept a wildcard at " ++
            "the end, such as ==0.1.*. An invalid clause is rejected.",
        .example = "required_version = \">=0.1\"",
        .kind = .text,
        .name = "required_version",
    },
    .{
        .default = "true",
        .description = "Skip the files that are ignored by the nearest .gitignore file.",
        .example = "respect_gitignore = false",
        .kind = .boolean,
        .name = "respect_gitignore",
    },
    .{
        .default = "",
        .description = "The rules to enable. They replace the default set.",
        .example = "select = [\"ALL\"]",
        .kind = .strings,
        .name = "select",
    },
    .{
        .default = "",
        .description = "The severity of individual rules.",
        .example = "[severity]\nTS002 = \"error\"",
        .kind = .map,
        .name = "severity",
    },
    .{
        .default = "py315",
        .description = "The Python version that is used to parse and format Python files, from " ++
            "py38 to py315. The forms 3.8 to 3.15 are also accepted. If it is not set, the " ++
            "version is read from project.requires-python in the nearest pyproject.toml file. " ++
            "If that is not set either, files are parsed as py315 and formatted for py310.",
        .example = "target_version = \"py312\"",
        .kind = .text,
        .name = "target_version",
    },
    .{
        .default = "",
        .description = "The rules whose fixes are not applied. If a rule also matches fixable " ++
            "or extend_fixable, the more specific selector is used. If both are equally " ++
            "specific, the fix is not applied. A fixable in a child configuration or on the " ++
            "command line clears the inherited unfixable entries.",
        .example = "unfixable = [\"TS017\"]",
        .kind = .strings,
        .name = "unfixable",
    },
};

const example_bytes_max = 64;

comptime {
    for (options) |option| {
        assert(option.name.len <= scylla.limits.config_name_bytes_max);
        assert(option.example.len < example_bytes_max);
    }
}

test "the options are sorted and named once" {
    for (options, 0..) |option, index| {
        try std.testing.expect(option.description.len > 0);
        try std.testing.expect(option.example.len > 0);

        if (index == 0) continue;

        try std.testing.expect(std.mem.lessThan(u8, options[index - 1].name, option.name));
    }
}

const TestDocument = toml.DocumentType(.{
    .line_count_max = null,
    .node_count_max = 64,
    .text_bytes_max = 256,
});

test "every option is accepted by the parser" {
    const gpa = std.testing.allocator;
    var registry = try catalog.registry_initialize(gpa);
    defer registry.deinit(gpa);

    var draft: Draft = try .init(gpa, Limits.default.draft());
    defer draft.deinit(gpa);

    var document: TestDocument = undefined;

    for (options) |option| {
        var buffer: [example_bytes_max]u8 = undefined;
        const source = try std.mem.print(&buffer, "{s}\n", .{option.example});

        draft.clear();

        try document.parse(source, .{ .version = .v1_1 });
        try draft.apply(&document.base, &registry);
    }
}
