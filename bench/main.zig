//! `zig build bench`: wall-clock scenarios on the production backend, and
//! the benchmark degradation guard (CLAUDE.md).
//!
//!   zig build bench                      run every scenario once, print JSON
//!   zig build bench -- --compare <ref>   A/B against <ref>, interleaved
//!
//! The scenarios are where the research found event loops differ: timer
//! churn, echo ping-pong at 1, 100 and 1000 connections, a cancel storm, an
//! accept burst, and provided-buffer receives with most sockets idle. Only
//! io_uring is measured; kqueue numbers would describe macOS, not
//! production, so they run only with `--allow-kqueue`, as a smoke test.

const builtin = @import("builtin");
const std = @import("std");
const zev = @import("zev");

const compare = @import("compare.zig");

const assert = std.debug.assert;

const Io = zev.Loop(zev.Platform);

pub const Result = struct {
    scenario: []const u8,
    ops: u64,
    ns: u64,
};

const pairs_max: u32 = 1000;
const timers_count: u32 = 4096;

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    var allow_kqueue = false;
    var index: usize = 1;
    while (index < args.len) : (index += 1) {
        if (std.mem.eql(u8, args[index], "--compare")) {
            if (index + 1 >= args.len) return usage();
            return compare.run(init, args[index + 1], args[index + 2 ..]);
        }
        if (std.mem.eql(u8, args[index], "--allow-kqueue")) {
            allow_kqueue = true;
            continue;
        }
        return usage();
    }
    if (zev.Platform == void) {
        std.debug.print("bench: no production backend for this target\n", .{});
        return 2;
    }
    if (Io.authority != .defining and !allow_kqueue) {
        std.debug.print("bench: {s} is not measured (CLAUDE.md); pass --allow-kqueue to smoke-test it\n", .{Io.backend_name});
        return 2;
    }
    raiseFdLimit();
    try runScenarios(init.gpa);
    return 0;
}

fn usage() u8 {
    std.debug.print("usage: bench [--allow-kqueue] | bench --compare <git-ref> [--runs N]\n", .{});
    return 2;
}

fn runScenarios(allocator: std.mem.Allocator) !void {
    const scenarios = .{
        .{ "timer_churn_4096", timerChurn },
        .{ "echo_1", Echo(1).run },
        .{ "echo_100", Echo(100).run },
        .{ "echo_1000", Echo(1000).run },
        .{ "cancel_storm_1000", cancelStorm },
        .{ "accept_burst_500", acceptBurst },
        .{ "head_receives_1000", headReceives },
    };
    printHost();
    inline for (scenarios) |entry| {
        var loop: Io = undefined;
        // The cancel storm queues more SQEs in one tick than the queue
        // holds, so the inline flush — what wedged zio — is in its window.
        const depth: u16 = if (comptime std.mem.eql(u8, entry[0], "cancel_storm_1000")) 256 else 4096;
        try loop.init(allocator, options(depth));
        defer loop.deinit(allocator);
        const result = try entry[1](&loop);
        std.debug.assert(result.ops >= 1);
        // One JSON line per scenario on stderr, which `--compare` parses.
        std.debug.print("{{\"scenario\":\"{s}\",\"ops\":{d},\"ns\":{d}}}\n", .{ entry[0], result.ops, result.ns });
    }
}

fn options(submission_entries: u16) Io.Options {
    return .{
        .ops_max = 8192,
        .cancels_max = 4096,
        .timers_max = timers_count,
        .submission_entries = submission_entries,
        .buffer_count = 1024,
        .buffer_bytes = 512,
        .backend = .{},
    };
}

/// What the evidence rule needs beside the numbers: kernel, machine, and
/// the ring the backend actually got (DESIGN.md §8).
fn printHost() void {
    const name = std.posix.uname();
    const release = std.mem.sliceTo(&name.release, 0);
    const machine = std.mem.sliceTo(&name.machine, 0);
    std.debug.print("{{\"host\":\"{s}\",\"kernel\":\"{s}\",\"backend\":\"{s}\"}}\n", .{ machine, release, Io.backend_name });
}

fn raiseFdLimit() void {
    var limit = std.posix.getrlimit(.NOFILE) catch return;
    limit.cur = limit.max;
    std.posix.setrlimit(.NOFILE, limit) catch {};
}

fn elapsed(loop: *Io, start: u64) u64 {
    return loop.backend.nowNs() - start;
}

