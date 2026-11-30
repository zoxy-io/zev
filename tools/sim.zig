//! `zig build sim -- [seed] [iterations]`: seeded workloads on the simulator
//! (DESIGN.md §10). Each seed draws its own faults and its own workload —
//! dialling clients with dial and idle deadlines, an echoing server with an
//! idle deadline, cancels racing completions — and checks:
//!
//!   - every armed op delivers exactly once (the loop asserts it; the
//!     harness also counts arms against deliveries);
//!   - every byte a client receives is the prefix of what it sent;
//!   - every owner drains, every socket is closed, nothing is left armed;
//!   - the same seed replays the same trace, delivery for delivery.
//!
//! One seed in eight also strands the ops of one kind mid-run, ops the
//! backend took and will never deliver. Those runs end in `Deadlock` with
//! the stranded ops still armed, and check instead that every owner left
//! holding one reached its own backstop (a deadline, or the acceptor's
//! cancel), and that every arm is a delivery or a stranded op.
//!
//! A failure prints its seed; `zig build sim -- <seed>` replays it.

const std = @import("std");
const zev = @import("zev");

const assert = std.debug.assert;

const Simulator = zev.Simulator;
const Io = zev.Loop(Simulator);

const clients_max: u32 = 24;
const sessions_max: u32 = 24;
const message_bytes_max: u32 = 512;
const chunk_bytes_max: u32 = 97;

var current_seed: u64 = 0;

/// Totals across every seed, so a run shows what it exercised.
var totals: struct {
    completions: u64 = 0,
    cancels: u64 = 0,
    timer_fires: u64 = 0,
    drains: u64 = 0,
    echoed_in_full: u64 = 0,
    clients: u64 = 0,
    pressure: u64 = 0,
    strands: u64 = 0,
} = .{};

pub const panic = std.debug.FullPanic(onPanic);

fn onPanic(message: []const u8, first_trace_address: ?usize) noreturn {
    std.debug.print("\nsim: seed {d} failed — replay with `zig build sim -- {d}`\n", .{ current_seed, current_seed });
    std.debug.defaultPanic(message, first_trace_address);
}

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const first: u64 = if (args.len >= 2) try std.fmt.parseInt(u64, args[1], 10) else 0;
    const iterations: u64 = if (args.len >= 3) try std.fmt.parseInt(u64, args[2], 10) else if (args.len >= 2) 1 else 256;
    var seed = first;
    while (seed < first + iterations) : (seed += 1) {
        current_seed = seed;
        const trace = runSeed(init.gpa, seed) catch |err| {
            std.debug.print("sim: seed {d} failed: {t} — replay with `zig build sim -- {d}`\n", .{ seed, err, seed });
            return 1;
        };
        const replay = try runSeed(init.gpa, seed);
        if (trace != replay) {
            std.debug.print("sim: seed {d} is not deterministic ({x} then {x})\n", .{ seed, trace, replay });
            return 1;
        }
    }
    std.debug.print("sim: {d} seeds passed, from {d}: {d} completions, {d} cancels, {d} timer fires, " ++
        "{d} drains, {d} fd-limit accepts, {d} stranding runs, {d} of {d} clients echoed in full\n", .{
        iterations,                first,              totals.completions / 2, totals.cancels / 2,
        totals.timer_fires / 2,    totals.drains / 2,  totals.pressure / 2,    totals.strands / 2,
        totals.echoed_in_full / 2, totals.clients / 2,
    });
    return 0;
}

const Failure = error{ Corrupted, Leaked, Unbalanced, Unbackstopped } ||
    zev.ReapError || zev.ListenError || Simulator.InitError;

