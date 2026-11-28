//! `zig build costs`: the structural cost table (docs/TIGER_STYLE.md,
//! Performance is a gate). Each scenario runs on the simulator with no
//! faults, so its counts are exact on every host: submissions (SQEs),
//! completions (CQEs), cancels and their completions, reaps (one
//! `io_uring_enter` each on the production backend), clock reads and timer
//! re-queues — plus the bytes a caller embeds per slot.
//!
//! The table is compared exactly against `costs.zon`. Any difference fails,
//! and the actual table is printed so the update lands in the same commit.
//!
//! What the simulator cannot count, the production backend adds on top:
//! `reaps` is a lower bound on `io_uring_enter` calls — a submission queue
//! that fills mid-tick is flushed with one more — and each dial costs one
//! synchronous `socket(2)` before its SQE. The production sizes of `Op` and
//! `DatagramOp` are comptime-asserted in `src/root.zig`, so `zig build
//! cross` checks them from any host.

const std = @import("std");
const zev = @import("zev");

const assert = std.debug.assert;

const Simulator = zev.Simulator;
const Io = zev.Loop(Simulator);

const Counts = struct {
    name: []const u8,
    submissions: u64,
    completions: u64,
    cancel_submissions: u64,
    cancel_completions: u64,
    reaps: u64,
    clock_reads: u64,
    timer_requeues: u64,
};

const Sizes = struct {
    timer: u64,
    post: u64,
    owner: u64,
    simulator_op: u64,
    simulator_datagram_op: u64,
};

const Table = struct {
    scenarios: []const Counts,
    sizes: Sizes,
};

const expected: Table = @import("costs.zon");

pub fn main(init: std.process.Init) !u8 {
    var scenarios: [scenario_list.len]Counts = undefined;
    inline for (scenario_list, 0..) |entry, index| {
        scenarios[index] = try measure(init.gpa, entry[0], entry[1]);
    }
    const actual: Table = .{ .scenarios = &scenarios, .sizes = sizes() };
    if (equal(&expected, &actual)) {
        std.debug.print("costs: {d} scenarios match costs.zon\n", .{scenarios.len});
        return 0;
    }
    std.debug.print("costs: the table differs from costs.zon. If the change is intended, " ++
        "replace costs.zon with the table below and say why in the commit:\n\n", .{});
    print(&actual);
    return 1;
}

const scenario_list = .{
    .{ "an idle tick", idleTick },
    .{ "one send and one receive", sendAndReceive },
    .{ "a timer moved later 1000 times, then fired", timerMovedLater },
    .{ "a timer moved earlier, then fired", timerMovedEarlier },
    .{ "a cancelled accept", cancelledAccept },
    .{ "a post", onePost },
};

/// The counts one scenario's body produces. A body with setup it does not
/// price zeroes the counters once the setup is done.
fn measure(allocator: std.mem.Allocator, comptime name: []const u8, comptime body: fn (*Io) anyerror!void) !Counts {
    var loop: Io = undefined;
    try loop.init(allocator, options());
    defer loop.deinit(allocator);
    loop.counters = .{};
    try body(&loop);
    const counts = loop.counters;
    return .{
        .name = name,
        .submissions = counts.submissions,
        .completions = counts.completions,
        .cancel_submissions = counts.cancel_submissions,
        .cancel_completions = counts.cancel_completions,
        .reaps = counts.reaps,
        .clock_reads = counts.clock_reads,
        .timer_requeues = counts.timer_requeues,
    };
}

fn options() Io.Options {
    return .{
        .ops_max = 8,
        .cancels_max = 8,
        .timers_max = 8,
        .submission_entries = 8,
        .buffer_count = 0,
        .buffer_bytes = 0,
        .backend = .{
            .seed = 0,
            .sockets_max = 4,
            .listeners_max = 1,
            .udp_sockets_max = 0,
            .socket_buffer_bytes = 64,
            .datagrams_max = 0,
            .datagram_bytes_max = 0,
            .files_max = 0,
            .file_bytes_max = 0,
            .notifiers_max = 0,
            .faults = Simulator.Faults.none,
        },
    };
}

fn idleTick(loop: *Io) !void {
    try loop.tick(.nowait);
}

const Pair = struct {
    owner: Io.Owner = .{},
    accept: Io.Op = .{},
    connect: Io.Op = .{},
    send: Io.Op = .{},
    recv: Io.Op = .{},
    server: ?zev.Socket = null,
    client: ?zev.Socket = null,
    buffer: [8]u8 = undefined,

    fn onAccept(pair: *Pair, outcome: zev.Accept) void {
        pair.server = outcome.value catch unreachable;
    }

    fn onConnect(pair: *Pair, outcome: zev.Connect) void {
        pair.client = outcome.value catch unreachable;
    }

    fn onSend(pair: *Pair, outcome: zev.Send) void {
        _ = pair;
        assert((outcome.value catch unreachable) == 4);
    }

    fn onRecv(pair: *Pair, outcome: zev.Recv) void {
        _ = pair;
        assert((outcome.value catch unreachable) == 4);
    }
};

