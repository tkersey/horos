const std = @import("std");

pub fn build(b: *std.Build) void {
    comptime {
        if (!std.mem.eql(u8, @import("builtin").zig_version_string, "0.17.1"))
            @compileError("Zig 0.17.1 is required");
    }
    const host = qualificationHost(b);
    const target = b.standardTargetOptions(.{ .default_target = host.query });
    const optimize = b.standardOptimizeOption(.{});
    const public_data = b.addModule("horos_data", .{
        .root_source_file = b.path("src/data/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    // This exit constructs only the separately importable pure contract module.
    if (b.option(bool, "data-only", "Construct only horos_data") orelse false) return;
    // Build-host generators must not inherit an exported consumer's target.
    const data = b.createModule(.{
        .root_source_file = b.path("src/data/root.zig"),
        .target = host,
        .optimize = optimize,
    });
    _ = b.addModule("horos", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "horos_data", .module = public_data }},
    });
    const horos = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = host,
        .optimize = optimize,
        .imports = &.{.{ .name = "horos_data", .module = data }},
    });
    const value_decode_bench = benchmarks(b, optimize);
    const static_contracts = staticContracts(b, data, optimize);
    const data_step = dataChecks(b, host, static_contracts, optimize);
    data_step.dependOn(value_decode_bench);
    const static_authoring = staticAuthoring(b, horos, data);
    const native_linker = compiler(b, target, public_data, data, optimize);
    const component_step = componentChecks(b, horos, native_linker, optimize);
    const authoring_checks = authoringChecks(b, data, static_authoring, optimize);
    const recovery = recoveryOptimizationChecks(b, data, optimize);
    data_step.dependOn(recovery.expressions);
    authoring_checks.step.dependOn(recovery.source);
    const native = b.step(
        "check-native",
        "Check native authoring, data and linker contracts without an interpreter",
    );
    native.dependOn(data_step);
    native.dependOn(authoring_checks.step);
    native.dependOn(component_step);
    native.dependOn(recovery.step);
    const source_emitter = sourceEmitter(b, horos, optimize);
    const compact_emitter = compactEmitter(b, horos, optimize);
    const wasm_checks = wasmChecks(b, compactProbe(b), compact_emitter, source_emitter);
    const semantics = semanticsChecks(b, data, source_emitter, authoring_checks.run, optimize);
    semantics.dependOn(recovery.source);
    const aggregate = b.step(
        "check",
        "Check native contracts and independent source/wasm observations",
    );
    aggregate.dependOn(native);
    aggregate.dependOn(semantics);
    addObservations(b, aggregate, wasm_checks, data, optimize);
    publicExamples(b, horos, native, optimize);
    b.default_step = aggregate;
}

fn addObservations(
    b: *std.Build,
    aggregate: *std.Build.Step,
    wasm_checks: WasmChecks,
    data: *std.Build.Module,
    optimize: std.lang.Optimize,
) void {
    aggregate.dependOn(wasm_checks.program);
    aggregate.dependOn(wasm_checks.state);
    aggregate.dependOn(wasm_checks.invocation);
    aggregate.dependOn(stableSortWasmCheck(b));
    aggregate.dependOn(blobKernelChecks(b, data, optimize));
}

const RecoveryChecks = struct {
    step: *std.Build.Step,
    expressions: *std.Build.Step,
    source: *std.Build.Step,
};

fn recoveryOptimizationChecks(
    b: *std.Build,
    data: *std.Build.Module,
    optimize: std.lang.Optimize,
) RecoveryChecks {
    const check = b.step("check-recovery-optimization", "Check source-bound scalar field reuse");
    const tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/recovery_optimization_test_root.zig"),
            .target = data.resolved_target,
            .optimize = optimize,
            .imports = &.{.{ .name = "horos_data", .module = data }},
        }),
        .filters = &.{
            "recovery_optimization_tests",
            "recovery_phase_tests",
        },
    });
    const run = b.addRunArtifact(tests);
    run.has_side_effects = true;
    check.dependOn(&run.step);
    const rule_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/data/expression_reuse_tests.zig"),
            .target = data.resolved_target,
            .optimize = optimize,
        }),
        .filters = &.{"expression_reuse_tests"},
    });
    const run_rule = b.addRunArtifact(rule_tests);
    run_rule.has_side_effects = true;
    check.dependOn(&run_rule.step);
    return .{ .step = check, .expressions = &run_rule.step, .source = &run.step };
}

