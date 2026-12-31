const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const assertion = @import("assertion.zig");
const control = @import("control.zig");
const format = @import("format.zig");
const memory = @import("memory.zig");
const naming = @import("naming.zig");
const safety = @import("safety.zig");
const shape = @import("shape.zig");
const suppression = @import("suppression.zig");
const testing = @import("testing.zig");
const types = @import("types.zig");
const Registry = scylla.rule.Registry;

pub const modules = .{
    safety.no_recursion,
    shape.function_too_long,
    shape.too_many_parameters,
    shape.assert_density,
    safety.no_mutable_globals,
    control.bounded_loops,
    safety.no_dynamic_exec,
    shape.nesting_depth,
    safety.no_bare_except,
    safety.no_pass_in_except,
    safety.no_star_import,
    format.line_too_long,
    safety.no_global_statement,
    shape.no_nested_functions,
    safety.no_lambda,
    safety.no_warning_suppression,
    control.no_compound_condition,
    control.split_compound_assert,
    naming.big_endian_names,
    format.four_space_indent,
    control.if_braces,
    format.comment_form,
    naming.snake_case_names,
    naming.no_abbreviations,
    control.positive_invariants,
    naming.acronym_case,
    control.assert_implication,
    shape.main_first,
    control.trivial_assert,
    memory.no_dynamic_alloc,
    safety.check_return_value,
    safety.no_complex_macros,
    types.restrict_pointers,
    control.no_goto,
    assertion.assert_parameters,
    assertion.assert_return_value,
    types.explicit_sized_types,
    safety.no_silent_error_swallow,
    shape.options_struct,
    shape.callback_last,
    safety.conditional_compilation,
    assertion.assert_side_effects,
    control.else_if_chain,
    control.division_intent,
    types.simple_return_type,
    shape.declaration_distance,
    shape.member_order,
    naming.no_alias,
    memory.allocation_grouping,
    suppression.unused_suppression,
    types.pointer_depth,
    safety.no_panic_recovery,
    shape.explicit_options,
    control.run_to_completion,
    format.trailing_comma,
    memory.bounded_queues,
    naming.callback_name_prefix,
    control.else_if_final_else,
    types.large_value_parameter,
    naming.short_flag_argument,
    safety.django_atomic_update,
    safety.django_unordered_slice,
    shape.positional_null_argument,
};

pub const rule_count = modules.len;

comptime {
    @setEvalBranchQuota(40_000);

    assert(rule_count == 63);
    assert(rule_count <= scylla.limits.rule_count_max);

    for (modules, 0..) |module, index| {
        assert(@hasDecl(module, "rule"));
        assert(module.rule.code.len == "TS000".len);
        assert(module.rule.description.len > 0);

        if (module.rule.fixable == .never) assert(module.rule.fix_title.len == 0);

        for (modules, 0..) |other, other_index| {
            if (other_index == index) continue;

            assert(!std.mem.eql(u8, other.rule.code, module.rule.code));
            assert(!std.mem.eql(u8, other.rule.name, module.rule.name));
        }
    }
}

pub fn registry_initialize(gpa: std.mem.Allocator) std.mem.Allocator.Error!Registry {
    var registry: Registry = try .init(gpa, rule_count);
    errdefer registry.deinit(gpa);

    inline for (modules) |module| {
        registry.register(&module.rule);
    }

    assert(registry.count() == rule_count);
    assert(registry.find(modules[0].rule.code) != null);

    return registry;
}

test registry_initialize {
    var registry = try registry_initialize(std.testing.allocator);
    defer registry.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(u32, rule_count), registry.count());
    try std.testing.expectEqualStrings("TS001", registry.at(0).code);
    try std.testing.expectEqual(@as(?u32, null), registry.index_of("TS999"));
}

const FixWitness = struct {
    code: []const u8,
    language: scylla.Language,
    source: []const u8,
};

const fix_witnesses = [_]FixWitness{
    .{
        .code = "TS009",
        .language = .python,
        .source = "try:\n    work()\nexcept:\n    pass\n",
    },
    .{
        .code = "TS017",
        .language = .rust,
        .source = "fn read() -> u32 {\n    return 1;\n}\n\nfn main() {\n    read();\n}\n",
    },
    .{
        .code = "TS020",
        .language = .go,
        .source = "value := 1  //nolint\n",
    },
    .{
        .code = "TS031",
        .language = .rust,
        .source = "//This is a note.\nfn f() {}\n",
    },
    .{
        .code = "TS032",
        .language = .rust,
        .source = "fn f() {\n    let readSector = 1;\n    use(readSector);\n}\n",
    },
    .{
        .code = "TS042",
        .language = .python,
        .source = "def run(work):\n    try:\n        work()\n" ++
            "    except ValueError as errorUrl:\n        return errorUrl\n",
    },
    .{
        .code = "TS050",
        .language = .javascript,
        .source = "let a = 1 /* tigerstyle-ignore: TS999 */\n",
    },
    .{
        .code = "TS055",
        .language = .rust,
        .source = "#![cfg_attr(\n    test,\n    allow(dead_code)\n)]\n",
    },
};

fn fix_witness_of(code: []const u8) ?FixWitness {
    assert(code.len == "TS000".len);

    for (fix_witnesses) |witness| {
        if (std.mem.eql(u8, witness.code, code)) return witness;
    }

    return null;
}

test "every rule declaring fixable produces a fix" {
    var verified_count: u32 = 0;

    inline for (modules) |module| {
        if (module.rule.fixable != .never) {
            const witness = fix_witness_of(module.rule.code) orelse {
                std.debug.print("{s} declares fixable without a witness\n", .{module.rule.code});

                return error.MissingFixWitness;
            };

            const fixed = try testing.fixed_once(
                module,
                witness.language,
                witness.source,
                .unsafe,
            );

            defer std.testing.allocator.free(fixed);

            try std.testing.expect(!std.mem.eql(u8, witness.source, fixed));

            verified_count += 1;
        }
    }

    try std.testing.expectEqual(@as(u32, fix_witnesses.len), verified_count);
}
