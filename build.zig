const std = @import("std");
const builtin = @import("builtin");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Zig 0.18 renamed `packed struct` to `bitpack struct`, so the bit-packed
    // types live in one file per spelling.
    const layout_mod = b.createModule(.{
        .root_source_file = b.path(if (builtin.zig_version.minor >= 18)
            "src/bit_layout/bitpack.zig"
        else
            "src/bit_layout/packed.zig"),
    });

    // ── Parser library module ─────────────────────────────
    const lib_mod = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    lib_mod.addImport("layout", layout_mod);

    // Expose as a named module so external projects can depend on it.
    const public_mod = b.addModule("es-parser", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    public_mod.addImport("layout", layout_mod);

    // ── Unit tests (embedded in src/) ────────────────────
    const unit_tests = b.addTest(.{ .root_module = lib_mod });
    const run_unit_tests = b.addRunArtifact(unit_tests);

    // ── Parser tests ─────────────────────────────────────
    const parser_test_mod = b.createModule(.{
        .root_source_file = b.path("tests/parser_test.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    parser_test_mod.addImport("es_parser", lib_mod);
    const parser_tests = b.addTest(.{ .root_module = parser_test_mod });
    const run_parser_tests = b.addRunArtifact(parser_tests);

    // ── Lexer tests ───────────────────────────────────────
    const lexer_test_mod = b.createModule(.{
        .root_source_file = b.path("tests/lexer_test.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    lexer_test_mod.addImport("es_parser", lib_mod);
    const lexer_tests = b.addTest(.{ .root_module = lexer_test_mod });
    const run_lexer_tests = b.addRunArtifact(lexer_tests);

    // ── Semantic tests ────────────────────────────────────
    const semantic_test_mod = b.createModule(.{
        .root_source_file = b.path("tests/semantic_test.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    semantic_test_mod.addImport("es_parser", lib_mod);
    const semantic_tests = b.addTest(.{ .root_module = semantic_test_mod });
    const run_semantic_tests = b.addRunArtifact(semantic_tests);

    // ── Parse-time regression tests ──────────────────────
    const perf_test_mod = b.createModule(.{
        .root_source_file = b.path("tests/perf_test.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    perf_test_mod.addImport("es_parser", lib_mod);
    const perf_tests = b.addTest(.{ .root_module = perf_test_mod });
    const run_perf_tests = b.addRunArtifact(perf_tests);

    // ── Fuzz tests ────────────────────────────────────────
    // Run normally: each corpus entry is fed once (regression mode).
    // Run with `zig build test --fuzz` to engage the coverage-directed
    // mutation engine for continuous bug-finding.
    const fuzz_test_mod = b.createModule(.{
        .root_source_file = b.path("tests/fuzz_test.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    fuzz_test_mod.addImport("es_parser", lib_mod);
    const fuzz_tests = b.addTest(.{ .root_module = fuzz_test_mod });
    const run_fuzz_tests = b.addRunArtifact(fuzz_tests);

    // ── Conformance: test262-parser-tests (always run, submodule included) ──
    // Shared ReleaseFast build of the parser, reused by the bundled test-step
    // runner below and every standalone conformance runner.
    const conf_releaseFast = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = .ReleaseFast,
        .link_libc = true,
    });
    conf_releaseFast.addImport("layout", layout_mod);
    const ptr_mod = b.createModule(.{
        .root_source_file = b.path("tests/conformance/parser_tests_runner.zig"),
        .target = target,
        .optimize = .ReleaseFast,
        .link_libc = true,
    });
    ptr_mod.addImport("es_parser", conf_releaseFast);
    const ptr_exe = b.addExecutable(.{ .name = "parser_tests_runner", .root_module = ptr_mod });
    const ptr_cmd = b.addRunArtifact(ptr_exe);
    ptr_cmd.addArg("tests/conformance/test262-parser-tests");
    ptr_cmd.addArg("--compact");
    ptr_cmd.addArg("--min-files=" ++ parser_tests_min_files);

    const test_step = b.step("test", "Run all tests");
    test_step.dependOn(&run_unit_tests.step);
    test_step.dependOn(&run_parser_tests.step);
    test_step.dependOn(&run_lexer_tests.step);
    test_step.dependOn(&run_semantic_tests.step);
    test_step.dependOn(&run_perf_tests.step);
    test_step.dependOn(&run_fuzz_tests.step);
    test_step.dependOn(&ptr_cmd.step);

    // Parser tests alone (also exercise debug.dumpAst on every parsed input).
    const parser_test_step = b.step("test-parser", "Run parser tests only");
    parser_test_step.dependOn(&run_parser_tests.step);

    // Semantic tests alone (consume parent_builder via parent_indices).
    const semantic_test_step = b.step("test-semantic", "Run semantic tests only");
    semantic_test_step.dependOn(&run_semantic_tests.step);

    // ── Static analysis: zbc ─────────────────────────────
    // `zig build zbc -Dzbc` runs zbc over src/. zbc is a lazy dependency
    // requested only with -Dzbc, so other builds, including those of packages
    // that depend on es-parser, do not configure it. Zig 0.17 can still unpack
    // it into zig-pkg/ from the global cache.
    const zbc_step = b.step("zbc", "Run the zbc static analyzer over src/ (requires -Dzbc)");
    const use_zbc = b.option(bool, "zbc", "Fetch zbc and enable the zbc step") orelse false;
    if (!use_zbc) {
        zbc_step.dependOn(&b.addFail("the zbc step needs zbc: run `zig build zbc -Dzbc`").step);
    } else if (b.lazyDependency("zbc", .{ .target = target, .optimize = optimize })) |zbc_dep| {
        const zbc_engine_mod = b.createModule(.{
            .root_source_file = zbc_dep.path("src/type_engine/engine.zig"),
            .target = target,
            .optimize = optimize,
        });
        const zbc_exe_mod = b.createModule(.{
            .root_source_file = zbc_dep.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        });
        zbc_exe_mod.addImport("type_engine", zbc_engine_mod);
        const zbc_exe = b.addExecutable(.{ .name = "zbc", .root_module = zbc_exe_mod });
        const zbc_run = b.addRunArtifact(zbc_exe);
        zbc_run.addDirectoryArg(b.path("src"));
        zbc_step.dependOn(&zbc_run.step);
    }

    // ── Conformance runners ───────────────────────────────
    // Standalone conformance steps use their default corpus unless overridden.
    // NOTE: the TypeScript input set is `tests/cases` — the runner derives error
    // baselines from a sibling `tests/baselines/reference`, so it must NOT be
    // pointed at the whole tree.
    //
    // Each default run also passes `--min-files=N`, a floor a little under the
    // corpus size at the pinned submodule commit. A runner that finds fewer
    // input files exits non-zero, so a walk that silently finds nothing (#74)
    // or a missing submodule fails the step instead of reporting 0/0.

    const fixture = b.option([]const u8, "fixture", "Override the fixture directory for standalone conformance steps");

    addConformanceRunner(b, target, conf_releaseFast, "parser_tests_runner", "tests/conformance/parser_tests_runner.zig", "conformance-parser-tests", "Run tc39/test262-parser-tests conformance suite", "tests/conformance/test262-parser-tests", parser_tests_min_files, fixture);
    addConformanceRunner(b, target, conf_releaseFast, "test262_runner", "tests/conformance/test262_runner.zig", "conformance-test262", "Run tc39/test262 conformance suite", "tests/conformance/test262", "50000", fixture);
    addConformanceRunner(b, target, conf_releaseFast, "babel_runner", "tests/conformance/babel_runner.zig", "conformance-babel", "Run Babel parser conformance suite", "tests/conformance/babel/packages/babel-parser/test/fixtures", "5000", fixture);
    addConformanceRunner(b, target, conf_releaseFast, "typescript_runner", "tests/conformance/typescript_runner.zig", "conformance-typescript", "Run TypeScript parser conformance suite", "tests/conformance/typescript/tests/cases", typescript_min_files, fixture);
    // Robustness sweep: run the full parse + semantic pipeline over the large
    // real-world TypeScript corpus (≈19k files) to catch analyzer crashes/OOM.
    // It tallies scope/symbol/ref/diagnostic structure — it is NOT a correctness
    // gate (no expected-output comparison). Needs the `typescript` submodule.
    addConformanceRunner(b, target, conf_releaseFast, "semantic_runner", "tests/conformance/semantic_runner.zig", "conformance-semantic", "Semantic-analysis robustness sweep over the TypeScript corpus", "tests/conformance/typescript/tests/cases", typescript_min_files, fixture);
}

/// Input-file floors for the default conformance runs (see `--min-files`).
/// test262-parser-tests has 5,363 inputs; TypeScript `tests/cases` has ~19.2k.
const parser_tests_min_files = "5000";
const typescript_min_files = "18000";

/// Wire up one standalone conformance runner: a ReleaseFast executable built
/// from `src`, importing the shared parser module `dep`, exposed as build step
/// `step_name`.
fn addConformanceRunner(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    dep: *std.Build.Module,
    name: []const u8,
    src: []const u8,
    step_name: []const u8,
    desc: []const u8,
    default_fixture: []const u8,
    min_files: []const u8,
    fixture: ?[]const u8,
) void {
    const mod = b.createModule(.{
        .root_source_file = b.path(src),
        .target = target,
        .optimize = .ReleaseFast,
        .link_libc = true,
    });
    mod.addImport("es_parser", dep);
    const exe = b.addExecutable(.{ .name = name, .root_module = mod });
    const cmd = b.addRunArtifact(exe);
    // Preserve legacy argument forwarding when the build API exposes it.
    const legacy_args: ?[]const []const u8 = if (@hasField(std.Build, "args")) b.args else null;
    if (fixture) |path| {
        cmd.addArg(path);
        // Test262 also accepts a file list when invoked directly.
        if (std.mem.eql(u8, name, "test262_runner")) cmd.addArg("--require-directory");
    } else if (legacy_args) |args| {
        cmd.addArgs(args);
    } else {
        cmd.addArg(default_fixture);
        cmd.addArg(b.fmt("--min-files={s}", .{min_files}));
    }
    b.step(step_name, desc).dependOn(&cmd.step);
}
