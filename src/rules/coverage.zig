const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const catalog = @import("catalog.zig");
const languages = @import("../linter.zig").languages;
const Language = scylla.Language;
const Registry = scylla.rule.Registry;

const Gap = struct {
    code: []const u8,
    language: Language,
    reason: []const u8,
    support: Support,
};

const Problem = enum {
    language_unregistered,
    reason_empty,
    rule_unregistered,
};

const Support = enum {
    inapplicable,
    unimplemented,

    pub fn text(support: Support) []const u8 {
        const result: []const u8 = switch (support) {
            .inapplicable => "Inapplicable",
            .unimplemented => "Unimplemented",
        };

        assert(result.len > 0);
        assert(std.ascii.isUpper(result[0]));

        return result;
    }
};

const Violation = struct {
    gap_index: u32,
    problem: Problem,
};

pub const gaps = [_]Gap{
    .{
        .code = "TS007",
        .language = .go,
        .reason = "Go cannot evaluate source text at runtime. plugin.Open loads a compiled " ++
            "shared object.",
        .support = .inapplicable,
    },
    .{
        .code = "TS007",
        .language = .odin,
        .reason = "Odin cannot evaluate source text at runtime. core:dynlib loads a compiled " ++
            "shared library.",
        .support = .inapplicable,
    },
    .{
        .code = "TS007",
        .language = .rust,
        .reason = "Rust cannot evaluate source text at runtime. Crates such as libloading load " ++
            "a compiled shared library.",
        .support = .inapplicable,
    },
    .{
        .code = "TS007",
        .language = .zig,
        .reason = "Zig cannot evaluate source text at runtime. std.DynLib.open loads a compiled " ++
            "shared library.",
        .support = .inapplicable,
    },
    .{
        .code = "TS009",
        .language = .go,
        .reason = "Go does not have exception handlers.",
        .support = .inapplicable,
    },
    .{
        .code = "TS009",
        .language = .javascript,
        .reason = "A catch clause in JavaScript cannot name the type of the exception.",
        .support = .inapplicable,
    },
    .{
        .code = "TS009",
        .language = .odin,
        .reason = "Odin does not have exception handlers. A procedure returns an error value.",
        .support = .inapplicable,
    },
    .{
        .code = "TS009",
        .language = .rust,
        .reason = "Rust does not have exception handlers.",
        .support = .inapplicable,
    },
    .{
        .code = "TS009",
        .language = .typescript,
        .reason = "A catch clause in TypeScript cannot name the type of the exception.",
        .support = .inapplicable,
    },
    .{
        .code = "TS009",
        .language = .zig,
        .reason = "Zig does not have exception handlers. A function returns an error union.",
        .support = .inapplicable,
    },
    .{
        .code = "TS010",
        .language = .go,
        .reason = "Go does not have exception handlers.",
        .support = .inapplicable,
    },
    .{
        .code = "TS010",
        .language = .odin,
        .reason = "Odin does not have exception handlers.",
        .support = .inapplicable,
    },
    .{
        .code = "TS010",
        .language = .rust,
        .reason = "Rust does not have exception handlers.",
        .support = .inapplicable,
    },
    .{
        .code = "TS010",
        .language = .zig,
        .reason = "Zig does not have exception handlers.",
        .support = .inapplicable,
    },
    .{
        .code = "TS011",
        .language = .odin,
        .reason = "Odin does not have wildcard imports. An import binds one package name.",
        .support = .inapplicable,
    },
    .{
        .code = "TS011",
        .language = .zig,
        .reason = "Zig does not have wildcard imports. @import returns one value.",
        .support = .inapplicable,
    },
    .{
        .code = "TS013",
        .language = .go,
        .reason = "Go does not have a global statement.",
        .support = .inapplicable,
    },
    .{
        .code = "TS013",
        .language = .odin,
        .reason = "Odin does not have a global statement.",
        .support = .inapplicable,
    },
    .{
        .code = "TS013",
        .language = .rust,
        .reason = "Rust does not have a global statement.",
        .support = .inapplicable,
    },
    .{
        .code = "TS013",
        .language = .zig,
        .reason = "Zig does not have a global statement.",
        .support = .inapplicable,
    },
    .{
        .code = "TS014",
        .language = .go,
        .reason = "Go does not have nested named functions. A function literal is reported by " ++
            "TS015.",
        .support = .inapplicable,
    },
    .{
        .code = "TS014",
        .language = .zig,
        .reason = "Zig does not have nested functions. A function can only be declared in a " ++
            "container, such as a struct.",
        .support = .inapplicable,
    },
    .{
        .code = "TS015",
        .language = .zig,
        .reason = "Zig does not have anonymous functions. In `struct { fn lessThan(...) ... " ++
            "}.lessThan`, the struct is anonymous but the function has a name. TigerBeetle uses " ++
            "this form for comparators.",
        .support = .inapplicable,
    },
    .{
        .code = "TS018",
        .language = .go,
        .reason = "Go does not have macros. A go:generate comment runs a program.",
        .support = .inapplicable,
    },
    .{
        .code = "TS018",
        .language = .javascript,
        .reason = "JavaScript does not have macros.",
        .support = .inapplicable,
    },
    .{
        .code = "TS018",
        .language = .odin,
        .reason = "Odin does not have macros. A directive is an instruction for the compiler.",
        .support = .inapplicable,
    },
    .{
        .code = "TS018",
        .language = .python,
        .reason = "Python does not have macros. A decorator is a function call.",
        .support = .inapplicable,
    },
    .{
        .code = "TS018",
        .language = .typescript,
        .reason = "TypeScript does not have macros.",
        .support = .inapplicable,
    },
    .{
        .code = "TS018",
        .language = .zig,
        .reason = "Zig does not have macros. It evaluates code at compile time instead.",
        .support = .inapplicable,
    },
    .{
        .code = "TS019",
        .language = .javascript,
        .reason = "JavaScript does not have pointer types. The FFI pointers of Deno and Bun are " ++
            "not checked.",
        .support = .inapplicable,
    },
    .{
        .code = "TS019",
        .language = .typescript,
        .reason = "TypeScript does not have pointer types. The FFI pointers of Deno and Bun are " ++
            "not checked.",
        .support = .inapplicable,
    },
    .{
        .code = "TS021",
        .language = .javascript,
        .reason = "JavaScript does not have a goto statement. A label can only be used with " ++
            "break and continue.",
        .support = .inapplicable,
    },
    .{
        .code = "TS021",
        .language = .odin,
        .reason = "Odin does not have a goto statement. A label can only be used with break and " ++
            "continue.",
        .support = .inapplicable,
    },
    .{
        .code = "TS021",
        .language = .python,
        .reason = "Python does not have a goto statement or labels.",
        .support = .inapplicable,
    },
    .{
        .code = "TS021",
        .language = .rust,
        .reason = "Rust does not have a goto statement. A label can only be used with break and " ++
            "continue in the block or loop that it names.",
        .support = .inapplicable,
    },
    .{
        .code = "TS021",
        .language = .typescript,
        .reason = "TypeScript does not have a goto statement. A label can only be used with " ++
            "break and continue.",
        .support = .inapplicable,
    },
    .{
        .code = "TS021",
        .language = .zig,
        .reason = "Zig does not have a goto statement. A label can only be used with break and " ++
            "continue in the block, loop or switch that it names.",
        .support = .inapplicable,
    },
    .{
        .code = "TS027",
        .language = .javascript,
        .reason = "JavaScript does not have integer types with a fixed size. A number is a " ++
            "64-bit float and a bigint has arbitrary precision.",
        .support = .inapplicable,
    },
    .{
        .code = "TS027",
        .language = .python,
        .reason = "Python does not have integer types with a fixed size. An integer has " ++
            "arbitrary precision.",
        .support = .inapplicable,
    },
    .{
        .code = "TS027",
        .language = .typescript,
        .reason = "TypeScript does not have integer types with a fixed size. A number is a " ++
            "64-bit float and a bigint has arbitrary precision.",
        .support = .inapplicable,
    },
    .{
        .code = "TS028",
        .language = .python,
        .reason = "Python reports errors with exceptions. Exception handlers are checked by " ++
            "TS009 and TS010.",
        .support = .inapplicable,
    },
    .{
        .code = "TS030",
        .language = .go,
        .reason = "Go requires braces around the body of an if statement.",
        .support = .inapplicable,
    },
    .{
        .code = "TS030",
        .language = .odin,
        .reason = "In Odin, a body without braces must follow do on the same line.",
        .support = .inapplicable,
    },
    .{
        .code = "TS030",
        .language = .python,
        .reason = "Python uses indentation instead of braces.",
        .support = .inapplicable,
    },
    .{
        .code = "TS030",
        .language = .rust,
        .reason = "Rust requires braces around the body of an if expression.",
        .support = .inapplicable,
    },
    .{
        .code = "TS033",
        .language = .javascript,
        .reason = "JavaScript does not have type annotations. JSDoc comments are not read.",
        .support = .inapplicable,
    },
    .{
        .code = "TS035",
        .language = .javascript,
        .reason = "JavaScript does not have conditional compilation. Constants such as __DEV__ " ++
            "or process.env.NODE_ENV are replaced by the bundler.",
        .support = .inapplicable,
    },
    .{
        .code = "TS035",
        .language = .python,
        .reason = "Python does not have conditional compilation. A check of the platform or the " ++
            "version is evaluated at runtime.",
        .support = .inapplicable,
    },
    .{
        .code = "TS035",
        .language = .typescript,
        .reason = "TypeScript does not have conditional compilation. Constants such as __DEV__ " ++
            "or process.env.NODE_ENV are replaced by the bundler.",
        .support = .inapplicable,
    },
    .{
        .code = "TS040",
        .language = .go,
        .reason = "The Go standard library does not have functions for integer division with " ++
            "explicit rounding.",
        .support = .inapplicable,
    },
    .{
        .code = "TS040",
        .language = .javascript,
        .reason = "The / operator is a floating-point division for numbers. The linter does not " ++
            "infer types and cannot recognize a division of BigInt values.",
        .support = .inapplicable,
    },
    .{
        .code = "TS040",
        .language = .python,
        .reason = "The // operator already specifies the rounding. The / operator is a " ++
            "floating-point division.",
        .support = .inapplicable,
    },
    .{
        .code = "TS040",
        .language = .typescript,
        .reason = "The / operator is a floating-point division for numbers. The linter does not " ++
            "infer types and cannot recognize a division of BigInt values.",
        .support = .inapplicable,
    },
    .{
        .code = "TS041",
        .language = .javascript,
        .reason = "JavaScript does not have type annotations. JSDoc comments are not read.",
        .support = .inapplicable,
    },
    .{
        .code = "TS044",
        .language = .go,
        .reason = "A Go struct contains only fields. Its methods are declared outside the struct.",
        .support = .inapplicable,
    },
    .{
        .code = "TS044",
        .language = .odin,
        .reason = "An Odin struct contains only fields. Its procedures are declared outside the " ++
            "struct.",
        .support = .inapplicable,
    },
    .{
        .code = "TS046",
        .language = .javascript,
        .reason = "JavaScript does not have a defer statement. Memory is released by the " ++
            "garbage collector.",
        .support = .inapplicable,
    },
    .{
        .code = "TS046",
        .language = .python,
        .reason = "Python does not have a defer statement. Memory is released by reference " ++
            "counting.",
        .support = .inapplicable,
    },
    .{
        .code = "TS046",
        .language = .rust,
        .reason = "Rust does not have a defer statement. Memory is released when its owner is " ++
            "dropped.",
        .support = .inapplicable,
    },
    .{
        .code = "TS046",
        .language = .typescript,
        .reason = "TypeScript does not have a defer statement. Memory is released by the " ++
            "garbage collector.",
        .support = .inapplicable,
    },
    .{
        .code = "TS051",
        .language = .javascript,
        .reason = "JavaScript does not have pointer types.",
        .support = .inapplicable,
    },
    .{
        .code = "TS051",
        .language = .python,
        .reason = "Python does not have pointer types.",
        .support = .inapplicable,
    },
    .{
        .code = "TS051",
        .language = .typescript,
        .reason = "TypeScript does not have pointer types.",
        .support = .inapplicable,
    },
    .{
        .code = "TS052",
        .language = .odin,
        .reason = "Odin cannot recover from a panic. The process terminates after a failed " ++
            "assertion.",
        .support = .inapplicable,
    },
    .{
        .code = "TS052",
        .language = .zig,
        .reason = "Zig cannot recover from a panic. The panic handler does not return.",
        .support = .inapplicable,
    },
    .{
        .code = "TS054",
        .language = .go,
        .reason = "A Go function does not have suspension points. A goroutine that waits does " ++
            "not return to its caller.",
        .support = .inapplicable,
    },
    .{
        .code = "TS054",
        .language = .odin,
        .reason = "An Odin procedure does not have suspension points.",
        .support = .inapplicable,
    },
    .{
        .code = "TS055",
        .language = .go,
        .reason = "Go requires the trailing comma if the closing delimiter is on its own line.",
        .support = .inapplicable,
    },
    .{
        .code = "TS056",
        .language = .go,
        .reason = "A Go channel always has a fixed capacity.",
        .support = .inapplicable,
    },
    .{
        .code = "TS056",
        .language = .javascript,
        .reason = "JavaScript does not have a queue type. An array that is used as a queue is " ++
            "reported by TS016.",
        .support = .inapplicable,
    },
    .{
        .code = "TS056",
        .language = .typescript,
        .reason = "TypeScript does not have a queue type. An array that is used as a queue is " ++
            "reported by TS016.",
        .support = .inapplicable,
    },
    .{
        .code = "TS059",
        .language = .go,
        .reason = "The limit of 16 bytes does not apply to Go.",
        .support = .inapplicable,
    },
    .{
        .code = "TS059",
        .language = .javascript,
        .reason = "JavaScript does not copy objects when they are passed to a function.",
        .support = .inapplicable,
    },
    .{
        .code = "TS059",
        .language = .odin,
        .reason = "Odin passes large parameters by pointer.",
        .support = .inapplicable,
    },
    .{
        .code = "TS059",
        .language = .python,
        .reason = "Python does not copy objects when they are passed to a function.",
        .support = .inapplicable,
    },
    .{
        .code = "TS059",
        .language = .rust,
        .reason = "The limit of 16 bytes does not apply to Rust.",
        .support = .inapplicable,
    },
    .{
        .code = "TS059",
        .language = .typescript,
        .reason = "TypeScript does not copy objects when they are passed to a function.",
        .support = .inapplicable,
    },
    .{
        .code = "TS061",
        .language = .go,
        .reason = "Django is a Python framework.",
        .support = .inapplicable,
    },
    .{
        .code = "TS061",
        .language = .javascript,
        .reason = "Django is a Python framework.",
        .support = .inapplicable,
    },
    .{
        .code = "TS061",
        .language = .odin,
        .reason = "Django is a Python framework.",
        .support = .inapplicable,
    },
    .{
        .code = "TS061",
        .language = .rust,
        .reason = "Django is a Python framework.",
        .support = .inapplicable,
    },
    .{
        .code = "TS061",
        .language = .typescript,
        .reason = "Django is a Python framework.",
        .support = .inapplicable,
    },
    .{
        .code = "TS061",
        .language = .zig,
        .reason = "Django is a Python framework.",
        .support = .inapplicable,
    },
    .{
        .code = "TS062",
        .language = .go,
        .reason = "Django is a Python framework.",
        .support = .inapplicable,
    },
    .{
        .code = "TS062",
        .language = .javascript,
        .reason = "Django is a Python framework.",
        .support = .inapplicable,
    },
    .{
        .code = "TS062",
        .language = .odin,
        .reason = "Django is a Python framework.",
        .support = .inapplicable,
    },
    .{
        .code = "TS062",
        .language = .rust,
        .reason = "Django is a Python framework.",
        .support = .inapplicable,
    },
    .{
        .code = "TS062",
        .language = .typescript,
        .reason = "Django is a Python framework.",
        .support = .inapplicable,
    },
    .{
        .code = "TS062",
        .language = .zig,
        .reason = "Django is a Python framework.",
        .support = .inapplicable,
    },
};