/// One workload under one seed, returning its trace hash.
fn runSeed(allocator: std.mem.Allocator, seed: u64) Failure!u64 {
    var draw = Simulator.Prng.init(seed ^ 0x5a5a_5a5a);
    // Its own stream, so a seed's workload and faults are the same whether
    // or not it strands.
    var strand_draw = Simulator.Prng.init(seed ^ 0x57a4_d5ee);
    const strand_at: ?u64 = if (strand_draw.below(8) == 0) 1 + strand_draw.below(150) else null;
    // A stranding run ends with ops still armed, which `deinit` refuses:
    // an arena takes its tables back instead. Every other run allocates
    // from `allocator`, whose leak checks then see `deinit`.
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    const tables = if (strand_at == null) allocator else arena.allocator();
    var loop: Io = undefined;
    try loop.init(tables, options(seed, faultsFor(&draw)));
    var harness: Harness = .{ .loop = &loop, .draw = draw, .trace = std.hash.Wyhash.init(seed) };
    harness.strand_at = strand_at;
    harness.strand_draw = strand_draw;
    try harness.start();
    loop.run() catch |err| {
        // Only what was stranded may leave the loop with nothing it can do.
        if (err != error.Deadlock or harness.stranded_kind == null) return err;
    };
    if (harness.stranded_kind) |_| {
        try harness.checkStranded();
        totals.strands += 1;
    } else {
        try harness.check();
    }
    // Last, so the counters and the trace are read first. A seed drawn to
    // strand that never did still deinits, into its arena.
    defer if (harness.stranded_kind == null) loop.deinit(tables);
    totals.completions += loop.counters.completions;
    totals.cancels += loop.counters.cancel_submissions;
    totals.timer_fires += loop.counters.timer_fires;
    totals.drains += loop.counters.drains_run;
    totals.clients += harness.clients_count;
    totals.pressure += harness.pressure;
    for (harness.clients[0..harness.clients_count]) |client| {
        totals.echoed_in_full += @intFromBool(client.received == client.message_len);
    }
    return harness.trace.final();
}

fn faultsFor(draw: *Simulator.Prng) Simulator.Faults {
    return .{
        .delay_ns_max = draw.below(5 * std.time.ns_per_ms),
        .tick_ns_max = draw.below(200 * std.time.ns_per_us),
        .partial_ppm = @intCast(draw.below(600_000)),
        .reset_ppm = @intCast(draw.below(2_000)),
        .refuse_ppm = @intCast(draw.below(50_000)),
        .black_hole_ppm = @intCast(draw.below(50_000)),
        .drop_ppm = 0,
        .datagram_delay_ns_max = 0,
        .fd_limit_ppm = @intCast(draw.below(100_000)),
        .unreachable_ppm = @intCast(draw.below(30_000)),
        .gso_refused_ppm = 0,
        // The workload is streams alone: no datagram ever crosses it, so the
        // datagram knobs are inert here until it grows one.
        .duplicate_ppm = 0,
        .corrupt_ppm = 0,
        .rebind_ppm = 0,
        .zero_source_ppm = 0,
        // Drawn last, so the knobs before them keep each seed's values.
        .pressure_ppm = @intCast(draw.below(2_000)),
        .dial_pressure_ppm = @intCast(draw.below(20_000)),
        // The workload tells no class of failure from another, so one errno
        // serves; a caller that does (zoxy's harness) draws it per seed.
        .pressure_errno = .out_of_memory,
    };
}

fn options(seed: u64, faults: Simulator.Faults) Io.Options {
    const ops = (clients_max * Io.opCount(Client)) + (sessions_max * Io.opCount(Session)) + Io.opCount(Acceptor);
    return .{
        .ops_max = ops,
        .cancels_max = ops,
        .timers_max = clients_max * Io.timerCount(Client) + sessions_max * Io.timerCount(Session),
        .submission_entries = 64,
        .buffer_count = 0,
        .buffer_bytes = 0,
        .backend = .{
            .seed = seed,
            .sockets_max = 2 * (clients_max + sessions_max),
            .listeners_max = 1,
            .udp_sockets_max = 0,
            .socket_buffer_bytes = 128,
            .datagrams_max = 0,
            .datagram_bytes_max = 0,
            .files_max = 0,
            .file_bytes_max = 0,
            .notifiers_max = 0,
            .faults = faults,
        },
    };
}