fn drive(loop: *Io, comptime Context: type, context: *const Context, comptime done: fn (*const Context) bool) !void {
    var ticks: u64 = 0;
    while (!done(context)) : (ticks += 1) {
        if (ticks > 100_000_000) return error.BenchStalled;
        try loop.tick(.wait);
    }
}

// --- Timer churn: the generic layer alone, no syscalls ---------------------

const Churner = struct {
    owner: Io.Owner = .{},
    timer: Io.Timer = .{},

    fn onFire(churner: *Churner) void {
        _ = churner;
    }
};

fn timerChurn(loop: *Io) !Result {
    const churners = try std.heap.page_allocator.alloc(Churner, timers_count);
    defer std.heap.page_allocator.free(churners);
    for (churners) |*churner| churner.* = .{};
    const rounds: u32 = 1024;
    const far = loop.now() + std.time.ns_per_hour;
    for (churners, 0..) |*churner, index| {
        loop.timerSet(Churner, .timer, churner, far + index, Churner.onFire);
    }
    const start = loop.backend.nowNs();
    for (0..rounds) |round| {
        for (churners, 0..) |*churner, index| churn(loop, churner, index, round, far);
        // Fires the timers made due this round, and re-queues none.
        try loop.tick(.nowait);
    }
    const ns = elapsed(loop, start);
    for (churners) |*churner| loop.timerStop(Churner, .timer, churner);
    return .{ .scenario = "", .ops = @as(u64, rounds) * timers_count, .ns = ns };
}

/// One timer operation of the mix an idle-timeout workload produces: most
/// deadlines move later (a store), every sixteenth moves before its key (a
/// decrease), every sixty-fourth is stopped and set again (a removal and an
/// insert), and one in 256 per round comes due and fires.
fn churn(loop: *Io, churner: *Churner, index: usize, round: usize, far: u64) void {
    if (index % 256 == round % 256) {
        return loop.timerSet(Churner, .timer, churner, loop.now(), Churner.onFire);
    }
    if (index % 64 == 0) loop.timerStop(Churner, .timer, churner);
    if (index % 16 == 0 and churner.timer.armed()) {
        return loop.timerSet(Churner, .timer, churner, churner.timer.key_ns - 1, Churner.onFire);
    }
    const later = far + @as(u64, round) * 1000 + index;
    loop.timerSet(Churner, .timer, churner, @max(later, churner.timer.deadline_ns + 1), Churner.onFire);
}

// --- Connected pairs --------------------------------------------------------

const Pairs = struct {
    owner: Io.Owner = .{},
    accept: Io.Op = .{},
    listener: zev.Listener = undefined,
    address: zev.Address = undefined,
    servers: []zev.Socket,
    clients: []zev.Socket,
    accepted: u32 = 0,
    connectors: []Connector,
    loop: *Io,

    fn open(pairs: *Pairs) !void {
        const loop = pairs.loop;
        pairs.listener = try loop.listen(&.{ .ip = .{ .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = 0 } } }, .{ .backlog = 4096, .reuse_port = false });
        pairs.address = .{ .ip = loop.listenerAddress(pairs.listener) };
        loop.accept(Pairs, .accept, pairs, pairs.listener, onAccept);
        for (pairs.connectors, 0..) |*connector, index| {
            connector.* = .{ .pairs = pairs, .index = @intCast(index) };
            loop.connect(Connector, .connect, connector, &pairs.address, Connector.onConnect);
        }
        try drive(loop, Pairs, pairs, opened);
    }

    fn opened(pairs: *const Pairs) bool {
        if (pairs.accepted < pairs.servers.len) return false;
        for (pairs.connectors) |connector| {
            if (!connector.connected) return false;
        }
        return true;
    }

    fn onAccept(pairs: *Pairs, outcome: zev.Accept) void {
        const socket = outcome.value catch @panic("bench: accept failed");
        pairs.servers[pairs.accepted] = socket;
        pairs.loop.setNodelay(socket) catch {};
        pairs.accepted += 1;
        if (pairs.accepted < pairs.servers.len) pairs.loop.accept(Pairs, .accept, pairs, pairs.listener, onAccept);
    }

    fn close(pairs: *Pairs) void {
        for (pairs.servers[0..pairs.accepted]) |socket| pairs.loop.closeSocket(socket);
        for (pairs.connectors) |connector| {
            if (connector.connected) pairs.loop.closeSocket(pairs.clients[connector.index]);
        }
        pairs.loop.closeListener(pairs.listener);
    }
};

