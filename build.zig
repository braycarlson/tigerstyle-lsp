const std = @import("std");
const assert = std.debug.assert;

const Artifact = struct {
    name: []const u8,
    root: []const u8,
};

const Context = struct {
    builder: *std.Build,
    filters: []const []const u8,
    imports: []const std.Build.Module.Import,
    module: *std.Build.Module,
    optimize: std.lang.Optimize,
    steps: Steps,
    target: std.Build.ResolvedTarget,
};

const Steps = struct {
    check: *std.Build.Step,
    continuous_integration: *std.Build.Step,
    example: *std.Build.Step,
    fuzz: *std.Build.Step,
    fuzz_build: *std.Build.Step,
    fuzz_smoke: *std.Build.Step,
    test_all: *std.Build.Step,
    test_format: *std.Build.Step,
    test_unit: *std.Build.Step,
};

const Suite = struct {
    filters: []const []const u8,
    name: []const u8,
    root: []const u8,
};

const artifact_example: Artifact = .{ .name = "lint", .root = "examples/lint.zig" };
const artifact_fuzz: Artifact = .{ .name = "fuzz", .root = "src/fuzz_tests.zig" };
const artifact_server: Artifact = .{ .name = "tigerstyle-lsp", .root = "src/main.zig" };
const dependency_options: struct {} = .{};
const format_paths = [_][]const u8{ "build.zig", "examples", "src" };
const module_root = "src/tigerstyle.zig";

const suites = [_]Suite{
    .{
        .filters = &.{"corpus_test."},
        .name = "corpus_tests",
        .root = "src/harness/corpus_test.zig",
    },
    .{
        .filters = &.{"golden_findings_test."},
        .name = "golden_findings_tests",
        .root = "src/harness/golden_findings_test.zig",
    },
    .{
        .filters = &.{"golden_tokens_test."},
        .name = "golden_tokens_tests",
        .root = "src/harness/golden_tokens_test.zig",
    },
    .{
        .filters = &.{"matrix_test."},
        .name = "matrix_tests",
        .root = "src/harness/matrix_test.zig",
    },
    .{
        .filters = &.{"precision_test."},
        .name = "precision_tests",
        .root = "src/harness/precision_test.zig",
    },
    .{
        .filters = &.{},
        .name = "unit_tests",
        .root = "src/unit_tests.zig",
    },
    .{
        .filters = &.{"watch_test."},
        .name = "watch_tests",
        .root = "src/harness/watch_test.zig",
    },
};

const suites_timed = [_]Suite{
    .{
        .filters = &.{"latency_test."},
        .name = "latency_tests",
        .root = "src/harness/latency_test.zig",
    },
};

const supported_targets = [_]std.Target.Query{
    .{ .cpu_arch = .x86_64, .os_tag = .linux },
    .{ .cpu_arch = .x86_64, .os_tag = .windows },
};

comptime {
    assert(format_paths.len == 3);
    assert(suites.len > suites_timed.len);
    assert(supported_targets.len == 2);
}

pub fn build(builder: *std.Build) void {
    assert(builder.graph.host.result.ptrBitWidth() == 64);

    const filters = builder.option(
        []const []const u8,
        "test-filter",
        "Skip tests that do not match any filter",
    ) orelse &.{};

    const json = builder.dependency("json", dependency_options).module("json");
    const scylla = builder.dependency("scylla", dependency_options).module("scylla");
    const toml = builder.dependency("toml", dependency_options).module("toml");

    const imports = [_]std.Build.Module.Import{
        .{ .name = "json", .module = json },
        .{ .name = "scylla", .module = scylla },
        .{ .name = "toml", .module = toml },
    };

    const module = builder.addModule("tigerstyle", .{
        .root_source_file = builder.path(module_root),
        .imports = &imports,
    });

    const context = Context{
        .builder = builder,
        .filters = filters,
        .imports = &imports,
        .module = module,
        .optimize = builder.standardOptimizeOption(.{ .preferred_optimize_mode = null }),
        .steps = steps_declare(builder),
        .target = builder.standardTargetOptions(.{ .whitelist = null, .default_target = .{} }),
    };

    builder.installArtifact(executable(&context, context.target, &artifact_server));

    add_check(&context);
    add_example(&context);
    add_format(&context);
    add_fuzz(&context);
    add_unit_tests(&context);

    context.steps.continuous_integration.dependOn(builder.getInstallStep());
    context.steps.continuous_integration.dependOn(context.steps.check);
    context.steps.continuous_integration.dependOn(context.steps.example);
    context.steps.continuous_integration.dependOn(context.steps.fuzz_smoke);
    context.steps.continuous_integration.dependOn(context.steps.test_all);
}

fn steps_declare(builder: *std.Build) Steps {
    assert(builder.graph.host.result.ptrBitWidth() == 64);

    const result = Steps{
        .check = builder.step("check", "Compile every artifact for Linux and Windows"),
        .continuous_integration = builder.step("ci", "Run every check, test, and fuzz smoke"),
        .example = builder.step("example", "Build and run the example against the module"),
        .fuzz = builder.step("fuzz", "Run a fuzzer: zig build fuzz -- <fuzzer> [seed]"),
        .fuzz_build = builder.step("fuzz:build", "Compile the fuzzers without running them"),
        .fuzz_smoke = builder.step("fuzz:smoke", "Run every fuzzer briefly with a fixed seed"),
        .test_all = builder.step("test", "Run every test suite and the format check"),
        .test_format = builder.step("test:fmt", "Check that every source file is formatted"),
        .test_unit = builder.step("test:unit", "Run the unit tests and the tidy check"),
    };

    assert(result.check != result.test_all);
    assert(result.fuzz != result.fuzz_smoke);

    return result;
}