pub fn gap_of(code: []const u8, language: Language) ?*const Gap {
    assert(code.len > 0);

    for (&gaps) |*gap| {
        if (gap.language != language) continue;
        if (!std.mem.eql(u8, gap.code, code)) continue;

        assert(gap.reason.len > 0);

        return gap;
    }

    return null;
}

pub fn language_mask(code: []const u8) u64 {
    assert(code.len > 0);

    var mask: u64 = 0;

    for (languages.linted) |language| {
        if (gap_of(code, language) == null) mask |= @as(u64, 1) << languages.bit(language);
    }

    assert(@popCount(mask) <= languages.linted.len);

    return mask;
}

fn validate(registry: *const Registry) u32 {
    assert(registry.count() > 0);

    const checked = validated(&gaps, registry);

    assert(checked == gaps.len);

    return checked;
}

fn validated(table: []const Gap, registry: *const Registry) u32 {
    assert(table.len > 0);
    assert(violation_of(table, registry) == null);

    return @intCast(table.len);
}

fn violation_of(table: []const Gap, registry: *const Registry) ?Violation {
    assert(table.len > 0);
    assert(registry.count() > 0);

    for (table, 0..) |*gap, gap_index| {
        const problem = problem_of(gap, registry) orelse continue;

        return .{ .gap_index = @intCast(gap_index), .problem = problem };
    }

    return null;
}

