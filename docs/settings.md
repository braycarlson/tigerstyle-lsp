# Settings

Every key is accepted in `snake_case` and `kebab-case`.

## `assertions_per_function_min`

The minimum average number of assertions per function in a file.

Default: `2`

```toml
assertions_per_function_min = 2
```

## `cache_dir`

The directory of the cache. The cache lists the files that have no findings.

Default: `.tigerstyle_cache`

```toml
cache_dir = ".tigerstyle_cache"
```

## `declaration_distance_max`

The maximum number of statements between a declaration and its first use.

Default: `5`

```toml
declaration_distance_max = 5
```

## `else_if_chain_max`

The maximum number of branches in an else-if chain.

Default: `3`

```toml
else_if_chain_max = 3
```

## `exclude`

The glob patterns of the files to skip. They replace the default patterns.

```toml
exclude = ["vendor/**"]
```

## `extend`

The path of a configuration file to inherit from. The settings of that file are applied first. A relative pattern is resolved against the directory of the file that declares it.

```toml
extend = "../tigerstyle.toml"
```

## `extend_exclude`

The glob patterns of additional files to skip.

```toml
extend_exclude = ["corpus/**"]
```

## `extend_fixable`

Additional rules whose fixes can be applied, besides the rules in fixable.

```toml
extend_fixable = ["TS031"]
```

## `extend_include`

The glob patterns of additional files to lint, besides the files in include. Only files with the extension of a supported language are read.

```toml
extend_include = ["scripts/**"]
```

## `extend_per_file_ignores`

Additional rules to ignore in specific files, besides the rules in per_file_ignores.

```toml
[extend-per-file-ignores]
"tests/*" = ["TS004"]
```

## `extend_safe_fixes`

Additional rules whose fixes are treated as safe. If a rule matches both extend_safe_fixes and extend_unsafe_fixes, the more specific selector is used. If both are equally specific, extend_unsafe_fixes is used.

```toml
extend_safe_fixes = ["TS031"]
```

## `extend_select`

Additional rules to enable, besides the default set.

```toml
extend_select = ["TS032", "TS037"]
```

## `extend_unsafe_fixes`

Additional rules whose fixes are treated as unsafe. If a rule matches both extend_safe_fixes and extend_unsafe_fixes, the more specific selector is used. If both are equally specific, extend_unsafe_fixes is used.

```toml
extend_unsafe_fixes = ["TS017"]
```

## `fixable`

The rules whose fixes can be applied. They replace the default set.

```toml
fixable = ["TS031"]
```

## `force_exclude`

Apply the exclude patterns to paths that are passed on the command line. The language server always applies them to the documents of the project.

Default: `false`

```toml
force_exclude = true
```

## `function_lines_max`

The maximum number of lines in a function.

Default: `70`

```toml
function_lines_max = 70
```

## `ignore`

The rules to disable. If a rule also matches select or extend_select, the more specific selector is used. If both are equally specific, the rule is disabled. A select in a child configuration, in a language block or on the command line clears the inherited ignore entries.

```toml
ignore = ["TS042"]
```

## `include`

The glob patterns of the files to lint. They replace the default patterns. Only files with the extension of a supported language are read: cjs, cts, go, js, jsx, mjs, mts, odin, py, pyi, pyw, rs, ts, tsx and zig.

```toml
include = ["src/**"]
```

## `language`

The settings for one language. You can override the limits, the severities, select, extend_select and ignore. A limit on the command line overrides both the top-level value and the value for the language.

```toml
[language.python]
line_length_max = 88
```

## `line_length_max`

The maximum number of columns in a line.

Default: `100`

```toml
line_length_max = 100
```

## `lint_generated`

Lint generated files and minified JavaScript files.

Default: `false`

```toml
lint_generated = true
```

## `nesting_depth_max`

The maximum nesting depth of a block in a function.

Default: `4`

```toml
nesting_depth_max = 4
```

## `parameter_exempt_types`

The parameter types that TS022 does not report. Use it for types that are validated by the code that creates them.

```toml
parameter_exempt_types = ["CompanyRequest"]
```

## `parameters_max`

The maximum number of parameters of a function.

Default: `7`

```toml
parameters_max = 7
```

## `per_file_ignores`

The rules to ignore in specific files. The entries replace the per_file_ignores entries of an extended configuration. Its extend_per_file_ignores entries remain in effect.

```toml
[per-file-ignores]
"tests/*" = ["TS004"]
```

## `preview`

Enable the rules that are in preview.

Default: `false`

```toml
preview = true
```

## `required_version`

The versions of tigerstyle-lsp that this configuration supports. The value contains up to 16 clauses, separated by commas, and the version must satisfy all of them. A clause is a version with an optional operator: ==, !=, <, <=, >, >=, ~=, ^ or =. An equality check compares only the parts that you write. For example, ==1.2 matches 1.2.3. The operators == and != also accept a wildcard at the end, such as ==0.1.*. An invalid clause is rejected.

```toml
required_version = ">=0.1"
```

## `respect_gitignore`

Skip the files that are ignored by the nearest .gitignore file.

Default: `true`

```toml
respect_gitignore = false
```

## `select`

The rules to enable. They replace the default set.

```toml
select = ["ALL"]
```

## `severity`

The severity of individual rules.

```toml
[severity]
TS002 = "error"
```

## `target_version`

The Python version that is used to parse and format Python files, from py38 to py315. The forms 3.8 to 3.15 are also accepted. If it is not set, the version is read from project.requires-python in the nearest pyproject.toml file. If that is not set either, files are parsed as py315 and formatted for py310.

Default: `py315`

```toml
target_version = "py312"
```

## `unfixable`

The rules whose fixes are not applied. If a rule also matches fixable or extend_fixable, the more specific selector is used. If both are equally specific, the fix is not applied. A fixable in a child configuration or on the command line clears the inherited unfixable entries.

```toml
unfixable = ["TS017"]
```