fn qualificationHost(b: *std.Build) std.Build.ResolvedTarget {
    const host = b.graph.host;
    if (host.result.os.tag != .linux or host.result.cpu.arch != .x86_64) return host;
    return b.resolveTargetQuery(.{
        .cpu_arch = host.result.cpu.arch,
        .cpu_model = .baseline,
        .os_tag = host.result.os.tag,
        .abi = host.result.abi,
    });
}

const source_examples = [_][]const u8{
    "lexical",
    "deep",
    "recursive",
    "choices-all",
    "choices-first",
    "generator",
    "state-local",
    "state-shared",
    "resource-scalar",
    "resource-pair",
    "answers",
    "scoped-reader",
    "writer-raise",
    "scheduler",
    "queens-dfs",
    "queens-bfs",
    "cell-order",
    "nested",
    "shallow",
    "injection",
    "indexed",
    "abort-custody",
    "unwind",
    "reentrant",
    "cloned",
    "clause-abort",
    "bounded-values",
    "scalar-contracts",
    "ownership",
    "shallow-resumptions",
    "shallow-injection",
    "handle-operand-order",
    "protect-operand-order",
    "successor-state",
    "clause-payload",
    "yielding-cleanup",
    "borrow-operands",
    "cleanup-disposal",
    "cleanup-disposal-running",
    "cleanup-disposal-failure",
    "cleanup-disposal-owned",
    "product-projection",
};

fn staticContracts(
    b: *std.Build,
    data: *std.Build.Module,
    optimize: std.lang.Optimize,
) *std.Build.Step {
    const static_contracts = b.step(
        "check-static-contracts",
        "Reject unclassified opcode and reference-contract mutations",
    );
    portableRoleChecks(b, data.resolved_target.?, static_contracts, optimize);
    sourceRoleChecks(b, data, static_contracts, optimize);
    opcodeCheck(b, data.resolved_target.?, static_contracts, optimize);
    return static_contracts;
}

fn portableRoleChecks(
    b: *std.Build,
    host: std.Build.ResolvedTarget,
    static_contracts: *std.Build.Step,
    optimize: std.lang.Optimize,
) void {
    inline for (.{ "field", "type", "edge", "assignment", "source" }) |mode| {
        const options = b.addOptions();
        options.addOption([]const u8, "value", mode);
        const check = b.addObject(.{
            .name = "portable-role-" ++ mode,
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/data/reference_roles_rejections.zig"),
                .target = host,
                .optimize = optimize,
            }),
        });
        check.root_module.addOptions("rejection_mode", options);
        check.expect_errors = .{
            .contains = if (comptime std.mem.eql(u8, mode, "type"))
                "portable reference roles: changed type of capability"
            else if (comptime std.mem.eql(u8, mode, "assignment"))
                "portable reference roles: changed type of destination"
            else if (comptime std.mem.eql(u8, mode, "source"))
                "portable reference roles: changed assignment source"
            else
                "portable reference roles: unclassified or missing field",
        };
        static_contracts.dependOn(&check.step);
    }
}

fn sourceRoleChecks(
    b: *std.Build,
    data: *std.Build.Module,
    static_contracts: *std.Build.Step,
    optimize: std.lang.Optimize,
) void {
    inline for (.{ "field", "type", "case" }) |mode| {
        const options = b.addOptions();
        options.addOption([]const u8, "value", mode);
        const check = b.addObject(.{
            .name = "source-role-" ++ mode,
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/source/reference_roles_rejections.zig"),
                .target = data.resolved_target,
                .optimize = optimize,
                .imports = &.{.{ .name = "horos_data", .module = data }},
            }),
        });
        check.root_module.addOptions("rejection_mode", options);
        check.expect_errors = .{
            .contains = if (comptime std.mem.eql(u8, mode, "type"))
                "source reference roles: changed type of capability"
            else
                "source reference roles: unclassified or missing field",
        };
        static_contracts.dependOn(&check.step);
    }
}