fn problem_of(gap: *const Gap, registry: *const Registry) ?Problem {
    const rule = registry.find(gap.code) orelse return .rule_unregistered;

    assert(std.mem.eql(u8, rule.code, gap.code));

    if (!languages.linted_set.contains(gap.language)) return .language_unregistered;
    if (gap.reason.len == 0) return .reason_empty;
    return null;
}

test "every gap names a registered rule and language" {
    var registry = try catalog.registry_initialize(std.testing.allocator);
    defer registry.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(u32, gaps.len), validate(&registry));
    try std.testing.expect(gaps.len > 0);
}

test "every gap is named once" {
    for (gaps, 0..) |gap, index| {
        for (gaps[0..index]) |earlier| {
            if (earlier.language != gap.language) continue;

            try std.testing.expect(!std.mem.eql(u8, earlier.code, gap.code));
        }
    }
}

test language_mask {
    const mask = language_mask("TS007");
    var every_language: u64 = 0;

    for (languages.linted) |language| every_language |= @as(u64, 1) << languages.bit(language);

    try std.testing.expectEqual(@as(u64, 0), mask & (@as(u64, 1) << languages.bit(.go)));
    try std.testing.expect(mask & (@as(u64, 1) << languages.bit(.python)) != 0);
    try std.testing.expectEqual(every_language, language_mask("TS002"));
    try std.testing.expectEqual(languages.linted.len, @popCount(every_language));
}

