const std = @import("std");

/// The gates (CLAUDE.md): test, conformance, sim, costs, lint, the
/// cross-compiles, and bench with its degradation guard. `ci` runs all but
/// the wall-clock bench.
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const linux_docker = b.option(bool, "linux-docker", "Run the Linux test binaries in a container, from macOS") orelse false;

    const zev_module = b.addModule("zev", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const test_step = b.step("test", "Unit tests, size guards, and the conformance suite on the host backends");
    const conformance_step = b.step("conformance", "The contract suite on every backend this host can run");
    addTests(b, test_step, "src/root.zig", target, optimize, linux_docker);
    addTests(b, conformance_step, "src/conformance_test.zig", target, optimize, linux_docker);

    const sim_step = b.step("sim", "Seeded simulator workloads: -- [seed] [iterations]");
    const sim_run = b.addRunArtifact(tool(b, "zev-sim", "tools/sim.zig", target, .safe, zev_module));
    sim_run.addPassthruArgs();
    sim_step.dependOn(&sim_run.step);

    const costs_exe = tool(b, "zev-costs", "tools/costs.zig", target, optimize, zev_module);
    costs_exe.root_module.addAnonymousImport("costs.zon", .{ .root_source_file = b.path("costs.zon") });
    const costs_step = b.step("costs", "The structural cost table, compared exactly against costs.zon");
    costs_step.dependOn(&b.addRunArtifact(costs_exe).step);

    const lint_exe = tool(b, "zev-lint", "scripts/lint.zig", b.graph.host, optimize, null);
    const lint_run = b.addRunArtifact(lint_exe);
    lint_run.addArgs(&.{ "src", "tools", "scripts", "bench" });
    lint_run.setCwd(b.path("."));
    const lint_step = b.step("lint", "Function length, loop bounds, the OS-import boundary, public anytype");
    lint_step.dependOn(&lint_run.step);
    lint_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = lint_exe.root_module })).step);

    // Never Debug: a benchmark of assertion-free-of-optimization code
    // measures the wrong thing. ReleaseSafe is what zoxy ships.
    const bench_optimize: std.builtin.OptimizeMode = if (optimize == .debug) .safe else optimize;
    const bench_zev = b.createModule(.{ .root_source_file = b.path("src/root.zig"), .target = target, .optimize = bench_optimize });
    const bench_exe = tool(b, "zev-bench", "bench/main.zig", target, bench_optimize, bench_zev);
    const bench_run = b.addRunArtifact(bench_exe);
    bench_run.setCwd(b.path("."));
    bench_run.addPassthruArgs();
    const bench_step = b.step("bench", "Wall-clock scenarios; -- --compare <ref> is the degradation guard");
    bench_step.dependOn(&bench_run.step);
    const bench_install = b.step("bench-install", "Install the benchmark binary (what --compare builds)");
    bench_install.dependOn(&b.addInstallArtifact(bench_exe, .{}).step);

    const cross_step = b.step("cross", "Compile every backend for Linux and macOS from this host");
    for ([_]std.Target.Query{
        .{ .cpu_arch = .x86_64, .os_tag = .linux },
        .{ .cpu_arch = .aarch64, .os_tag = .linux },
        .{ .cpu_arch = .aarch64, .os_tag = .macos },
        .{ .cpu_arch = .x86_64, .os_tag = .macos },
    }) |query| {
        const cross_target = b.resolveTargetQuery(query);
        const module = b.createModule(.{ .root_source_file = b.path("src/root.zig"), .target = cross_target, .optimize = optimize });
        cross_step.dependOn(&b.addTest(.{ .root_module = module }).step);
    }

    const fmt = b.addFmt(.{ .paths = &.{
        b.path("src"),       b.path("tools"),         b.path("scripts"),   b.path("bench"),
        b.path("build.zig"), b.path("build.zig.zon"), b.path("costs.zon"),
    }, .check = true });
    const fmt_step = b.step("fmt", "The format gate: zig fmt --check");
    fmt_step.dependOn(&fmt.step);

    const ci_step = b.step("ci", "Every gate except the wall-clock bench");
    for ([_]*std.Build.Step{ test_step, sim_step, costs_step, lint_step, cross_step, fmt_step }) |step| {
        ci_step.dependOn(step);
    }
}

/// Tests rooted at `root`, run natively — or, with `-Dlinux-docker`, built
/// for Linux and run in a container with io_uring allowed, so a macOS host
/// exercises the production backend against a real kernel.
fn addTests(
    b: *std.Build,
    step: *std.Build.Step,
    root: []const u8,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    linux_docker: bool,
) void {
    const module = b.createModule(.{ .root_source_file = b.path(root), .target = target, .optimize = optimize });
    const tests = b.addTest(.{ .root_module = module });
    step.dependOn(&b.addRunArtifact(tests).step);
    if (!linux_docker) return;

    const linux_target = b.resolveTargetQuery(.{ .cpu_arch = b.graph.host.result.cpu.arch, .os_tag = .linux });
    const linux_module = b.createModule(.{ .root_source_file = b.path(root), .target = linux_target, .optimize = optimize });
    const linux_tests = b.addTest(.{ .root_module = linux_module });
    // Docker's default seccomp profile blocks io_uring (DESIGN.md §8).
    const docker = b.addSystemCommand(&.{ "docker", "run", "--rm", "--security-opt", "seccomp=unconfined", "--ulimit", "memlock=-1", "--mount" });
    docker.addPrefixedFileArg("type=bind,target=/zev/test,readonly,source=", linux_tests.getEmittedBin());
    docker.addArgs(&.{ "alpine:3", "/zev/test" });
    step.dependOn(&docker.step);
}

fn tool(
    b: *std.Build,
    name: []const u8,
    root: []const u8,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    zev_module: ?*std.Build.Module,
) *std.Build.Step.Compile {
    const module = b.createModule(.{ .root_source_file = b.path(root), .target = target, .optimize = optimize });
    if (zev_module) |zev| module.addImport("zev", zev);
    return b.addExecutable(.{ .name = name, .root_module = module });
}
