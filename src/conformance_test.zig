//! Runs the conformance suite on the simulator and on the host's real
//! backend: kqueue on macOS, io_uring on Linux (DESIGN.md §10).

const builtin = @import("builtin");
const std = @import("std");

const conformance = @import("conformance.zig");
const root = @import("root.zig");

const Simulator = root.Simulator;

fn simulatorOptions(seed: u64, faults: Simulator.Faults) conformance.Suite(Simulator).Io.Options {
    return .{
        .ops_max = 64,
        .cancels_max = 16,
        .timers_max = 16,
        .submission_entries = 64,
        .buffer_count = 2,
        .buffer_bytes = 64,
        .backend = .{
            .seed = seed,
            .sockets_max = 16,
            .listeners_max = 4,
            .udp_sockets_max = 4,
            .socket_buffer_bytes = 256,
            .datagrams_max = 8,
            .datagram_bytes_max = 128,
            .files_max = 1,
            .file_bytes_max = 256,
            .notifiers_max = 1,
            .faults = faults,
        },
    };
}

test "conformance: simulator, no faults" {
    try conformance.Suite(Simulator).runAll(std.testing.allocator, simulatorOptions(1, Simulator.Faults.none));
}

test "conformance: simulator, delayed and reordered completions" {
    var faults = Simulator.Faults.none;
    faults.delay_ns_max = 2 * std.time.ns_per_ms;
    faults.tick_ns_max = 100 * std.time.ns_per_us;
    faults.partial_ppm = 500_000;
    for (0..8) |seed| {
        try conformance.Suite(Simulator).runAll(std.testing.allocator, simulatorOptions(seed, faults));
    }
}

test "conformance: platform backend" {
    if (root.Platform == void) return error.SkipZigTest;
    const Suite = conformance.Suite(root.Platform);
    try Suite.runAll(std.testing.allocator, .{
        .ops_max = 64,
        .cancels_max = 16,
        .timers_max = 16,
        .submission_entries = 64,
        // Not a power of two: the ring rounds itself up and holds exactly these.
        .buffer_count = 3,
        .buffer_bytes = 64,
        .backend = .{},
    });
}