const Harness = struct {
    loop: *Io,
    draw: Simulator.Prng,
    trace: std.hash.Wyhash,
    listener: zev.Listener = undefined,
    address: zev.Address = undefined,
    acceptor: Acceptor = .{},
    clients: [clients_max]Client = undefined,
    sessions: [sessions_max]Session = undefined,
    clients_count: u32 = 0,
    clients_done: u32 = 0,
    arms: u64 = 0,
    deliveries: u64 = 0,
    pressure: u64 = 0,
    /// The delivery after which this seed strands, if it does.
    strand_at: ?u64 = null,
    strand_draw: Simulator.Prng = undefined,
    stranded_kind: ?Simulator.StrandKind = null,
    /// Ops stranded, never delivered: each still counts as an arm.
    stranded_ops: u64 = 0,

    fn start(harness: *Harness) Failure!void {
        harness.listener = try harness.loop.listen(&.{ .ip = .{ .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = 0 } } }, .{
            .backlog = @intCast(1 + harness.draw.below(clients_max)),
            .reuse_port = false,
        });
        harness.address = .{ .ip = harness.loop.listenerAddress(harness.listener) };
        for (&harness.sessions) |*session| session.* = .{ .harness = harness };
        harness.acceptor = .{ .harness = harness };
        harness.acceptor.arm();
        harness.clients_count = @intCast(1 + harness.draw.below(clients_max));
        for (harness.clients[0..harness.clients_count]) |*client| {
            client.* = .{ .harness = harness, .message_len = @intCast(1 + harness.draw.below(message_bytes_max)) };
            for (client.message[0..client.message_len]) |*byte| byte.* = @truncate(harness.draw.next());
            client.dialStart();
        }
    }

    /// One op delivery: counted against its arm, and traced.
    fn delivered(harness: *Harness, event: u8, value: i64) void {
        harness.deliveries += 1;
        harness.note(event, value);
        if (harness.strand_at == harness.deliveries) harness.strand();
    }

    /// Strand every op of one kind the backend holds, picked from the kinds
    /// it holds now, so a stranding seed always takes something.
    fn strand(harness: *Harness) void {
        assert(harness.stranded_kind == null);
        const strandable = [_]Simulator.StrandKind{ .accept, .connect, .recv, .send, .cancel };
        var held: [strandable.len]Simulator.StrandKind = undefined;
        var held_count: u32 = 0;
        for (strandable) |kind| {
            if (!harness.loop.backend.hasPending(kind)) continue;
            held[held_count] = kind;
            held_count += 1;
        }
        if (held_count == 0) return;
        const kind = held[harness.strand_draw.below(held_count)];
        const taken = harness.loop.backend.strandPending(kind);
        assert(taken >= 1);
        harness.stranded_kind = kind;
        // A stranded cancel was never an arm: its target delivers on its own.
        if (kind != .cancel) harness.stranded_ops += taken;
        harness.note('Z', @as(i64, @backingInt(kind)) * 1000 + taken);
    }

    /// One event in the trace the determinism check compares.
    fn note(harness: *Harness, event: u8, value: i64) void {
        const record = [_]u64{ event, @bitCast(value), harness.loop.now() };
        harness.trace.update(std.mem.sliceAsBytes(&record));
    }

    fn armed(harness: *Harness) void {
        harness.arms += 1;
    }

    fn clientDone(harness: *Harness) void {
        harness.clients_done += 1;
        if (harness.clients_done == harness.clients_count) {
            harness.loop.cancel(Acceptor, .accept, &harness.acceptor);
        }
    }

    fn check(harness: *Harness) Failure!void {
        if (harness.clients_done != harness.clients_count) return error.Leaked;
        for (harness.sessions) |session| {
            if (session.in_use) return error.Leaked;
        }
        if (harness.acceptor.accept.armed()) return error.Leaked;
        harness.loop.closeListener(harness.listener);
        if (harness.loop.backend.openSockets() != 0) return error.Leaked;
        if (harness.loop.hasWork()) return error.Leaked;
        if (harness.arms != harness.deliveries) return error.Unbalanced;
        for (harness.clients[0..harness.clients_count]) |client| {
            if (client.corrupted) return error.Corrupted;
        }
    }

    /// A stranding run: whoever holds a stranded op reached its own
    /// backstop, and every arm is a delivery or an op still armed, stranded
    /// ones among them. An owner stuck behind someone else's strand is not
    /// asked about: the acceptor still accepting for clients that cannot
    /// finish is waiting, not lost.
    fn checkStranded(harness: *Harness) Failure!void {
        assert(harness.stranded_kind != null);
        assert(harness.loop.hasWork());
        var still_armed: u64 = @intFromBool(harness.acceptor.accept.armed());
        for (harness.clients[0..harness.clients_count]) |*client| {
            if (client.corrupted) return error.Corrupted;
            const holds = stranded(&client.dial) or stranded(&client.recv) or stranded(&client.send);
            if (holds and !client.tearing_down) return error.Unbackstopped;
            still_armed += armedCount(&.{ &client.dial, &client.recv, &client.send });
        }
        for (&harness.sessions) |*session| {
            const holds = stranded(&session.recv) or stranded(&session.send);
            if (holds and !session.tearing_down) return error.Unbackstopped;
            still_armed += armedCount(&.{ &session.recv, &session.send });
        }
        const accepting = harness.clients_done != harness.clients_count;
        if (stranded(&harness.acceptor.accept) and accepting) return error.Unbackstopped;
        if (still_armed < harness.stranded_ops) return error.Unbalanced;
        if (harness.arms != harness.deliveries + still_armed) return error.Unbalanced;
    }

    fn armedCount(ops: []const *const Io.Op) u64 {
        var count: u64 = 0;
        for (ops) |op| count += @intFromBool(op.armed());
        return count;
    }

    fn stranded(op: *const Io.Op) bool {
        if (op.backend.status == .stranded) assert(op.armed());
        return op.backend.status == .stranded;
    }
};