fn opcodeCheck(
    b: *std.Build,
    host: std.Build.ResolvedTarget,
    static_contracts: *std.Build.Step,
    optimize: std.lang.Optimize,
) void {
    const mutation = b.addWriteFiles();
    _ = mutation.add(
        "program.zig",
        std.mem.replaceOwned(
            u8,
            b.allocator,
            @embedFile("src/data/program.zig"),
            "    blob_span = 48,",
            "    blob_span = 48,\n    unclassified = 49,",
        ) catch @panic("out of memory"),
    );
    _ = mutation.add("opcode_contract.zig", @embedFile("src/data/opcode_contract.zig"));
    const mutation_root = mutation.add(
        "opcode_mutation.zig",
        "comptime { _ = @import(\"opcode_contract.zig\").describe(.unclassified); }\n",
    );
    const mutated_opcode = b.addObject(.{
        .name = "unclassified-opcode",
        .root_module = b.createModule(.{
            .root_source_file = mutation_root,
            .target = host,
            .optimize = optimize,
        }),
    });
    mutated_opcode.expect_errors = .{ .contains = "switch must handle all possibilities" };
    static_contracts.dependOn(&mutated_opcode.step);
}

fn dataChecks(
    b: *std.Build,
    host: std.Build.ResolvedTarget,
    static_contracts: *std.Build.Step,
    optimize: std.lang.Optimize,
) *std.Build.Step {
    const tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/data/contract_tests.zig"),
            .target = host,
            .optimize = optimize,
        }),
    });
    const data_step = b.step("check-data", "Check canonical records and pure admission");
    const run_data_tests = b.addRunArtifact(tests);
    run_data_tests.has_side_effects = true;
    data_step.dependOn(&run_data_tests.step);
    data_step.dependOn(static_contracts);
    return data_step;
}

fn benchmarks(b: *std.Build, optimize: std.lang.Optimize) *std.Build.Step {
    // Optional measurements use the ordinary structural compiler and admission.
    // Timing is deliberately not a correctness threshold or part of `check`.
    const data = b.createModule(.{
        .root_source_file = b.path("src/data/root.zig"),
        .target = b.graph.host,
        .optimize = optimize,
    });
    const admission_bench = b.addExecutable(
        .{
            .name = "admission-bench",
            .root_module = b.createModule(
                .{
                    .root_source_file = b.path("src/admission_bench.zig"),
                    .target = b.graph.host,
                    .optimize = optimize,
                    .imports = &.{.{ .name = "horos_data", .module = data }},
                },
            ),
        },
    );
    const run_admission_bench = b.addRunArtifact(admission_bench);
    run_admission_bench.has_side_effects = true;
    const bench_images = run_admission_bench.addOutputDirectoryArg("admission-images");
    const control_bench = b.addExecutable(
        .{
            .name = "control-provenance-bench",
            .root_module = b.createModule(
                .{
                    .root_source_file = b.path("src/control_provenance_bench.zig"),
                    .target = b.graph.host,
                    .optimize = optimize,
                },
            ),
        },
    );
    const run_control_bench = b.addRunArtifact(control_bench);
    run_control_bench.has_side_effects = true;
    run_control_bench.addDirectoryArg(bench_images);
    const bench_step = b.step(
        "bench-admission",
        "Measure structural compilation, admission and private control derivation (JSONL)",
    );
    bench_step.dependOn(&b.addInstallFile(
        run_admission_bench.captureStdOut(.{}),
        "admission-compile.jsonl",
    ).step);
    bench_step.dependOn(&b.addInstallFile(
        run_control_bench.captureStdOut(.{}),
        "admission-derive.jsonl",
    ).step);
    return valueDecodeBenchmark(b, optimize);
}

fn valueDecodeBenchmark(b: *std.Build, optimize: std.lang.Optimize) *std.Build.Step {
    const bench = b.addExecutable(.{
        .name = "value-decode-bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/data/value_decode_bench.zig"),
            .target = b.graph.host,
            .optimize = optimize,
        }),
    });
    const run = b.addRunArtifact(bench);
    run.has_side_effects = true;
    b.step(
        "bench-value-decode",
        "Measure repeated element and record value decoding (JSON)",
    ).dependOn(&b.addInstallFile(run.captureStdOut(.{}), "value-decode.json").step);
    return &bench.step;
}