const Connector = struct {
    owner: Io.Owner = .{},
    connect: Io.Op = .{},
    pairs: *Pairs,
    index: u32,
    connected: bool = false,

    fn onConnect(connector: *Connector, outcome: zev.Connect) void {
        const socket = outcome.value catch @panic("bench: connect failed");
        connector.pairs.clients[connector.index] = socket;
        connector.pairs.loop.setNodelay(socket) catch {};
        connector.connected = true;
    }
};

fn openPairs(loop: *Io, count: u32, storage: *PairStorage) !*Pairs {
    assert(count <= pairs_max);
    storage.pairs = .{
        .servers = storage.servers[0..count],
        .clients = storage.clients[0..count],
        .connectors = storage.connectors[0..count],
        .loop = loop,
    };
    try storage.pairs.open();
    return &storage.pairs;
}

const PairStorage = struct {
    pairs: Pairs = undefined,
    servers: [pairs_max]zev.Socket = undefined,
    clients: [pairs_max]zev.Socket = undefined,
    connectors: [pairs_max]Connector = undefined,
};

var pair_storage: PairStorage = .{};

// --- Echo ping-pong ---------------------------------------------------------

const message_bytes: u32 = 64;

const Bouncer = struct {
    owner: Io.Owner = .{},
    recv: Io.Op = .{},
    send: Io.Op = .{},
    loop: *Io,
    socket: zev.Socket,
    buffer: [message_bytes]u8 = @splat(7),
    held: u32 = 0,
    sent: u32 = 0,
    rounds_left: u32,
    initiator: bool,

    fn start(bouncer: *Bouncer) void {
        if (bouncer.initiator) {
            bouncer.held = message_bytes;
            return bouncer.armSend();
        }
        bouncer.armRecv();
    }

    fn armRecv(bouncer: *Bouncer) void {
        bouncer.loop.recv(Bouncer, .recv, bouncer, bouncer.socket, bouncer.buffer[bouncer.held..], onRecv);
    }

    fn armSend(bouncer: *Bouncer) void {
        bouncer.loop.send(Bouncer, .send, bouncer, bouncer.socket, bouncer.buffer[bouncer.sent..bouncer.held], onSend);
    }

    fn onRecv(bouncer: *Bouncer, outcome: zev.Recv) void {
        bouncer.held += outcome.value catch @panic("bench: recv failed");
        if (bouncer.held < message_bytes) return bouncer.armRecv();
        if (bouncer.initiator) {
            bouncer.rounds_left -= 1;
            if (bouncer.rounds_left == 0) return;
        }
        bouncer.sent = 0;
        bouncer.armSend();
    }

    fn onSend(bouncer: *Bouncer, outcome: zev.Send) void {
        bouncer.sent += outcome.value catch @panic("bench: send failed");
        if (bouncer.sent < bouncer.held) return bouncer.armSend();
        bouncer.held = 0;
        bouncer.sent = 0;
        // The responder's last echo is answered by no one: it stops here.
        if (!bouncer.initiator and bouncer.rounds_left == 1) return;
        if (!bouncer.initiator) bouncer.rounds_left -= 1;
        bouncer.armRecv();
    }
};

fn Echo(comptime connections: u32) type {
    return struct {
        const rounds: u32 = @max(20_000 / connections, 20);

        fn run(loop: *Io) !Result {
            const pairs = try openPairs(loop, connections, &pair_storage);
            defer pairs.close();
            var bouncers: [2 * connections]Bouncer = undefined;
            for (0..connections) |index| {
                bouncers[2 * index] = .{ .loop = loop, .socket = pairs.clients[index], .rounds_left = rounds, .initiator = true };
                bouncers[2 * index + 1] = .{ .loop = loop, .socket = pairs.servers[index], .rounds_left = rounds, .initiator = false };
            }
            const start = loop.backend.nowNs();
            for (&bouncers) |*bouncer| bouncer.start();
            try drive(loop, Io, loop, idle);
            return .{ .scenario = "", .ops = @as(u64, connections) * rounds, .ns = elapsed(loop, start) };
        }
    };
}

fn idle(loop: *const Io) bool {
    return loop.ops_in_flight == 0;
}

fn cancelsSettled(loop: *const Io) bool {
    return loop.ops_in_flight == 0 and loop.cancels_in_flight == 0;
}

// --- Cancel storm -----------------------------------------------------------

const Idler = struct {
    owner: Io.Owner = .{},
    recv: Io.Op = .{},
    buffer: [16]u8 = undefined,

    fn onRecv(idler: *Idler, outcome: zev.Recv) void {
        _ = idler;
        _ = outcome.value catch |err| assert(err == error.Canceled);
    }
};