const Acceptor = struct {
    owner: Io.Owner = .{},
    accept: Io.Op = .{},
    harness: *Harness = undefined,

    fn arm(acceptor: *Acceptor) void {
        acceptor.harness.armed();
        acceptor.harness.loop.accept(Acceptor, .accept, acceptor, acceptor.harness.listener, onAccept);
    }

    fn onAccept(acceptor: *Acceptor, outcome: zev.Accept) void {
        const harness = acceptor.harness;
        const socket = outcome.value catch |err| {
            harness.delivered('a', -@as(i64, @intFromError(err)));
            // Canceled once every client is done; nothing else ends accepting.
            if (err == error.Canceled) return;
            // Pressure, classified by its errno: the connection waits in the
            // backlog, so accepting again takes it once the pressure passes.
            assert(Io.errorClass(outcome.errno) == .fd_limit);
            harness.pressure += 1;
            return acceptor.arm();
        };
        harness.delivered('a', @backingInt(socket));
        // Every client is done and the cancel lost its race: stop accepting.
        if (harness.clients_done == harness.clients_count) return harness.loop.closeSocket(socket);
        for (&harness.sessions) |*session| {
            if (session.in_use) continue;
            session.start(socket);
            break;
        } else harness.loop.closeSocket(socket);
        acceptor.arm();
    }
};

/// The server side of one connection: echoes until end of stream or its
/// idle deadline, then tears down through `close`.
const Session = struct {
    owner: Io.Owner = .{},
    recv: Io.Op = .{},
    send: Io.Op = .{},
    idle: Io.Timer = .{},
    harness: *Harness,
    in_use: bool = false,
    socket: zev.Socket = undefined,
    buffer: [chunk_bytes_max]u8 = undefined,
    pending: u32 = 0,
    sent: u32 = 0,
    tearing_down: bool = false,

    fn start(session: *Session, socket: zev.Socket) void {
        session.* = .{ .harness = session.harness, .in_use = true, .socket = socket };
        session.harness.loop.reopen(Session, session);
        session.armIdle();
        session.armRecv();
    }

    fn armIdle(session: *Session) void {
        const loop = session.harness.loop;
        const wait = 1 + session.harness.draw.below(50 * std.time.ns_per_ms);
        loop.timerSet(Session, .idle, session, loop.now() + wait, onIdle);
    }

    fn armRecv(session: *Session) void {
        session.harness.armed();
        session.harness.loop.recv(Session, .recv, session, session.socket, &session.buffer, onRecv);
    }

    fn onRecv(session: *Session, outcome: zev.Recv) void {
        const bytes = outcome.value catch |err| {
            session.harness.delivered('r', -@as(i64, @intFromError(err)));
            return session.teardown();
        };
        session.harness.delivered('r', bytes);
        if (session.tearing_down) return;
        session.armIdle();
        session.pending = bytes;
        session.sent = 0;
        session.armSend();
    }

    fn armSend(session: *Session) void {
        session.harness.armed();
        const rest = session.buffer[session.sent..session.pending];
        session.harness.loop.send(Session, .send, session, session.socket, rest, onSend);
    }

    fn onSend(session: *Session, outcome: zev.Send) void {
        const bytes = outcome.value catch |err| {
            session.harness.delivered('s', -@as(i64, @intFromError(err)));
            return session.teardown();
        };
        session.harness.delivered('s', bytes);
        if (session.tearing_down) return;
        session.sent += bytes;
        if (session.sent < session.pending) return session.armSend();
        session.armRecv();
    }

    fn onIdle(session: *Session) void {
        session.harness.note('i', 0);
        session.teardown();
    }

    /// Teardown is a state: force what is armed, then wait for the drain.
    fn teardown(session: *Session) void {
        if (session.tearing_down) return;
        session.tearing_down = true;
        const loop = session.harness.loop;
        loop.timerStop(Session, .idle, session);
        loop.shutdown(session.socket, .both);
        loop.close(Session, session, onDrained);
    }

    fn onDrained(session: *Session) void {
        session.harness.note('d', 0);
        session.harness.loop.closeSocket(session.socket);
        session.in_use = false;
    }
};