fn staticAuthoring(
    b: *std.Build,
    horos: *std.Build.Module,
    data: *std.Build.Module,
) *std.Build.Step {
    const static_authoring = b.step(
        "check-static-authoring",
        "Reject incompatible authoring shapes through the public module",
    );
    inline for (@import("test/package_authoring/static_cases.zig").cases) |case| {
        const options = b.addOptions();
        options.addOption([]const u8, "value", case[0]);
        const wrong = b.addExecutable(.{ .name = case[0], .root_module = b.createModule(.{
            .root_source_file = b.path("test/package_authoring/static.zig"),
            .target = horos.resolved_target,
            .imports = &.{.{ .name = "horos", .module = horos }},
        }) });
        wrong.root_module.addOptions("rejection_mode", options);
        wrong.expect_errors = .{ .contains = case[1] };
        static_authoring.dependOn(&wrong.step);
    }
    inline for (@import("test/package_authoring/hyper_static_cases.zig").cases) |case| {
        const options = b.addOptions();
        options.addOption([]const u8, "value", case[0]);
        const wrong = b.addExecutable(.{ .name = case[0], .root_module = b.createModule(.{
            .root_source_file = b.path("test/package_authoring/hyper_static.zig"),
            .target = b.graph.host,
            .imports = &.{.{ .name = "horos", .module = horos }},
        }) });
        wrong.root_module.addOptions("rejection_mode", options);
        wrong.expect_errors = .{ .contains = case[1] };
        static_authoring.dependOn(&wrong.step);
    }
    inline for (.{ "pointer", "fake" }) |mode| {
        const options = b.addOptions();
        options.addOption([]const u8, "value", mode);
        const rejected_key = b.addObject(
            .{
                .name = "cache-key-" ++ mode,
                .root_module = b.createModule(
                    .{
                        .root_source_file = b.path("src/cache_key_rejections.zig"),
                        .target = data.resolved_target,
                        .imports = &.{.{ .name = "horos_data", .module = data }},
                    },
                ),
            },
        );
        rejected_key.root_module.addOptions("rejection_mode", options);
        rejected_key.expect_errors = .{
            .contains = "Horos cache key: pointer needs an explicit identity or ownership policy",
        };
        static_authoring.dependOn(&rejected_key.step);
    }
    return static_authoring;
}

fn compiler(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    public_data: *std.Build.Module,
    data: *std.Build.Module,
    optimize: std.lang.Optimize,
) *std.Build.Step.Compile {
    const linker = b.addExecutable(.{ .name = "horos-link", .root_module = b.createModule(.{
        .root_source_file = b.path("tools/component_link.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "horos_data", .module = public_data }},
    }) });
    const host = data.resolved_target.?;
    const native_linker = if (target.query.isNative() or target.query.eql(host.query))
        linker
    else
        b.addExecutable(.{
            .name = "horos-link-host",
            .root_module = b.createModule(.{
                .root_source_file = b.path("tools/component_link.zig"),
                .target = host,
                .optimize = optimize,
                .imports = &.{.{ .name = "horos_data", .module = data }},
            }),
        });

    const installed_linker = b.addInstallArtifact(linker, .{});
    b.getInstallStep().dependOn(&installed_linker.step);
    b.step(
        "build-compiler",
        "Build the source-independent BMO1 linker",
    ).dependOn(&installed_linker.step);
    return native_linker;
}

fn componentChecks(
    b: *std.Build,
    horos: *std.Build.Module,
    native_linker: *std.Build.Step.Compile,
    optimize: std.lang.Optimize,
) *std.Build.Step {
    const helper = b.addExecutable(.{ .name = "horos-checks", .root_module = b.createModule(.{
        .root_source_file = b.path("tools/component_example.zig"),
        .target = horos.resolved_target,
        .optimize = optimize,
        .imports = &.{.{ .name = "horos", .module = horos }},
    }) });
    const component_checks = b.addRunArtifact(helper);
    component_checks.addArg("check-components");
    component_checks.addArtifactArg2(native_linker, .{ .make_absolute = true });
    _ = component_checks.addOutputDirectoryArg2("components", .{});
    component_checks.has_side_effects = true;
    const component_step = b.step(
        "check-components",
        "Check actual data-only linker admission and composition",
    );
    component_step.dependOn(&component_checks.step);
    const package = b.addRunArtifact(helper);
    package.addArg("check-package");
    package.addFileArg2(.zig_exe, .{ .make_absolute = true });
    package.addDirectoryArg2(b.path("."), .{ .make_absolute = true });
    _ = package.addOutputDirectoryArg2("package", .{});
    package.has_side_effects = true;
    b.step(
        "check-package",
        "Build a clean public source package through Zig",
    ).dependOn(&package.step);
    return component_step;
}

const AuthoringChecks = struct { step: *std.Build.Step, run: *std.Build.Step.Run };

fn authoringChecks(
    b: *std.Build,
    data: *std.Build.Module,
    static_authoring: *std.Build.Step,
    optimize: std.lang.Optimize,
) AuthoringChecks {
    const authoring = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/test_root.zig"),
        .target = data.resolved_target,
        .optimize = optimize,
        .imports = &.{.{ .name = "horos_data", .module = data }},
    }) });
    // Both complete test roots already include the component cases. Share their
    // runners instead of compiling and executing two subset-only test binaries.
    const run_authoring_tests = b.addRunArtifact(authoring);
    run_authoring_tests.has_side_effects = true;

    const authoring_step = b.step(
        "check-authoring",
        "Check typed construction, ownership and optimization",
    );
    authoring_step.dependOn(&run_authoring_tests.step);
    authoring_step.dependOn(static_authoring);
    return .{ .step = authoring_step, .run = run_authoring_tests };
}

