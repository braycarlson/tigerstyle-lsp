# Traceability

This page lists the principles of TigerStyle and NASA's Power of Ten, and the rules that check them. If a principle cannot be checked, the reason is listed instead.

The principles are from [`TIGER_STYLE.md` at commit `97c7a8ef3852`](https://github.com/tigerbeetle/tigerbeetle/blob/97c7a8ef385270ebe0e1b75959d3d21d134629df/docs/TIGER_STYLE.md) and "The Power of 10: Rules for Developing Safety-Critical Code" by Gerard J. Holzmann, IEEE Computer 39(6), June 2006, pages 95 to 97. The documentation of each rule in `docs/rules/` contains the exact quotation.

## NASA P10

| Rule | Principle | Checked by | Limitations |
|---|---|---|---|
| 1 | Do not use `goto`. | TS021 | Only Go has a `goto` statement. |
| 1 | Do not use `setjmp` or `longjmp`. | TS052 | The rule reports the equivalent in each language, such as `recover()` in Go and `catch_unwind` in Rust. |
| 1 | Do not use direct or indirect recursion. | TS001 | A cycle between files is not detected. |
| 2 | Give each loop a fixed upper bound. | TS006 | |
| 2 | Prove that a non-terminating loop cannot terminate. | TS006 | A loop such as `while (true)` is reported, unless an assertion identifies it as the event loop. |
| 3 | Do not allocate memory after initialization. | TS016, TS056 | |
| 4 | Limit a function to about 60 lines. | TS002 | The default limit is 70 lines, which is the limit in TigerStyle. |
| 5 | Use at least two assertions per function on average. | TS004 | A `fmt` method in a Rust trait implementation is not counted. |
| 5 | Do not use assertions with side effects. | TS036 | |
| 5 | Use a Boolean test in each assertion. | | The type of the expression is not available. |
| 5 | Recover when an assertion fails. | | TigerStyle requires the program to crash instead, and TS052 reports the recovery. |
| 5 | Do not use an assertion that cannot fail. | TS049 | TS004 does not count these assertions. |
| 5 | Verify the parameters, return values and loop invariants. | TS022, TS026 | A loop invariant does not have its own syntax. |
| 6 | Declare data at the smallest possible scope. | TS005, TS011, TS013, TS043 | |
| 7 | Check the return value of each function, or discard it explicitly. | TS009, TS010, TS017, TS028 | A comment does not suppress the finding. Use a `tigerstyle-ignore` directive. |
| 7 | Verify the parameters in each function. | TS022 | |
| 8 | Limit the preprocessor to includes and simple macros. | TS018 | Only Rust is checked. The other languages do not have textual macros. |
| 8 | Limit conditional compilation. | TS035 | |
| 9 | Do not use more than one level of dereferencing. | TS019, TS051 | |
| 9 | Do not hide a dereference in a macro or typedef. | TS018, TS019 | |
| 9 | Do not use function pointers. | | TigerStyle allows callbacks. |
| 10 | Compile with all warnings enabled, and without any warnings. | TS020 | The compiler options are not in the source file. |
| 10 | Pass a static analyzer without any warnings. | TS007, TS020 | The configuration of the analyzer is not in the source file. |

## TigerStyle

### Safety

| Principle | Checked by | Limitations |
|---|---|---|
| Use only simple, explicit control flow. | TS008, TS021, TS023, TS039 | |
| Do not use recursion. | TS001 | |
| Use only a minimum of excellent abstractions. | | This is a design decision. |
| Give all loops and queues a fixed upper bound. | TS006, TS056 | |
| Assert that a loop cannot terminate if this is intended. | TS006 | |
| Use explicitly-sized types such as `u32`, and avoid `usize`. | TS027 | A value that is only used as an index is not reported. |
| Crash when an assertion fails. | TS052 | |
| Assert the arguments, return values and invariants. | TS004, TS022, TS026 | An invariant does not have its own syntax. |
| Use at least two assertions per function on average. | TS004 | |
| Assert a property in two places. | | The related assertions cannot be identified. |
| Use an assertion that is always true to document a surprising condition. | TS049 | The rule is disabled by default because it reports this type of assertion. |
| Split compound assertions. | TS024 | |
| Use a single-line `if` to assert an implication. | TS047 | |
| Assert the relationships between constants. | | The missing assertion cannot be identified. |
| Assert what you expect and what you do not expect. | TS038 | Only the form of the condition is checked. |
| Test with valid and invalid data. | | The test data is not analyzed. |
| Allocate all memory at startup. | TS016 | |
| Declare variables at the smallest possible scope. | TS005, TS011, TS013, TS043 | |
| Limit a function to 70 lines. | TS002 | |
| Use few parameters and a simple return type. | TS003, TS041 | |
| Centralize control flow, and keep helper functions pure. | TS014, TS015 | The rules only report functions without a name and nested functions. |
| Enable all compiler warnings. | TS020, TS050 | The compiler options are not in the source file. |
| Do not react directly to external events. | | This is a design decision. |
| Split compound conditions and `else if` chains. | TS023, TS039 | |
| Consider whether an `if` needs an `else`. | TS038, TS058 | A single `if` without an `else` is not reported. |
| State invariants positively. | TS038 | |
| Handle all errors. | TS009, TS010, TS017, TS028 | |
| Explain why the code was written. | TS031 | Only the form of a comment is checked. |
| Pass options explicitly to library functions. | TS053 | |

### Performance

| Principle | Checked by | Limitations |
|---|---|---|
| Estimate the use of network, disk, memory and CPU during the design. | | The design is not in the source file. |
| Process items in batches. | | This is a design decision. |
| Move hot loops into separate functions. | | A hot loop can only be identified with a profiler. |

### Naming

| Principle | Checked by | Limitations |
|---|---|---|
| Choose accurate nouns and verbs. | TS015 | The rule only reports functions without a name. |
| Use `snake_case` for functions, variables and files. | TS032 | |
| Do not abbreviate names. | TS037 | Names that are defined by a Rust trait or a base class are not reported. |
| Use long options in scripts, such as `--force`. | TS060 | Only command arguments in source files are checked. |
| Capitalize acronyms, such as `VSRState`. | TS042 | |
| Put units and qualifiers last, such as `latency_ms_max`. | TS025 | |
| Choose names that have a meaning, such as `arena` instead of `allocator`. | | The meaning of a name cannot be checked. |
| Choose related names of the same length. | | The related names cannot be identified. |
| Add the name of the caller to a helper or callback. | TS057 | Only callbacks are checked. |
| Put callbacks last in the parameter list. | TS034 | |
| Put `main` first. | TS048 | |
| Order a struct by fields, types and methods. | TS044 | |
| Move a complex nested type to the top level. | | The complexity of a type is not defined. |
| Sort alphabetically if there is no better order. | | The preferred order cannot be identified. |
| Do not use a name with more than one meaning. | | The meaning of a name cannot be checked. |
| Prefer a noun to an adjective or participle. | | The part of speech cannot be identified. |
| Use an options struct if the arguments can be mixed up. | TS033 | |
| Name an argument that can be `null`. | TS063 | Functions from external packages are not checked. |
| Pass dependencies by position, from general to specific. | | The order cannot be identified. |
| Write descriptive commit messages. | | Commit messages are not analyzed. |
| Write comments as complete sentences. | TS031 | |

### Cache Invalidation

| Principle | Checked by | Limitations |
|---|---|---|
| Do not duplicate or alias variables. | TS045 | |
| Pass arguments that are larger than 16 bytes as `*const`. | TS059 | The size of a type from another file is not known. |
| Construct large structs in place. | | The size of a struct is not always known. |
| Declare a variable close to where it is used. | TS043 | |
| Use simple return types. | TS041 | |
| Do not suspend a function before it is complete. | TS054 | |
| Do not leave a buffer partially written. | | This can only be detected at runtime. |
| Group the allocation and deallocation of a resource. | TS046 | |

### Off-By-One Errors

| Principle | Checked by | Limitations |
|---|---|---|
| Treat `index`, `count` and `size` as different types. | TS025 | Only the names are checked. |
| Show the intent of a division, such as `@divExact` or `div_ceil`. | TS040 | |

### Style by the Numbers

| Principle | Checked by | Limitations |
|---|---|---|
| Run `zig fmt`. | | Use `tigerstyle-lsp format` to format the files. |
| Indent with four spaces. | TS029 | |
| Limit a line to 100 columns. | TS012 | |
| Add a trailing comma to a wrapped list. | TS055 | |
| Add braces to an `if` that does not fit on a single line. | TS030 | |

### Dependencies and Tooling

| Principle | Checked by | Limitations |
|---|---|---|
| Do not use dependencies other than the toolchain. | | The package manifest is not analyzed. |
| Use a small set of tools, and write scripts in the language of the project. | | The tools of a project are not analyzed. |
