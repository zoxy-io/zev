//! `zig build bench -- --compare <ref> [--runs N]`: the benchmark
//! degradation guard (CLAUDE.md). Builds `<ref>` in a git worktree and the
//! working tree, both ReleaseSafe — the configuration zoxy ships — and runs
//! them interleaved on this host, alternating which goes first each round.
//!
//! For each scenario it compares medians of ns per op. A regression needs
//! two things at once:
//!
//!   - the candidate's median is worse by more than twice the baseline's
//!     run-to-run spread — an A/A measurement taken in the same session on
//!     the same host, so the threshold tightens on a quiet machine and
//!     widens on a noisy one. The candidate's own jitter does not raise its
//!     bar;
//!   - every candidate run is slower than every baseline run. Under no real
//!     change that ordering happens by chance once in C(2n, n) — 1 in 252 at
//!     the default five runs — which is what keeps a spread estimated from
//!     few samples from failing identical code.
//!
//! A scenario whose workload differs between the builds (its op count, or
//! its presence) cannot be compared; that fails too, unless the slice says
//! it changed the workload with `--allow-workload-change`.

const std = @import("std");

const assert = std.debug.assert;

const runs_default: u32 = 5;
const runs_max: u32 = 64;
const scenarios_max: u32 = 32;
const work_directory = ".zig-cache/bench-compare";

const Line = struct {
    scenario: []const u8,
    ops: u64,
    ns: u64,
};

const Samples = struct {
    name: []const u8,
    base_ops: u64 = 0,
    candidate_ops: u64 = 0,
    base: [runs_max]f64 = undefined,
    candidate: [runs_max]f64 = undefined,
    base_count: u32 = 0,
    candidate_count: u32 = 0,
};

pub fn run(init: std.process.Init, ref: []const u8, rest: []const []const u8) !u8 {
    const arena = init.arena.allocator();
    const io = init.io;
    var runs = runs_default;
    var allow_kqueue = false;
    var allow_workload_change = false;
    var index: usize = 0;
    while (index < rest.len) : (index += 1) {
        if (std.mem.eql(u8, rest[index], "--allow-kqueue")) {
            allow_kqueue = true;
        } else if (std.mem.eql(u8, rest[index], "--allow-workload-change")) {
            allow_workload_change = true;
        } else if (std.mem.eql(u8, rest[index], "--runs") and index + 1 < rest.len) {
            runs = try std.fmt.parseInt(u32, rest[index + 1], 10);
            index += 1;
        } else {
            std.debug.print("bench: unknown argument {s}\n", .{rest[index]});
            return 2;
        }
    }
    if (runs < 2 or runs > runs_max) {
        std.debug.print("bench: --runs must be in [2, {d}]\n", .{runs_max});
        return 2;
    }
    const cwd = try std.process.currentPathAlloc(io, arena);
    const base_tree = try std.fs.path.join(arena, &.{ cwd, work_directory, "base-tree" });
    const base_prefix = try std.fs.path.join(arena, &.{ cwd, work_directory, "base" });
    const candidate_prefix = try std.fs.path.join(arena, &.{ cwd, work_directory, "candidate" });

    const sha = try command(arena, io, null, &.{ "git", "rev-parse", "--verify", try std.fmt.allocPrint(arena, "{s}^{{commit}}", .{ref}) });
    _ = command(arena, io, null, &.{ "git", "worktree", "remove", "--force", base_tree }) catch {};
    _ = try command(arena, io, null, &.{ "git", "worktree", "add", "--detach", base_tree, std.mem.trim(u8, sha, "\n") });
    defer _ = command(arena, io, null, &.{ "git", "worktree", "remove", "--force", base_tree }) catch {};

    std.debug.print("bench: building {s} ({s}) and the working tree, ReleaseSafe\n", .{ ref, std.mem.trim(u8, sha, "\n") });
    _ = try command(arena, io, base_tree, &.{ "zig", "build", "bench-install", "-Doptimize=ReleaseSafe", "--prefix", base_prefix });
    _ = try command(arena, io, null, &.{ "zig", "build", "bench-install", "-Doptimize=ReleaseSafe", "--prefix", candidate_prefix });
    const base_exe = try std.fs.path.join(arena, &.{ base_prefix, "bin", "zev-bench" });
    const candidate_exe = try std.fs.path.join(arena, &.{ candidate_prefix, "bin", "zev-bench" });

    var samples: [scenarios_max]Samples = undefined;
    var scenario_count: u32 = 0;
    for (0..runs) |round| {
        // ABBA: neither build always runs on a warmer machine.
        const order = if (round % 2 == 0) [2]bool{ false, true } else [2]bool{ true, false };
        for (order) |is_candidate| {
            const exe = if (is_candidate) candidate_exe else base_exe;
            const output = try commandStderr(arena, io, exe, allow_kqueue);
            try collect(arena, output, is_candidate, &samples, &scenario_count);
        }
    }
    return report(samples[0..scenario_count], allow_workload_change);
}