fn compactEmitter(
    b: *std.Build,
    horos: *std.Build.Module,
    optimize: std.lang.Optimize,
) *std.Build.Step.Compile {
    const compact_emit = b.addExecutable(
        .{
            .name = "emit-compact-fixture",
            .root_module = b.createModule(
                .{
                    .root_source_file = b.path("test/v2/emit_compact.zig"),
                    .target = horos.resolved_target,
                    .optimize = optimize,
                    .imports = &.{.{ .name = "horos", .module = horos }},
                },
            ),
        },
    );
    return compact_emit;
}

fn compactProbe(b: *std.Build) *std.Build.Step.Compile {
    const compact_target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .freestanding });
    const compact_wasm_data = b.createModule(.{
        .root_source_file = b.path("src/data/root.zig"),
        .target = compact_target,
        .optimize = .small,
    });
    const compact_wasm = b.addExecutable(
        .{
            .name = "compact-codec-probe",
            .root_module = b.createModule(
                .{
                    .root_source_file = b.path("test/v2/compact_wasm.zig"),
                    .target = compact_target,
                    .optimize = .small,
                    .imports = &.{.{ .name = "horos_data", .module = compact_wasm_data }},
                },
            ),
        },
    );
    compact_wasm.entry = .disabled;
    compact_wasm.rdynamic = true;
    compact_wasm.export_memory = true;
    compact_wasm.stack_size = 65536;
    return compact_wasm;
}

const WasmChecks = struct {
    program: *std.Build.Step,
    state: *std.Build.Step,
    invocation: *std.Build.Step,
};

fn stableSortWasmCheck(b: *std.Build) *std.Build.Step {
    const tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/data/stable_sort.zig"),
            .target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .wasi }),
            .optimize = .safe,
        }),
        .filters = &.{"merge spans above half the address space"},
    });
    const run = b.addSystemCommand(&.{"node"});
    run.addFileArg2(b.path("test/v2/stable_sort_wasm.mjs"), .{});
    run.addFileArg2(tests.getEmittedBin(), .{});
    run.has_side_effects = true;
    const check = b.step("check-stable-sort-wasm", "Check stable sort merge spans on wasm32");
    check.dependOn(&run.step);
    return check;
}