test "a gap naming an unregistered rule is refused" {
    var registry = try catalog.registry_initialize(std.testing.allocator);
    defer registry.deinit(std.testing.allocator);

    const refused = [_]Gap{.{
        .code = "TS999",
        .language = .rust,
        .reason = "there is no such rule",
        .support = gaps[0].support,
    }};

    const expected: Violation = .{ .gap_index = 0, .problem = .rule_unregistered };

    try std.testing.expectEqual(expected, violation_of(&refused, &registry));
}

test "a gap naming an unregistered language is refused" {
    var registry = try catalog.registry_initialize(std.testing.allocator);
    defer registry.deinit(std.testing.allocator);

    const refused = [_]Gap{.{
        .code = gaps[0].code,
        .language = .css,
        .reason = "css is not a registered language",
        .support = gaps[0].support,
    }};

    const expected: Violation = .{ .gap_index = 0, .problem = .language_unregistered };

    try std.testing.expectEqual(expected, violation_of(&refused, &registry));
}

test "a gap with no reason is refused" {
    var registry = try catalog.registry_initialize(std.testing.allocator);
    defer registry.deinit(std.testing.allocator);

    const refused = [_]Gap{.{
        .code = gaps[0].code,
        .language = gaps[0].language,
        .reason = "",
        .support = gaps[0].support,
    }};

    const expected: Violation = .{ .gap_index = 0, .problem = .reason_empty };

    try std.testing.expectEqual(expected, violation_of(&refused, &registry));
}