fn sendAndReceive(loop: *Io) !void {
    const listener = try loop.listen(&.{ .ip = .{ .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = 0 } } }, .{ .backlog = 1, .reuse_port = false });
    defer loop.closeListener(listener);
    const address: zev.Address = .{ .ip = loop.listenerAddress(listener) };
    var pair: Pair = .{};
    loop.accept(Pair, .accept, &pair, listener, Pair.onAccept);
    loop.connect(Pair, .connect, &pair, &address, Pair.onConnect);
    try loop.run();
    // The setup is not what this scenario prices.
    loop.counters = .{};
    loop.send(Pair, .send, &pair, pair.client.?, "cost", Pair.onSend);
    loop.recv(Pair, .recv, &pair, pair.server.?, &pair.buffer, Pair.onRecv);
    try loop.run();
    loop.closeSocket(pair.client.?);
    loop.closeSocket(pair.server.?);
}

const Clock = struct {
    owner: Io.Owner = .{},
    timer: Io.Timer = .{},
    post_cell: Io.Post = .{},
    fired: u32 = 0,

    fn onFire(clock: *Clock) void {
        clock.fired += 1;
    }
};

fn timerMovedLater(loop: *Io) !void {
    var clock: Clock = .{};
    const start = loop.now();
    for (0..1000) |index| {
        loop.timerSet(Clock, .timer, &clock, start + 1000 + index, Clock.onFire);
    }
    try loop.run();
    assert(clock.fired == 1);
}

fn timerMovedEarlier(loop: *Io) !void {
    var clock: Clock = .{};
    const start = loop.now();
    loop.timerSet(Clock, .timer, &clock, start + 5000, Clock.onFire);
    loop.timerSet(Clock, .timer, &clock, start + 1000, Clock.onFire);
    try loop.run();
    assert(clock.fired == 1);
}

const Acceptor = struct {
    owner: Io.Owner = .{},
    accept: Io.Op = .{},

    fn onAccept(acceptor: *Acceptor, outcome: zev.Accept) void {
        _ = acceptor;
        assert(outcome.value == error.Canceled);
    }
};

fn cancelledAccept(loop: *Io) !void {
    const listener = try loop.listen(&.{ .ip = .{ .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = 0 } } }, .{ .backlog = 1, .reuse_port = false });
    defer loop.closeListener(listener);
    var acceptor: Acceptor = .{};
    loop.accept(Acceptor, .accept, &acceptor, listener, Acceptor.onAccept);
    loop.cancel(Acceptor, .accept, &acceptor);
    try loop.run();
}

fn onePost(loop: *Io) !void {
    var clock: Clock = .{};
    loop.post(Clock, .post_cell, &clock, Clock.onFire);
    try loop.run();
    assert(clock.fired == 1);
}

fn sizes() Sizes {
    return .{
        .timer = @sizeOf(Io.Timer),
        .post = @sizeOf(Io.Post),
        .owner = @sizeOf(Io.Owner),
        .simulator_op = @sizeOf(Io.Op),
        .simulator_datagram_op = @sizeOf(Io.DatagramOp),
    };
}

fn equal(a: *const Table, b: *const Table) bool {
    if (a.scenarios.len != b.scenarios.len) return false;
    for (a.scenarios, b.scenarios) |x, y| {
        if (!std.mem.eql(u8, x.name, y.name)) return false;
        inline for (@typeInfo(Counts).@"struct".field_names[1..]) |field| {
            if (@field(x, field) != @field(y, field)) return false;
        }
    }
    inline for (@typeInfo(Sizes).@"struct".field_names) |field| {
        if (@field(a.sizes, field) != @field(b.sizes, field)) return false;
    }
    return true;
}

fn print(table: *const Table) void {
    std.debug.print(".{{\n    .scenarios = .{{\n", .{});
    for (table.scenarios) |counts| {
        std.debug.print("        .{{\n            .name = \"{s}\",\n", .{counts.name});
        inline for (@typeInfo(Counts).@"struct".field_names[1..]) |field| {
            std.debug.print("            .{s} = {d},\n", .{ field, @field(counts, field) });
        }
        std.debug.print("        }},\n", .{});
    }
    std.debug.print("    }},\n    .sizes = .{{\n", .{});
    inline for (@typeInfo(Sizes).@"struct".field_names) |field| {
        std.debug.print("        .{s} = {d},\n", .{ field, @field(table.sizes, field) });
    }
    std.debug.print("    }},\n}}\n", .{});
}