/// The client side: dial under a deadline, send a message in random
/// chunks while reading the echo, half-close once it is sent, and verify
/// every byte that comes back.
const Client = struct {
    owner: Io.Owner = .{},
    dial: Io.Op = .{},
    recv: Io.Op = .{},
    send: Io.Op = .{},
    deadline: Io.Timer = .{},
    harness: *Harness,
    socket: ?zev.Socket = null,
    message: [message_bytes_max]u8 = undefined,
    message_len: u32,
    sent: u32 = 0,
    /// The chunk of the send in flight: its bytes may already be echoed
    /// back before its own completion is delivered.
    in_flight: u32 = 0,
    received: u32 = 0,
    buffer: [chunk_bytes_max]u8 = undefined,
    corrupted: bool = false,
    tearing_down: bool = false,

    fn dialStart(client: *Client) void {
        const loop = client.harness.loop;
        client.armDeadline();
        client.harness.armed();
        loop.connect(Client, .dial, client, &client.harness.address, onConnect);
    }

    fn armDeadline(client: *Client) void {
        const loop = client.harness.loop;
        const wait = 1 + client.harness.draw.below(40 * std.time.ns_per_ms);
        loop.timerSet(Client, .deadline, client, loop.now() + wait, onDeadline);
    }

    fn onConnect(client: *Client, outcome: zev.Connect) void {
        const socket = outcome.value catch |err| {
            client.harness.delivered('c', -@as(i64, @intFromError(err)));
            return client.teardown();
        };
        client.harness.delivered('c', @backingInt(socket));
        client.socket = socket;
        if (client.tearing_down) return client.teardown();
        client.armDeadline();
        client.armSend();
        client.armRecv();
    }

    fn armSend(client: *Client) void {
        const rest = client.message_len - client.sent;
        const chunk: u32 = @intCast(1 + client.harness.draw.below(@min(rest, chunk_bytes_max)));
        client.harness.armed();
        client.in_flight = chunk;
        const bytes = client.message[client.sent..][0..chunk];
        client.harness.loop.send(Client, .send, client, client.socket.?, bytes, onSend);
    }

    fn armRecv(client: *Client) void {
        client.harness.armed();
        client.harness.loop.recv(Client, .recv, client, client.socket.?, &client.buffer, onRecv);
    }

    fn onSend(client: *Client, outcome: zev.Send) void {
        const bytes = outcome.value catch |err| {
            client.harness.delivered('S', -@as(i64, @intFromError(err)));
            return client.teardown();
        };
        client.harness.delivered('S', bytes);
        client.sent += bytes;
        client.in_flight = 0;
        if (client.tearing_down) return;
        if (client.sent < client.message_len) return client.armSend();
        client.harness.loop.shutdown(client.socket.?, .write);
    }

    fn onRecv(client: *Client, outcome: zev.Recv) void {
        const bytes = outcome.value catch |err| {
            client.harness.delivered('R', -@as(i64, @intFromError(err)));
            return client.teardown();
        };
        client.harness.delivered('R', bytes);
        const expected = client.message[client.received..][0..bytes];
        if (client.received + bytes > client.sent + client.in_flight or !std.mem.eql(u8, expected, client.buffer[0..bytes])) {
            client.corrupted = true;
        }
        client.received += bytes;
        if (client.tearing_down) return;
        client.armDeadline();
        client.armRecv();
    }

    fn onDeadline(client: *Client) void {
        client.harness.note('D', 0);
        client.teardown();
    }

    fn teardown(client: *Client) void {
        const loop = client.harness.loop;
        if (!client.tearing_down) {
            client.tearing_down = true;
            loop.timerStop(Client, .deadline, client);
            loop.cancel(Client, .dial, client);
            if (client.socket) |socket| loop.shutdown(socket, .both);
            loop.close(Client, client, onDrained);
            return;
        }
        // A dial that won its race against the deadline's cancel.
        if (client.socket) |socket| loop.shutdown(socket, .both);
    }

    fn onDrained(client: *Client) void {
        client.harness.note('X', client.received);
        if (client.socket) |socket| client.harness.loop.closeSocket(socket);
        client.harness.clientDone();
    }
};