test "TS010 reaches javascript and typescript while inapplicable script gaps state their scope" {
    const js_bit = @as(u64, 1) << languages.bit(.javascript);
    const ts_bit = @as(u64, 1) << languages.bit(.typescript);
    const ts010_mask = language_mask("TS010");

    try std.testing.expect(ts010_mask & js_bit != 0);
    try std.testing.expect(ts010_mask & ts_bit != 0);
    try std.testing.expectEqual(@as(?*const Gap, null), gap_of("TS010", .javascript));
    try std.testing.expectEqual(@as(?*const Gap, null), gap_of("TS010", .typescript));

    const ts019_js = gap_of("TS019", .javascript).?;
    const ts033_js = gap_of("TS033", .javascript).?;
    const ts035_ts = gap_of("TS035", .typescript).?;
    const ts040_js = gap_of("TS040", .javascript).?;
    const ts041_js = gap_of("TS041", .javascript).?;

    try std.testing.expect(std.mem.find(u8, ts019_js.reason, "Deno") != null);
    try std.testing.expect(std.mem.find(u8, ts033_js.reason, "JSDoc") != null);
    try std.testing.expect(std.mem.find(u8, ts035_ts.reason, "bundler") != null);
    try std.testing.expect(std.mem.find(u8, ts040_js.reason, "BigInt") != null);
    try std.testing.expect(std.mem.find(u8, ts041_js.reason, "JSDoc") != null);
    try std.testing.expect(std.mem.find(u8, ts041_js.reason, "Option") == null);

    const ts007_go = gap_of("TS007", .go).?;
    const ts007_odin = gap_of("TS007", .odin).?;
    const ts007_rust = gap_of("TS007", .rust).?;
    const ts007_zig = gap_of("TS007", .zig).?;

    try std.testing.expect(std.mem.find(u8, ts007_go.reason, "plugin.Open") != null);
    try std.testing.expect(std.mem.find(u8, ts007_odin.reason, "core:dynlib") != null);
    try std.testing.expect(std.mem.find(u8, ts007_rust.reason, "libloading") != null);
    try std.testing.expect(std.mem.find(u8, ts007_zig.reason, "std.DynLib.open") != null);
}