fn cancelStorm(loop: *Io) !Result {
    const pairs = try openPairs(loop, pairs_max, &pair_storage);
    defer pairs.close();
    var idlers: [pairs_max]Idler = undefined;
    // A round's measured window is about 140 µs on the bench host, so the
    // run's total window must be long enough that a sub-millisecond hiccup
    // cannot decide the guard's spread. At 8 rounds (about 1 ms) 9 of 20
    // pinned runs there came in 20–40% slow; at 256 (about 36 ms, within
    // the socket scenarios' 25–55 ms) all 20 fell within 2.4% of each other.
    const rounds: u32 = 256;
    var ns: u64 = 0;
    for (0..rounds) |_| {
        for (&idlers, pairs.servers) |*idler, socket| {
            idler.* = .{};
            loop.recv(Idler, .recv, idler, socket, &idler.buffer, Idler.onRecv);
        }
        try loop.tick(.nowait);
        const start = loop.backend.nowNs();
        for (&idlers) |*idler| loop.cancel(Idler, .recv, idler);
        try drive(loop, Io, loop, cancelsSettled);
        ns += elapsed(loop, start);
    }
    return .{ .scenario = "", .ops = @as(u64, rounds) * pairs_max, .ns = ns };
}

// --- Accept burst -----------------------------------------------------------

fn acceptBurst(loop: *Io) !Result {
    const count: u32 = 500;
    const rounds: u32 = 8;
    var ns: u64 = 0;
    for (0..rounds) |_| {
        const start = loop.backend.nowNs();
        const pairs = try openPairs(loop, count, &pair_storage);
        ns += elapsed(loop, start);
        pairs.close();
    }
    return .{ .scenario = "", .ops = @as(u64, rounds) * count, .ns = ns };
}

// --- Provided-buffer receives, most sockets idle ----------------------------

const head_bytes: u32 = 128;

var head_bytes_received: u64 = 0;

const HeadReader = struct {
    owner: Io.Owner = .{},
    recv: Io.Op = .{},
    loop: *Io,
    socket: zev.Socket,

    fn arm(reader: *HeadReader) void {
        reader.loop.recvSelect(HeadReader, .recv, reader, reader.socket, onRecv);
    }

    fn onRecv(reader: *HeadReader, outcome: zev.RecvSelect) void {
        const selected = outcome.value catch |err| {
            assert(err == error.Canceled);
            return;
        };
        head_bytes_received += selected.len;
        reader.loop.bufferReturn(selected.buffer_id);
        reader.arm();
    }
};

const HeadWriter = struct {
    owner: Io.Owner = .{},
    send: Io.Op = .{},
    bytes: [head_bytes]u8 = @splat('h'),
    sent: u32 = 0,

    fn onSend(writer: *HeadWriter, outcome: zev.Send) void {
        writer.sent += outcome.value catch @panic("bench: send failed");
    }
};

fn headReceives(loop: *Io) !Result {
    const pairs = try openPairs(loop, pairs_max, &pair_storage);
    defer pairs.close();
    var readers: [pairs_max]HeadReader = undefined;
    var writers: [pairs_max / 10]HeadWriter = undefined;
    for (&readers, pairs.servers) |*reader, socket| {
        reader.* = .{ .loop = loop, .socket = socket };
        reader.arm();
    }
    const rounds: u32 = 200;
    head_bytes_received = 0;
    const start = loop.backend.nowNs();
    for (0..rounds) |round| {
        for (&writers, 0..) |*writer, index| {
            writer.* = .{};
            // A different tenth of the clients speaks each round.
            const client = pairs.clients[(index * 10 + round) % pairs_max];
            loop.send(HeadWriter, .send, writer, client, &writer.bytes, HeadWriter.onSend);
        }
        try drive(loop, [pairs_max / 10]HeadWriter, &writers, headsSent);
    }
    // The window closes when the last head has arrived, not when it was sent.
    const expected: u64 = @as(u64, rounds) * (pairs_max / 10) * head_bytes;
    try drive(loop, u64, &expected, headsArrived);
    const ns = elapsed(loop, start);
    for (&readers) |*reader| loop.cancel(HeadReader, .recv, reader);
    try drive(loop, Io, loop, cancelsSettled);
    return .{ .scenario = "", .ops = @as(u64, rounds) * (pairs_max / 10), .ns = ns };
}

fn headsArrived(expected: *const u64) bool {
    return head_bytes_received >= expected.*;
}

fn headsSent(writers: *const [pairs_max / 10]HeadWriter) bool {
    for (writers) |writer| {
        if (writer.send.armed()) return false;
    }
    return true;
}