fn collect(arena: std.mem.Allocator, output: []const u8, is_candidate: bool, samples: []Samples, count: *u32) !void {
    var lines = std.mem.splitScalar(u8, output, '\n');
    while (lines.next()) |text| {
        if (std.mem.startsWith(u8, text, "{\"host\"")) std.debug.print("bench: {s} {s}\n", .{ if (is_candidate) "candidate" else "baseline", text });
        if (!std.mem.startsWith(u8, text, "{\"scenario\"")) continue;
        const line = try std.json.parseFromSliceLeaky(Line, arena, text, .{});
        const per_op = @as(f64, @floatFromInt(line.ns)) / @as(f64, @floatFromInt(line.ops));
        const entry = find(samples, count, line.scenario);
        if (is_candidate) {
            entry.candidate_ops = line.ops;
            entry.candidate[entry.candidate_count] = per_op;
            entry.candidate_count += 1;
        } else {
            entry.base_ops = line.ops;
            entry.base[entry.base_count] = per_op;
            entry.base_count += 1;
        }
    }
}

fn find(samples: []Samples, count: *u32, name: []const u8) *Samples {
    for (samples[0..count.*]) |*entry| {
        if (std.mem.eql(u8, entry.name, name)) return entry;
    }
    assert(count.* < samples.len);
    samples[count.*] = .{ .name = name };
    count.* += 1;
    return &samples[count.* - 1];
}

fn report(samples: []Samples, allow_workload_change: bool) u8 {
    var regressions: u32 = 0;
    var incomparable: u32 = 0;
    std.debug.print("\n{s:<22} {s:>12} {s:>12} {s:>9} {s:>10}\n", .{ "scenario", "base ns/op", "cand ns/op", "change", "threshold" });
    for (samples) |*entry| {
        if (entry.base_count == 0 or entry.candidate_count == 0 or entry.base_ops != entry.candidate_ops) {
            std.debug.print("{s:<22} workload differs between the builds: not compared\n", .{entry.name});
            incomparable += 1;
            continue;
        }
        const base = median(entry.base[0..entry.base_count]);
        const candidate = median(entry.candidate[0..entry.candidate_count]);
        const base_runs = entry.base[0..entry.base_count];
        const candidate_runs = entry.candidate[0..entry.candidate_count];
        const spread = (max(base_runs) - min(base_runs)) / base;
        const threshold = 2 * spread;
        const change = (candidate - base) / base;
        const separated = min(candidate_runs) > max(base_runs);
        const regressed = change > threshold and separated;
        const verdict = if (regressed) "REGRESSION" else "ok";
        if (regressed) regressions += 1;
        std.debug.print("{s:<22} {d:>12.1} {d:>12.1} {d:>8.1}% {d:>9.1}% {s}\n", .{
            entry.name, base, candidate, change * 100, threshold * 100, verdict,
        });
    }
    if (incomparable != 0 and !allow_workload_change) {
        std.debug.print("\nbench: {d} scenario(s) could not be compared; pass --allow-workload-change if this slice changed them\n", .{incomparable});
        return 1;
    }
    if (regressions != 0) {
        std.debug.print("\nbench: {d} regression(s). A slowdown lands only on purpose: say why in the commit, with these numbers.\n", .{regressions});
        return 1;
    }
    std.debug.print("\nbench: no regression beyond twice the baseline's own spread\n", .{});
    return 0;
}

fn median(values: []f64) f64 {
    assert(values.len >= 1);
    std.mem.sort(f64, values, {}, std.sort.asc(f64));
    if (values.len % 2 == 1) return values[values.len / 2];
    return (values[values.len / 2 - 1] + values[values.len / 2]) / 2;
}

fn max(values: []const f64) f64 {
    var result = values[0];
    for (values) |value| result = @max(result, value);
    return result;
}

fn min(values: []const f64) f64 {
    var result = values[0];
    for (values) |value| result = @min(result, value);
    return result;
}

fn command(arena: std.mem.Allocator, io: std.Io, cwd: ?[]const u8, argv: []const []const u8) ![]const u8 {
    const result = try std.process.run(arena, io, .{
        .argv = argv,
        .cwd = if (cwd) |path| .{ .path = path } else .inherit,
    });
    if (!result.term.success()) {
        std.debug.print("bench: `{s}` failed:\n{s}\n", .{ argv[0], result.stderr });
        return error.CommandFailed;
    }
    return result.stdout;
}

fn commandStderr(arena: std.mem.Allocator, io: std.Io, exe: []const u8, allow_kqueue: bool) ![]const u8 {
    const argv: []const []const u8 = if (allow_kqueue) &.{ exe, "--allow-kqueue" } else &.{exe};
    const result = try std.process.run(arena, io, .{ .argv = argv });
    if (!result.term.success()) {
        std.debug.print("bench: {s} failed:\n{s}\n", .{ exe, result.stderr });
        return error.CommandFailed;
    }
    return result.stderr;
}