fn executable(
    context: *const Context,
    target: std.Build.ResolvedTarget,
    artifact: *const Artifact,
) *std.Build.Step.Compile {
    assert(target.result.ptrBitWidth() == 64);
    assert(artifact.name.len > 0);
    assert(std.mem.startsWith(u8, artifact.root, "src/"));

    return context.builder.addExecutable(.{
        .name = artifact.name,
        .root_module = context.builder.createModule(.{
            .root_source_file = context.builder.path(artifact.root),
            .target = target,
            .optimize = .safe,
            .omit_frame_pointer = false,
            .imports = context.imports,
        }),
    });
}

fn example(context: *const Context, target: std.Build.ResolvedTarget) *std.Build.Step.Compile {
    assert(target.result.ptrBitWidth() == 64);
    assert(std.mem.startsWith(u8, artifact_example.root, "examples/"));

    return context.builder.addExecutable(.{
        .name = artifact_example.name,
        .root_module = context.builder.createModule(.{
            .root_source_file = context.builder.path(artifact_example.root),
            .target = target,
            .optimize = context.optimize,
            .imports = &.{.{ .name = "tigerstyle", .module = context.module }},
        }),
    });
}

fn unit_tests(
    context: *const Context,
    target: std.Build.ResolvedTarget,
    suite: *const Suite,
) *std.Build.Step.Compile {
    assert(target.result.ptrBitWidth() == 64);
    assert(suite.name.len > 0);
    assert(std.mem.startsWith(u8, suite.root, "src/"));

    return context.builder.addTest(.{
        .name = suite.name,
        .root_module = context.builder.createModule(.{
            .root_source_file = context.builder.path(suite.root),
            .target = target,
            .optimize = context.optimize,
            .imports = context.imports,
        }),
        .filters = if (context.filters.len > 0) context.filters else suite.filters,
    });
}

fn run_installed(
    context: *const Context,
    compiled: *std.Build.Step.Compile,
) *std.Build.Step.Run {
    assert(compiled.name.len > 0);
    assert(context.steps.check != &compiled.step);

    const run = context.builder.addRunArtifact(compiled);

    run.setCwd(context.builder.path("."));
    run.step.dependOn(context.builder.getInstallStep());

    return run;
}

fn add_check(context: *const Context) void {
    assert(supported_targets.len > 0);
    assert(context.steps.check != context.steps.test_all);

    const artifacts = [_]*const Artifact{ &artifact_fuzz, &artifact_server };

    for (supported_targets) |query| {
        const resolved = context.builder.resolveTargetQuery(query);

        for (artifacts) |artifact| {
            context.steps.check.dependOn(&executable(context, resolved, artifact).step);
        }

        context.steps.check.dependOn(&example(context, resolved).step);

        for (&suites) |*suite| {
            context.steps.check.dependOn(&unit_tests(context, resolved, suite).step);
        }

        for (&suites_timed) |*suite| {
            context.steps.check.dependOn(&unit_tests(context, resolved, suite).step);
        }
    }
}

fn add_example(context: *const Context) void {
    assert(context.steps.example != context.steps.check);
    assert(artifact_example.root.len > 0);

    const run = context.builder.addRunArtifact(example(context, context.target));

    context.steps.example.dependOn(&run.step);
}

fn add_format(context: *const Context) void {
    assert(format_paths.len > 0);
    assert(context.steps.test_format != context.steps.test_all);

    const format = context.builder.addFmt(.{
        .paths = context.builder.pathList(&format_paths),
        .check = true,
    });

    context.steps.test_format.dependOn(&format.step);
    context.steps.test_all.dependOn(&format.step);
}

fn add_fuzz(context: *const Context) void {
    assert(context.steps.fuzz != context.steps.fuzz_smoke);
    assert(artifact_fuzz.root.len > 0);

    const fuzz = executable(context, context.target, &artifact_fuzz);
    const fuzz_run = run_installed(context, fuzz);
    const fuzz_smoke = run_installed(context, fuzz);

    const fuzz_install = context.builder.addInstallArtifact(fuzz, .{
        .dest_dir = .default,
        .pdb_dir = .default,
        .compiler_rt_dyn_lib_dir = .default,
        .h_dir = .default,
        .implib_dir = .default,
        .dylib_symlinks = null,
        .dest_sub_path = null,
    });

    fuzz_run.addPassthruArgs();
    fuzz_smoke.addArg("smoke");

    context.steps.fuzz.dependOn(&fuzz_run.step);
    context.steps.fuzz_build.dependOn(&fuzz_install.step);
    context.steps.fuzz_smoke.dependOn(&fuzz_smoke.step);
}

fn add_unit_tests(context: *const Context) void {
    assert(context.steps.test_unit != context.steps.test_all);
    assert(suites.len > 0);

    var runs: [suites.len]*std.Build.Step.Run = undefined;

    for (&suites, &runs) |*suite, *run| {
        run.* = run_installed(context, unit_tests(context, context.target, suite));
        run.*.has_side_effects = true;

        context.steps.test_unit.dependOn(&run.*.step);
    }

    for (&suites_timed) |*suite| {
        const run = run_installed(context, unit_tests(context, context.target, suite));

        run.has_side_effects = true;

        for (runs) |concurrent| run.step.dependOn(&concurrent.step);

        context.steps.test_unit.dependOn(&run.step);
    }

    context.steps.test_all.dependOn(context.steps.test_unit);
}