fn wasmChecks(
    b: *std.Build,
    compact_wasm: *std.Build.Step.Compile,
    compact_emit: *std.Build.Step.Compile,
    source_emitter: *std.Build.Step.Compile,
) WasmChecks {
    const program_wasm_run = b.addSystemCommand(&.{"node"});
    program_wasm_run.addFileArg2(b.path("test/v2/program_wasm.mjs"), .{});
    program_wasm_run.addFileArg2(compact_wasm.getEmittedBin(), .{});
    program_wasm_run.addFileArg2(compact_emit.getEmittedBin(), .{});
    for ([_][]const u8{ "49", "51", "52", "53", "54", "55" }) |example| {
        const fixture = b.addRunArtifact(source_emitter);
        fixture.addArgs(&.{ example, "bpi3" });
        program_wasm_run.addFileArg2(fixture.captureStdOut(.{}), .{});
    }
    b.step("check-program-image-wasm", "Compare BPI3 native and wasm32 bytes and identity")
        .dependOn(&program_wasm_run.step);
    const state_wasm_run = b.addSystemCommand(&.{"node"});
    state_wasm_run.addFileArg2(b.path("test/v2/state_wasm.mjs"), .{});
    state_wasm_run.addFileArg2(compact_wasm.getEmittedBin(), .{});
    state_wasm_run.addDirectoryArg2(b.path("test/fixtures"), .{});
    b.step("check-state-image-wasm", "Check PST3 canonical graph bytes on wasm32")
        .dependOn(&state_wasm_run.step);
    const invocation_wasm_run = b.addSystemCommand(&.{"node"});
    invocation_wasm_run.addFileArg2(b.path("test/v2/invocation_wasm.mjs"), .{});
    invocation_wasm_run.addFileArg2(compact_wasm.getEmittedBin(), .{});
    b.step("check-invocation-wasm", "Check current envelope bytes and request identity on wasm32")
        .dependOn(&invocation_wasm_run.step);
    return .{
        .program = &program_wasm_run.step,
        .state = &state_wasm_run.step,
        .invocation = &invocation_wasm_run.step,
    };
}

fn sourceEmitter(
    b: *std.Build,
    horos: *std.Build.Module,
    optimize: std.lang.Optimize,
) *std.Build.Step.Compile {
    return b.addExecutable(.{
        .name = "source-example",
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/v2/emit_source.zig"),
            .target = horos.resolved_target,
            .optimize = optimize,
            .imports = &.{.{ .name = "horos", .module = horos }},
        }),
    });
}

fn semanticsChecks(
    b: *std.Build,
    data: *std.Build.Module,
    source_emitter: *std.Build.Step.Compile,
    run_authoring_tests: *std.Build.Step.Run,
    optimize: std.lang.Optimize,
) *std.Build.Step {
    const authoring_cases = b.addExecutable(
        .{
            .name = "authoring-cases",
            .root_module = b.createModule(
                .{
                    .root_source_file = b.path("src/authoring_cases.zig"),
                    .target = data.resolved_target,
                    .optimize = optimize,
                    .imports = &.{.{ .name = "horos_data", .module = data }},
                },
            ),
        },
    );
    const source_fixtures = b.step(
        "emit-examples",
        "Emit higher-order source examples and BPI3 images",
    );
    const oracle = b.addSystemCommand(&.{"node"});
    oracle.addFileArg2(b.path("test/v2/source_oracle.mjs"), .{});
    const portable_baseline = b.step(
        "check-authoring-bytes",
        "Compare all 42 source images against the pre-migration baseline",
    );
    baselineFixtures(b, source_emitter, source_fixtures, oracle, portable_baseline);
    const interaction_traces = interactionFixtures(b, source_emitter, source_fixtures, oracle);
    hyperFixtures(b, authoring_cases, source_fixtures);
    oracle.has_side_effects = true;
    const semantics = b.step(
        "check-semantics",
        "Check higher-order source semantics without Kosmos",
    );
    semantics.dependOn(&oracle.step);
    semantics.dependOn(&interaction_traces.step);
    semantics.dependOn(portable_baseline);
    semantics.dependOn(&oracleScopeChecks(b, source_emitter, authoring_cases).step);
    semantics.dependOn(&specializationDifferential(b, source_emitter).step);
    semantics.dependOn(&borrowReturnChecks(b, source_emitter).step);
    semantics.dependOn(&run_authoring_tests.step);
    const exact_json = b.addSystemCommand(&.{ "node", "--test" });
    exact_json.addFileArg2(b.path("test/v2/exact_json.test.mjs"), .{});
    semantics.dependOn(&exact_json.step);

    return semantics;
}

fn hyperFixtures(
    b: *std.Build,
    emitter: *std.Build.Step.Compile,
    fixtures: *std.Build.Step,
) void {
    for ([_][]const u8{
        "strict_arguments",           "inlined_strict_arguments",
        "capture_order_lexical",      "capture_order_raw",
        "hyper_constant_peer",        "hyper_ignored_argument",
        "hyper_unused_query",         "hyper_ignored_successor",
        "hyper_demanded_successor",   "hyper_task_obtain",
        "hyper_task_run",             "hyper_task_repeated",
        "hyper_task_dispose",         "hyper_lazy_product",
        "hyper_lazy_sum",             "hyper_lazy_stream",
        "hyper_stream_head",          "hyper_identity_project",
        "hyper_run_constant",         "hyper_composition",
        "hyper_nested_need",          "hyper_task_adaptive",
        "hyper_captured_obtain",      "hyper_captured_resume",
        "hyper_captured_repeated",    "hyper_captured_dispose",
        "hyper_captured_local",       "hyper_faulting_peer",
        "hyper_forced_faulting_peer", "hyper_demanded_faulting_successor",
        "hyper_eager_successor",      "hyper_task_describe",
        "hyper_task_multishot",       "hyper_task_cleanup_run",
        "hyper_task_cleanup_dispose",
    }) |name| {
        for ([_][]const u8{ "json", "bpi3" }) |format| {
            const run = b.addRunArtifact(emitter);
            run.addArgs(&.{ name, format });
            fixtures.dependOn(&b.addInstallFileWithDir(
                run.captureStdOut(.{}),
                .prefix,
                b.fmt("source-{s}.{s}", .{ name, format }),
            ).step);
        }
    }
}

fn baselineFixtures(
    b: *std.Build,
    source_emitter: *std.Build.Step.Compile,
    source_fixtures: *std.Build.Step,
    oracle: *std.Build.Step.Run,
    portable_baseline: *std.Build.Step,
) void {
    inline for (
        source_examples,
        0..,
    ) |name, index| {
        for ([_][]const u8{ "json", "bpi3" }) |format| {
            const run = b.addRunArtifact(source_emitter);
            run.addArgs(&.{ b.fmt("{d}", .{index}), format });
            const file = run.captureStdOut(.{});
            source_fixtures.dependOn(&b.addInstallFileWithDir(
                file,
                .prefix,
                b.fmt("source-{s}.{s}", .{ name, format }),
            ).step);
            if (std.mem.eql(u8, format, "json")) {
                oracle.addFileArg2(file, .{});
            } else {
                const checked = b.addCheckFile(
                    file,
                    .{
                        .expected_exact = @embedFile(
                            "test/authoring-baseline/source-" ++ name ++ ".bpi3",
                        ),
                    },
                );
                checked.setName("baseline BPI3: " ++ name);
                portable_baseline.dependOn(&checked.step);
            }
        }
    }
}

fn interactionFixtures(
    b: *std.Build,
    source_emitter: *std.Build.Step.Compile,
    source_fixtures: *std.Build.Step,
    oracle: *std.Build.Step.Run,
) *std.Build.Step.Run {
    const interaction_traces = b.addSystemCommand(&.{"node"});
    interaction_traces.addFileArg2(b.path("test/v2/service_interactions.mjs"), .{});
    inline for (
        .{
            "local-one-shot",
            "local-multi-shot",
            "stateful-service",
            "swapped-service-replies",
            "paired-services",
            "cleanup-owned-fail",
            "cleanup-owned-yield-twice",
            "integer-array-equality",
            "empty-integer-array-equality",
            "byte-array-retyping",
            "text-retyping",
            "byte-span-loop",
            "byte-array-kinds",
            "byte-text-kinds",
        },
        42..,
    ) |name, index| {
        for ([_][]const u8{ "json", "bpi3" }) |format| {
            const run = b.addRunArtifact(source_emitter);
            run.addArgs(&.{ b.fmt("{d}", .{index}), format });
            const file = run.captureStdOut(.{});
            source_fixtures.dependOn(&b.addInstallFileWithDir(
                file,
                .prefix,
                b.fmt("source-{s}.{s}", .{ name, format }),
            ).step);
            if (std.mem.eql(u8, format, "json")) {
                oracle.addFileArg2(file, .{});
                if (index == 44 or index == 45) interaction_traces.addFileArg2(file, .{});
            } else if (index >= 47) oracle.step.dependOn(&run.step);
        }
        if (index == 44 or index == 45) {
            const analysis = b.addRunArtifact(source_emitter);
            analysis.addArgs(&.{ b.fmt("{d}", .{index}), "analysis" });
            const file = analysis.captureStdOut(.{});
            source_fixtures.dependOn(&b.addInstallFileWithDir(
                file,
                .prefix,
                b.fmt("source-{s}.analysis.json", .{name}),
            ).step);
            interaction_traces.addFileArg2(file, .{});
        }
    }
    return interaction_traces;
}

fn publicExamples(
    b: *std.Build,
    horos: *std.Build.Module,
    native: *std.Build.Step,
    optimize: std.lang.Optimize,
) void {
    const client = b.addExecutable(.{ .name = "authoring-client", .root_module = b.createModule(.{
        .root_source_file = b.path("examples/authoring_client.zig"),
        .target = horos.resolved_target,
        .optimize = optimize,
        .imports = &.{.{ .name = "horos", .module = horos }},
    }) });
    const public_example = b.addRunArtifact(client);
    _ = public_example.captureStdOut(.{});
    native.dependOn(&public_example.step);
    b.step(
        "emit-authoring-client",
        "Emit the public authoring client",
    ).dependOn(&b.addRunArtifact(client).step);
    inline for (.{
        .{ "one_effect", "emit-one-effect" },
        .{ "structured_branch", "emit-structured-branch" },
    }) |entry| {
        const example = b.addExecutable(.{
            .name = entry[0],
            .root_module = b.createModule(.{
                .root_source_file = b.path("examples/" ++ entry[0] ++ ".zig"),
                .target = horos.resolved_target,
                .optimize = optimize,
                .imports = &.{.{ .name = "horos", .module = horos }},
            }),
        });
        b.step(
            entry[1],
            "Emit a public typed-authoring example",
        ).dependOn(&b.addRunArtifact(example).step);
    }
}

fn specializationDifferential(
    b: *std.Build,
    source_emitter: *std.Build.Step.Compile,
) *std.Build.Step.Run {
    const emit = b.addRunArtifact(source_emitter);
    emit.addArg("--specialization-pairs");
    const check = b.addSystemCommand(&.{"node"});
    check.addFileArg2(b.path("test/v2/specialization_differential.mjs"), .{});
    check.addFileArg2(emit.captureStdOut(.{}), .{});
    check.has_side_effects = true;
    return check;
}

fn oracleScopeChecks(
    b: *std.Build,
    source_emitter: *std.Build.Step.Compile,
    authoring_cases: *std.Build.Step.Compile,
) *std.Build.Step.Run {
    const emit = b.addRunArtifact(source_emitter);
    emit.addArg("--oracle-scopes");
    const check = b.addSystemCommand(&.{"node"});
    check.addFileArg2(b.path("test/v2/oracle_scopes.mjs"), .{});
    check.addFileArg2(emit.captureStdOut(.{}), .{});
    check.addFileArg2(authoring_cases.getEmittedBin(), .{});
    check.has_side_effects = true;
    return check;
}

fn borrowReturnChecks(
    b: *std.Build,
    source_emitter: *std.Build.Step.Compile,
) *std.Build.Step.Run {
    const check = b.addRunArtifact(source_emitter);
    check.addArg("--borrow-returns");
    check.has_side_effects = true;
    return check;
}

fn blobKernelChecks(
    b: *std.Build,
    data: *std.Build.Module,
    optimize: std.lang.Optimize,
) *std.Build.Step {
    const emitter = b.addExecutable(.{
        .name = "blob-kernel-cases",
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/v2/emit_blob_cases.zig"),
            .target = data.resolved_target,
            .optimize = optimize,
            .imports = &.{.{ .name = "horos_data", .module = data }},
        }),
    });
    const check = b.addSystemCommand(&.{"node"});
    check.addFileArg2(b.path("test/v2/blob_cases.mjs"), .{});
    check.addFileArg2(b.addRunArtifact(emitter).captureStdOut(.{}), .{});
    const step = b.step(
        "check-blob-kernel",
        "Compare the blob kernel with the JS oracle on generated cases",
    );
    step.dependOn(&check.step);
    return step;
}
