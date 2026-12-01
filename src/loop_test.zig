//! The generic layer under the simulator: delivery discipline, timers,
//! posts, cancels and drain, with no faults so each assertion is exact.

const builtin = @import("builtin");
const std = @import("std");

const Loop = @import("loop.zig").Loop;
const root = @import("root.zig");
const Simulator = @import("backend/Simulator.zig");
const types = @import("types.zig");

const assert = std.debug.assert;
const testing = std.testing;

const Io = Loop(Simulator);

fn options(seed: u64, faults: Simulator.Faults) Io.Options {
    return .{
        .ops_max = 64,
        .cancels_max = 16,
        .timers_max = 64,
        .submission_entries = 64,
        .buffer_count = 4,
        .buffer_bytes = 64,
        .backend = .{
            .seed = seed,
            .sockets_max = 16,
            .listeners_max = 2,
            .udp_sockets_max = 4,
            .socket_buffer_bytes = 256,
            .datagrams_max = 4,
            .datagram_bytes_max = 128,
            .files_max = 1,
            .file_bytes_max = 256,
            .notifiers_max = 1,
            .faults = faults,
        },
    };
}

const loopback: types.Address = .{ .ip = .{ .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = 0 } } };

/// One side of an echo exchange: accepts or dials, then sends `message`
/// and reads back as many bytes.
const Peer = struct {
    owner: Io.Owner = .{},
    dial: Io.Op = .{},
    recv: Io.Op = .{},
    send: Io.Op = .{},
    loop: *Io,
    socket: ?types.Socket = null,
    address: types.Address = loopback,
    received: [32]u8 = undefined,
    received_len: u32 = 0,
    sent_len: u32 = 0,
    message: []const u8,
    echo: bool,
    drained: bool = false,

    fn onAccept(peer: *Peer, outcome: types.Accept) void {
        peer.socket = outcome.value catch unreachable;
        peer.armRecv();
    }

    fn onConnect(peer: *Peer, outcome: types.Connect) void {
        peer.socket = outcome.value catch unreachable;
        peer.armSend();
        peer.armRecv();
    }

    fn armRecv(peer: *Peer) void {
        peer.loop.recv(Peer, .recv, peer, peer.socket.?, peer.received[peer.received_len..], onRecv);
    }

    fn armSend(peer: *Peer) void {
        peer.loop.send(Peer, .send, peer, peer.socket.?, peer.message[peer.sent_len..], onSend);
    }

    fn onRecv(peer: *Peer, outcome: types.Recv) void {
        const bytes = outcome.value catch |err| {
            std.debug.assert(err == error.EndOfStream);
            peer.loop.closeSocket(peer.socket.?);
            peer.loop.close(Peer, peer, onDrained);
            return;
        };
        peer.received_len += bytes;
        if (peer.echo) {
            peer.message = peer.received[0..peer.received_len];
            peer.armSend();
            return;
        }
        if (peer.received_len < peer.message.len) return peer.armRecv();
        peer.loop.shutdown(peer.socket.?, .write);
        peer.armRecv();
    }

    fn onSend(peer: *Peer, outcome: types.Send) void {
        peer.sent_len += outcome.value catch unreachable;
        if (peer.sent_len < peer.message.len) return peer.armSend();
        if (peer.echo) peer.armRecv();
    }

    fn onDrained(peer: *Peer) void {
        peer.drained = true;
    }
};

test "loop: an echo exchange delivers every op exactly once and drains both owners" {
    var loop: Io = undefined;
    try loop.init(testing.allocator, options(1, Simulator.Faults.none));
    defer loop.deinit(testing.allocator);

    const listener = try loop.listen(&loopback, .{ .backlog = 4, .reuse_port = false });
    var server: Peer = .{ .loop = &loop, .message = "", .echo = true };
    var client: Peer = .{ .loop = &loop, .message = "hello, zev", .echo = false };
    client.address = .{ .ip = loop.listenerAddress(listener) };

    loop.accept(Peer, .dial, &server, listener, Peer.onAccept);
    loop.connect(Peer, .dial, &client, &client.address, Peer.onConnect);
    try loop.run();

    try testing.expectEqualStrings("hello, zev", client.received[0..client.received_len]);
    try testing.expect(client.drained);
    try testing.expect(server.drained);
    try testing.expectEqual(@as(u32, 0), loop.ops_in_flight);
    try testing.expectEqual(@as(u32, 0), loop.backend.openSockets());
    loop.closeListener(listener);
}

const Clock = struct {
    owner: Io.Owner = .{},
    first: Io.Timer = .{},
    second: Io.Timer = .{},
    post_cell: Io.Post = .{},
    loop: *Io,
    order: [8]u8 = undefined,
    order_len: u8 = 0,
    drained: bool = false,

    fn note(clock: *Clock, mark: u8) void {
        clock.order[clock.order_len] = mark;
        clock.order_len += 1;
    }

    fn onFirst(clock: *Clock) void {
        clock.note('1');
    }

    fn onSecond(clock: *Clock) void {
        clock.note('2');
    }

    fn onPost(clock: *Clock) void {
        clock.note('p');
    }

    fn onDrained(clock: *Clock) void {
        clock.drained = true;
    }
};

test "loop: timers fire in deadline order, a later move is a store, an earlier move a decrease" {
    var loop: Io = undefined;
    try loop.init(testing.allocator, options(2, Simulator.Faults.none));
    defer loop.deinit(testing.allocator);
    var clock: Clock = .{ .loop = &loop };
    const start = loop.now();

    loop.timerSet(Clock, .first, &clock, start + 100, Clock.onFirst);
    loop.timerSet(Clock, .second, &clock, start + 200, Clock.onSecond);
    // Later: stored only, re-queued when its old key comes due.
    loop.timerSet(Clock, .first, &clock, start + 300, Clock.onFirst);
    try testing.expectEqual(start + 100, clock.first.key_ns);
    // Earlier: moves its key at once.
    loop.timerSet(Clock, .second, &clock, start + 50, Clock.onSecond);
    try testing.expectEqual(start + 50, clock.second.key_ns);
    try testing.expectEqual(@as(u16, 2), clock.owner.inFlight());

    try loop.run();
    try testing.expectEqualStrings("21", clock.order[0..clock.order_len]);
    try testing.expectEqual(@as(u64, 1), loop.counters.timer_requeues);
    try testing.expect(loop.now() >= start + 300);
    try testing.expectEqual(@as(u64, 0), loop.counters.submissions);
}

test "loop: a timer that came due while the caller paused fires without another wait" {
    var loop: Io = undefined;
    try loop.init(testing.allocator, options(2, Simulator.Faults.none));
    defer loop.deinit(testing.allocator);
    var clock: Clock = .{ .loop = &loop };
    const ms = std.time.ns_per_ms;

    // A tick the caller drives, entered 3 ms after the deadline.
    const armed_at = loop.now();
    loop.timerSet(Clock, .first, &clock, armed_at + 40 * ms, Clock.onFirst);
    loop.backend.elapse(43 * ms);
    try loop.tick(.wait);
    try testing.expectEqualStrings("1", clock.order[0..clock.order_len]);
    // Fired on entry: not 40 ms more, measured from the reading at arming.
    try testing.expectEqual(armed_at + 43 * ms, loop.now());

    // And `run`, entered after the same pause. Only its first tick reads
    // the clock before waiting: the second waits from the first's reading.
    const set_at = loop.now();
    loop.timerSet(Clock, .second, &clock, set_at + 40 * ms, Clock.onSecond);
    loop.timerSet(Clock, .first, &clock, set_at + 100 * ms, Clock.onFirst);
    loop.backend.elapse(43 * ms);
    const reads = loop.counters.clock_reads;
    try loop.run();
    try testing.expectEqualStrings("121", clock.order[0..clock.order_len]);
    try testing.expectEqual(reads + 3, loop.counters.clock_reads);
    try testing.expectEqual(set_at + 100 * ms, loop.now());
}

test "loop: a stopped timer never fires and a post runs on the next tick, not inline" {
    var loop: Io = undefined;
    try loop.init(testing.allocator, options(3, Simulator.Faults.none));
    defer loop.deinit(testing.allocator);
    var clock: Clock = .{ .loop = &loop };

    loop.timerSet(Clock, .first, &clock, loop.now() + 10, Clock.onFirst);
    loop.timerStop(Clock, .first, &clock);
    loop.timerStop(Clock, .first, &clock);
    loop.post(Clock, .post_cell, &clock, Clock.onPost);
    try testing.expectEqual(@as(u8, 0), clock.order_len);
    try testing.expect(clock.post_cell.queued());

    loop.close(Clock, &clock, Clock.onDrained);
    try testing.expect(!clock.drained);
    try loop.run();
    try testing.expectEqualStrings("p", clock.order[0..clock.order_len]);
    try testing.expect(clock.drained);
}

test "loop: a failed reap leaves queued posts and drains to the next tick, each run once" {
    var loop: Io = undefined;
    try loop.init(testing.allocator, options(3, Simulator.Faults.none));
    defer loop.deinit(testing.allocator);
    var posted: Clock = .{ .loop = &loop };
    var closed: Clock = .{ .loop = &loop };
    loop.post(Clock, .post_cell, &posted, Clock.onPost);
    loop.close(Clock, &closed, Clock.onDrained);
    try testing.expectEqual(Io.Owner.State.drain_queued, closed.owner.state);

    loop.backend.failNextReap();
    try testing.expectError(error.SystemResources, loop.tick(.wait));
    // Nothing ran, and nothing was lost: both are still queued.
    try testing.expectEqual(@as(u8, 0), posted.order_len);
    try testing.expect(posted.post_cell.queued());
    try testing.expectEqual(@as(u16, 1), posted.owner.inFlight());
    try testing.expectEqual(Io.Owner.State.drain_queued, closed.owner.state);
    try testing.expect(loop.hasWork());

    try loop.tick(.wait);
    try testing.expectEqualStrings("p", posted.order[0..posted.order_len]);
    try testing.expectEqual(@as(u16, 0), posted.owner.inFlight());
    try testing.expect(closed.drained);
    try testing.expectEqual(@as(u64, 1), loop.counters.posts_run);
    try testing.expectEqual(@as(u64, 1), loop.counters.drains_run);
    try testing.expect(!loop.hasWork());
}

/// Owner A, closing with two timers in one expiry batch; owner B, whose
/// timer stops one of A's from inside that batch (issue #15).
const Batched = struct {
    owner: Io.Owner = .{},
    first: Io.Timer = .{},
    second: Io.Timer = .{},
    fired: [2]u8 = .{ 0, 0 },
    drains: u8 = 0,

    var stale_fires: u32 = 0;

    fn onFirst(batched: *Batched) void {
        batched.fired[0] += 1;
    }

    fn onSecond(batched: *Batched) void {
        batched.fired[1] += 1;
    }

    /// The owner's bytes are the caller's again: here reused for something
    /// that happens to read as a timer still expiring. A loop that kept a
    /// batch entry for it would fire `staleFire`.
    fn onDrained(batched: *Batched) void {
        batched.drains += 1;
        batched.second = .{ .thunk = &staleFire, .state = .expiring };
    }

    fn staleFire(loop: *Io, timer: *Io.Timer) void {
        _ = loop;
        _ = timer;
        stale_fires += 1;
    }
};

const Stopper = struct {
    owner: Io.Owner = .{},
    timer: Io.Timer = .{},
    loop: *Io,
    target: *Batched,
    rearm: bool = false,

    fn onFire(stopper: *Stopper) void {
        if (stopper.rearm) {
            // Set again while popped: it fires on a later tick, once.
            stopper.loop.timerSet(Batched, .second, stopper.target, stopper.loop.now(), Batched.onSecond);
        } else {
            stopper.loop.timerStop(Batched, .second, stopper.target);
        }
    }
};

test "loop: a timer stopped inside its expiry batch is never read again, even after its owner drains" {
    var loop: Io = undefined;
    try loop.init(testing.allocator, options(5, Simulator.Faults.none));
    defer loop.deinit(testing.allocator);
    var batched: Batched = .{};
    var stopper: Stopper = .{ .loop = &loop, .target = &batched };
    Batched.stale_fires = 0;
    const due = loop.now() + 10;
    // One key, so one batch, in insertion order: the stopper first.
    loop.timerSet(Stopper, .timer, &stopper, due, Stopper.onFire);
    loop.timerSet(Batched, .first, &batched, due, Batched.onFirst);
    loop.timerSet(Batched, .second, &batched, due, Batched.onSecond);
    loop.close(Batched, &batched, Batched.onDrained);
    try loop.run();
    try testing.expectEqual([2]u8{ 1, 0 }, batched.fired);
    try testing.expectEqual(@as(u8, 1), batched.drains);
    try testing.expectEqual(@as(u32, 0), Batched.stale_fires);
}

test "loop: a timer set again inside its expiry batch fires once, on a later tick" {
    var loop: Io = undefined;
    try loop.init(testing.allocator, options(5, Simulator.Faults.none));
    defer loop.deinit(testing.allocator);
    var batched: Batched = .{};
    var stopper: Stopper = .{ .loop = &loop, .target = &batched, .rearm = true };
    const due = loop.now() + 10;
    loop.timerSet(Stopper, .timer, &stopper, due, Stopper.onFire);
    loop.timerSet(Batched, .second, &batched, due, Batched.onSecond);
    try loop.tick(.wait);
    // Popped, then set again by the stopper's callback: not fired this tick.
    try testing.expectEqual([2]u8{ 0, 0 }, batched.fired);
    try testing.expect(batched.second.armed());
    try loop.run();
    try testing.expectEqual([2]u8{ 0, 1 }, batched.fired);
    try testing.expectEqual(@as(u16, 0), batched.owner.inFlight());
}

const Acceptor = struct {
    owner: Io.Owner = .{},
    accept: Io.Op = .{},
    outcome: ?types.Accept = null,
    deliveries: u32 = 0,

    fn onAccept(acceptor: *Acceptor, outcome: types.Accept) void {
        acceptor.outcome = outcome;
        acceptor.deliveries += 1;
    }
};

test "loop: a cancel delivers its target once, as Canceled, and is idempotent" {
    var loop: Io = undefined;
    try loop.init(testing.allocator, options(4, Simulator.Faults.none));
    defer loop.deinit(testing.allocator);
    const listener = try loop.listen(&loopback, .{ .backlog = 4, .reuse_port = false });
    defer loop.closeListener(listener);

    var acceptor: Acceptor = .{};
    loop.accept(Acceptor, .accept, &acceptor, listener, Acceptor.onAccept);
    loop.cancel(Acceptor, .accept, &acceptor);
    loop.cancel(Acceptor, .accept, &acceptor);
    try testing.expectEqual(@as(u32, 1), loop.cancels_in_flight);
    try loop.run();

    try testing.expectEqual(@as(u32, 1), acceptor.deliveries);
    try testing.expectError(error.Canceled, acceptor.outcome.?.value);
    try testing.expectEqual(@as(u32, 0), loop.cancels_in_flight);
    // Not armed any more: a cancel now does nothing.
    loop.cancel(Acceptor, .accept, &acceptor);
    try testing.expectEqual(@as(u32, 0), loop.cancels_in_flight);
}

test "loop: reflection counts a type's op cells and timers" {
    try testing.expectEqual(@as(u32, 3), Io.opCount(Peer));
    try testing.expectEqual(@as(u32, 2), Io.timerCount(Clock));
    try testing.expectEqual(@as(u32, 80), Io.completionEntries(64, 16));
}

test "loop: no public function but init and deinit takes an allocator" {
    // The zero-allocation rule as a property of the API's types, checked
    // for every backend this target builds (docs/TIGER_STYLE.md).
    const loops = if (root.Platform == void) .{Io} else .{ Io, Loop(root.Platform) };
    inline for (loops) |L| {
        inline for (@typeInfo(L).@"struct".decl_names) |name| {
            const Decl = @TypeOf(@field(L, name));
            if (@typeInfo(Decl) != .@"fn") continue;
            if (comptime std.mem.eql(u8, name, "init") or std.mem.eql(u8, name, "deinit")) continue;
            inline for (@typeInfo(Decl).@"fn".param_types) |Param| {
                if (Param) |P| try testing.expect(P != std.mem.Allocator);
            }
        }
    }
}

fn initThenDeinit(allocator: std.mem.Allocator) !void {
    var loop: Io = undefined;
    try loop.init(allocator, options(1, Simulator.Faults.none));
    loop.deinit(allocator);
}

test "loop: an init that runs out of memory partway returns everything it took" {
    // Every allocation in turn fails — the loop's, the simulator's tables,
    // and each half of a datagram socket's — and the failed init must
    // leave nothing allocated behind it.
    try testing.checkAllAllocationFailures(testing.allocator, initThenDeinit, .{});
}

test "loop: embedded types keep their sizes" {
    // Callers multiply these by their slot counts: a change is deliberate,
    // with its reason in the commit (docs/TIGER_STYLE.md, Comptime).
    try testing.expectEqual(@as(usize, 40), @sizeOf(Io.Timer));
    try testing.expectEqual(@as(usize, 16), @sizeOf(Io.Post));
    try testing.expectEqual(@as(usize, 24), @sizeOf(Io.Owner));
    try testing.expectEqual(@as(usize, 112), @sizeOf(Io.Op));
    try testing.expectEqual(@as(usize, 144), @sizeOf(Io.DatagramOp));
    if (builtin.os.tag == .linux) {
        const Production = Loop(root.IoUring);
        try testing.expectEqual(@as(usize, 16), @sizeOf(Production.Op));
        try testing.expectEqual(@as(usize, 224), @sizeOf(Production.DatagramOp));
    }
    if (builtin.os.tag.isDarwin()) {
        const Development = Loop(root.Kqueue);
        try testing.expectEqual(@as(usize, 120), @sizeOf(Development.Op));
    }
}

const Datagrams = struct {
    owner: Io.Owner = .{},
    transmit: Io.DatagramOp = .{},
    write: Io.Op = .{},
    sent: ?types.SendTo = null,
    written: ?types.Write = null,

    fn onTransmit(datagrams: *Datagrams, outcome: types.SendTo) void {
        datagrams.sent = outcome;
    }

    fn onWrite(datagrams: *Datagrams, outcome: types.Write) void {
        datagrams.written = outcome;
    }
};

test "loop: a refused segmented send is Unsupported, and a full file an error" {
    var faults = Simulator.Faults.none;
    faults.gso_refused_ppm = 1_000_000;
    var setup = options(5, faults);
    setup.backend.file_bytes_max = 4;
    var loop: Io = undefined;
    try loop.init(testing.allocator, setup);
    defer loop.deinit(testing.allocator);
    const socket = try loop.udpBind(&loopback.ip);
    defer loop.closeUdp(socket);
    const peer = loop.udpAddress(socket);
    var datagrams: Datagrams = .{};

    // Both of Linux's refusals, the device's (EIO) and the path's (EINVAL),
    // stop segmenting; the simulator draws one for each refused send.
    var refusals: [2]bool = .{ false, false };
    var attempt: u8 = 0;
    while (attempt < 32 and !(refusals[0] and refusals[1])) : (attempt += 1) {
        loop.sendTo(Datagrams, .transmit, &datagrams, socket, "aaaabbbb", 4, &peer, Datagrams.onTransmit);
        try loop.run();
        try testing.expectError(error.Unsupported, datagrams.sent.?.value);
        switch (Io.errorClass(datagrams.sent.?.errno)) {
            .io => refusals[0] = true,
            .invalid => refusals[1] = true,
            else => return error.TestUnexpectedResult,
        }
    }
    try testing.expect(refusals[0] and refusals[1]);
    // Unsegmented, the device has nothing to refuse.
    loop.sendTo(Datagrams, .transmit, &datagrams, socket, "aaaa", 0, &peer, Datagrams.onTransmit);
    try loop.run();
    try testing.expectEqual(@as(u32, 4), try datagrams.sent.?.value);

    const file = try loop.backend.fileCreate();
    loop.write(Datagrams, .write, &datagrams, file, "full", Datagrams.onWrite);
    try loop.run();
    try testing.expectEqual(@as(u32, 4), try datagrams.written.?.value);
    loop.write(Datagrams, .write, &datagrams, file, "more", Datagrams.onWrite);
    try loop.run();
    try testing.expectError(error.Unexpected, datagrams.written.?.value);
}

/// Two receives on one datagram socket, and what each delivered.
const Receiver = struct {
    owner: Io.Owner = .{},
    first: Io.DatagramOp = .{},
    second: Io.DatagramOp = .{},
    buffers: [2][16]u8 = undefined,
    got: [2]?types.RecvFrom = .{ null, null },

    fn arm(receiver: *Receiver, loop: *Io, socket: types.UdpSocket, count: u8) void {
        assert(count >= 1 and count <= 2);
        loop.recvFrom(Receiver, .first, receiver, socket, &receiver.buffers[0], onFirst);
        if (count == 2) loop.recvFrom(Receiver, .second, receiver, socket, &receiver.buffers[1], onSecond);
    }

    fn onFirst(receiver: *Receiver, outcome: types.RecvFrom) void {
        assert(receiver.got[0] == null);
        receiver.got[0] = outcome;
    }

    fn onSecond(receiver: *Receiver, outcome: types.RecvFrom) void {
        assert(receiver.got[1] == null);
        receiver.got[1] = outcome;
    }

    fn bytes(receiver: *const Receiver, index: u8) ![]const u8 {
        const datagram = try receiver.got[index].?.value;
        return receiver.buffers[index][0..datagram.len];
    }
};

/// One send from a fresh socket to another under `faults`, received by
/// `receives` receives.
fn sendOne(faults: Simulator.Faults, receives: u8, receiver: *Receiver, payload: []const u8) !void {
    var loop: Io = undefined;
    try loop.init(testing.allocator, options(6, faults));
    defer loop.deinit(testing.allocator);
    const listening = try loop.udpBind(&loopback.ip);
    defer loop.closeUdp(listening);
    const sending = try loop.udpBind(&loopback.ip);
    defer loop.closeUdp(sending);
    receiver.arm(&loop, listening, receives);
    var datagrams: Datagrams = .{};
    const to = loop.udpAddress(listening);
    loop.sendTo(Datagrams, .transmit, &datagrams, sending, payload, 0, &to, Datagrams.onTransmit);
    try loop.run();
    try testing.expectEqual(@as(u32, @intCast(payload.len)), try datagrams.sent.?.value);
}

test "loop: under certain loss a datagram never arrives, and its send still completes" {
    var faults = Simulator.Faults.none;
    faults.drop_ppm = 1_000_000;
    var loop: Io = undefined;
    try loop.init(testing.allocator, options(6, faults));
    defer loop.deinit(testing.allocator);
    const listening = try loop.udpBind(&loopback.ip);
    defer loop.closeUdp(listening);
    const sending = try loop.udpBind(&loopback.ip);
    defer loop.closeUdp(sending);
    var receiver: Receiver = .{};
    receiver.arm(&loop, listening, 1);
    var datagrams: Datagrams = .{};
    const to = loop.udpAddress(listening);
    loop.sendTo(Datagrams, .transmit, &datagrams, sending, "gone", 0, &to, Datagrams.onTransmit);
    // The network ate it: the receive waits on, and only its cancel ends it.
    try testing.expectError(error.Deadlock, loop.run());
    try testing.expectEqual(@as(u32, 4), try datagrams.sent.?.value);
    try testing.expect(receiver.got[0] == null);
    loop.cancel(Receiver, .first, &receiver);
    try loop.run();
    try testing.expectError(error.Canceled, receiver.got[0].?.value);
}

test "loop: the simulator delivers a duplicated datagram to two receives" {
    var faults = Simulator.Faults.none;
    faults.duplicate_ppm = 1_000_000;
    var receiver: Receiver = .{};
    try sendOne(faults, 2, &receiver, "twice");
    try testing.expectEqualStrings("twice", try receiver.bytes(0));
    try testing.expectEqualStrings("twice", try receiver.bytes(1));
}

test "loop: the simulator delivers a corrupt datagram with exactly one octet changed" {
    var faults = Simulator.Faults.none;
    faults.corrupt_ppm = 1_000_000;
    var receiver: Receiver = .{};
    const sent = "not quite this";
    try sendOne(faults, 1, &receiver, sent);
    const received = try receiver.bytes(0);
    try testing.expectEqual(sent.len, received.len);
    var differing: u32 = 0;
    for (sent, received) |a, b| differing += @intFromBool(a != b);
    try testing.expectEqual(@as(u32, 1), differing);
}

test "loop: a datagram can arrive from source port 0" {
    var faults = Simulator.Faults.none;
    faults.zero_source_ppm = 1_000_000;
    var loop: Io = undefined;
    try loop.init(testing.allocator, options(7, faults));
    defer loop.deinit(testing.allocator);
    const server = try loop.udpBind(&loopback.ip);
    defer loop.closeUdp(server);
    const client = try loop.udpBind(&loopback.ip);
    defer loop.closeUdp(client);
    var at_server: Receiver = .{};
    at_server.arm(&loop, server, 1);
    var datagrams: Datagrams = .{};
    const server_address = loop.udpAddress(server);
    loop.sendTo(Datagrams, .transmit, &datagrams, client, "spoofed", 0, &server_address, Datagrams.onTransmit);
    try loop.run();
    try testing.expectEqualStrings("spoofed", try at_server.bytes(0));
    const seen = (try at_server.got[0].?.value).peer;
    try testing.expectEqual(@as(u16, 0), seen.getPort());
    try testing.expect(loop.udpAddress(client).getPort() != 0);
}

test "loop: a NAT-rebound sender arrives from a new port, and a reply to it still arrives" {
    var faults = Simulator.Faults.none;
    faults.rebind_ppm = 1_000_000;
    var loop: Io = undefined;
    try loop.init(testing.allocator, options(6, faults));
    defer loop.deinit(testing.allocator);
    const server = try loop.udpBind(&loopback.ip);
    defer loop.closeUdp(server);
    const client = try loop.udpBind(&loopback.ip);
    defer loop.closeUdp(client);
    var at_server: Receiver = .{};
    var at_client: Receiver = .{};
    at_server.arm(&loop, server, 1);
    at_client.arm(&loop, client, 1);
    var datagrams: Datagrams = .{};
    const server_address = loop.udpAddress(server);
    loop.sendTo(Datagrams, .transmit, &datagrams, client, "hello", 0, &server_address, Datagrams.onTransmit);
    var ticks: u32 = 0;
    while (at_server.got[0] == null) : (ticks += 1) {
        assert(ticks < 64);
        try loop.tick(.wait);
    }
    const seen = (try at_server.got[0].?.value).peer;
    try testing.expect(seen.getPort() != loop.udpAddress(client).getPort());
    loop.sendTo(Datagrams, .transmit, &datagrams, server, "reply", 0, &seen, Datagrams.onTransmit);
    try loop.run();
    try testing.expectEqualStrings("reply", try at_client.bytes(0));

    // The rebind is for good: with no further one, the next datagram still
    // arrives from the rebound port.
    loop.backend.options.faults.rebind_ppm = 0;
    at_server = .{};
    at_server.arm(&loop, server, 1);
    loop.sendTo(Datagrams, .transmit, &datagrams, client, "again", 0, &server_address, Datagrams.onTransmit);
    try loop.run();
    try testing.expectEqual(seen.getPort(), (try at_server.got[0].?.value).peer.getPort());
}

/// Ticks until `receiver` has its first datagram and `datagrams` its send.
fn tickUntilReceived(loop: *Io, receiver: *const Receiver, datagrams: *const Datagrams) !void {
    var ticks: u32 = 0;
    while (receiver.got[0] == null or datagrams.sent == null) : (ticks += 1) {
        assert(ticks < 64);
        try loop.tick(.wait);
    }
}

test "loop: a wildcard-bound datagram socket answers where no exact one does, at either port" {
    var loop: Io = undefined;
    try loop.init(testing.allocator, options(6, Simulator.Faults.none));
    defer loop.deinit(testing.allocator);
    const any4: types.IpAddress = .{ .ip4 = .{ .bytes = .{ 0, 0, 0, 0 }, .port = 0 } };
    const wildcard = try loop.udpBind(&any4);
    defer loop.closeUdp(wildcard);
    var exact_address = loopback.ip;
    exact_address.setPort(loop.udpAddress(wildcard).getPort());
    const exact = try loop.udpBind(&exact_address);
    defer loop.closeUdp(exact);
    const client = try loop.udpBind(&loopback.ip);
    defer loop.closeUdp(client);
    var at_wildcard: Receiver = .{};
    var at_exact: Receiver = .{};
    var at_client: Receiver = .{};
    at_wildcard.arm(&loop, wildcard, 1);
    at_exact.arm(&loop, exact, 1);
    var datagrams: Datagrams = .{};

    // The socket bound to exactly the address takes it, as the kernel's
    // most specific match does. Linux lets the two share a port only with
    // SO_REUSEADDR; the simulator's bind does not refuse the overlap.
    loop.sendTo(Datagrams, .transmit, &datagrams, client, "exact", 0, &exact_address, Datagrams.onTransmit);
    try tickUntilReceived(&loop, &at_exact, &datagrams);
    try testing.expectEqualStrings("exact", try at_exact.bytes(0));
    try testing.expectEqual(@as(?types.RecvFrom, null), at_wildcard.got[0]);

    // Another local address at that port: only the wildcard socket answers.
    var other = exact_address;
    other.ip4.bytes = .{ 127, 0, 0, 2 };
    datagrams.sent = null;
    loop.sendTo(Datagrams, .transmit, &datagrams, client, "other", 0, &other, Datagrams.onTransmit);
    try tickUntilReceived(&loop, &at_wildcard, &datagrams);
    try testing.expectEqualStrings("other", try at_wildcard.bytes(0));

    // Rebound, the wildcard socket sends from loopback at a new port, and
    // a reply to that port still reaches it.
    loop.backend.options.faults.rebind_ppm = 1_000_000;
    at_client.arm(&loop, client, 1);
    datagrams.sent = null;
    const client_address = loop.udpAddress(client);
    loop.sendTo(Datagrams, .transmit, &datagrams, wildcard, "rebound", 0, &client_address, Datagrams.onTransmit);
    try tickUntilReceived(&loop, &at_client, &datagrams);
    const seen = (try at_client.got[0].?.value).peer;
    try testing.expect(seen.getPort() != exact_address.getPort());
    try testing.expectEqualSlices(u8, &.{ 127, 0, 0, 1 }, &seen.ip4.bytes);
    loop.backend.options.faults.rebind_ppm = 0;
    at_wildcard = .{};
    at_wildcard.arm(&loop, wildcard, 1);
    datagrams.sent = null;
    loop.sendTo(Datagrams, .transmit, &datagrams, client, "reply", 0, &seen, Datagrams.onTransmit);
    try tickUntilReceived(&loop, &at_wildcard, &datagrams);
    try testing.expectEqualStrings("reply", try at_wildcard.bytes(0));
}

test "loop: a rebind after the ephemeral counter wraps skips every port a socket holds" {
    var faults = Simulator.Faults.none;
    faults.rebind_ppm = 1_000_000;
    var loop: Io = undefined;
    try loop.init(testing.allocator, options(6, faults));
    defer loop.deinit(testing.allocator);
    const server = try loop.udpBind(&loopback.ip);
    defer loop.closeUdp(server);
    const client = try loop.udpBind(&loopback.ip);
    defer loop.closeUdp(client);
    const held = [2]u16{ loop.udpAddress(server).getPort(), loop.udpAddress(client).getPort() };
    // As if the counter had come round: its next two ports are both taken.
    loop.backend.port_next = @min(held[0], held[1]);
    var at_server: Receiver = .{};
    at_server.arm(&loop, server, 1);
    var datagrams: Datagrams = .{};
    const server_address = loop.udpAddress(server);
    loop.sendTo(Datagrams, .transmit, &datagrams, client, "wrapped", 0, &server_address, Datagrams.onTransmit);
    try loop.run();
    const rebound = (try at_server.got[0].?.value).peer.getPort();
    try testing.expect(rebound != held[0]);
    try testing.expect(rebound != held[1]);
}

test "loop: with no faults the simulator draws nothing for datagrams" {
    var loop: Io = undefined;
    try loop.init(testing.allocator, options(6, Simulator.Faults.none));
    defer loop.deinit(testing.allocator);
    const listening = try loop.udpBind(&loopback.ip);
    defer loop.closeUdp(listening);
    const sending = try loop.udpBind(&loopback.ip);
    defer loop.closeUdp(sending);
    const before = loop.backend.prng.state;
    var receiver: Receiver = .{};
    receiver.arm(&loop, listening, 1);
    var datagrams: Datagrams = .{};
    const to = loop.udpAddress(listening);
    loop.sendTo(Datagrams, .transmit, &datagrams, sending, "plain", 0, &to, Datagrams.onTransmit);
    try loop.run();
    try testing.expectEqualStrings("plain", try receiver.bytes(0));
    try testing.expectEqualSlices(u64, &before, &loop.backend.prng.state);
    try testing.expectEqual(@as(u32, 2), loop.backend.openUdpSockets());
}

/// One receive at a time, re-armed until `order` is full: the first octet
/// of each datagram, in the order they arrived.
const Collector = struct {
    owner: Io.Owner = .{},
    receive: Io.DatagramOp = .{},
    loop: *Io,
    socket: types.UdpSocket,
    buffer: [8]u8 = undefined,
    order: [4]u8 = undefined,
    count: u8 = 0,

    fn arm(collector: *Collector) void {
        assert(collector.count < collector.order.len);
        collector.loop.recvFrom(Collector, .receive, collector, collector.socket, &collector.buffer, onReceive);
    }

    fn onReceive(collector: *Collector, outcome: types.RecvFrom) void {
        const datagram = outcome.value catch unreachable;
        assert(datagram.len == 1);
        collector.order[collector.count] = collector.buffer[0];
        collector.count += 1;
        if (collector.count < collector.order.len) collector.arm();
    }
};

/// Four one-octet datagrams, '0' to '3', sent in order under `faults`, and
/// the order they arrived in.
fn arrivalOrder(seed: u64, faults: Simulator.Faults) ![4]u8 {
    var loop: Io = undefined;
    try loop.init(testing.allocator, options(seed, faults));
    defer loop.deinit(testing.allocator);
    const listening = try loop.udpBind(&loopback.ip);
    defer loop.closeUdp(listening);
    const sending = try loop.udpBind(&loopback.ip);
    defer loop.closeUdp(sending);
    var collector: Collector = .{ .loop = &loop, .socket = listening };
    collector.arm();
    var senders: [4]Datagrams = @splat(.{});
    const to = loop.udpAddress(listening);
    // The bytes outlive the sends: a send reads them when it is submitted.
    const payloads = "0123";
    for (&senders, 0..) |*sender, index| {
        loop.sendTo(Datagrams, .transmit, sender, sending, payloads[index..][0..1], 0, &to, Datagrams.onTransmit);
    }
    try loop.run();
    try testing.expectEqual(@as(u8, 4), collector.count);
    return collector.order;
}

test "loop: a datagram network delay reorders datagrams, and none is lost or doubled" {
    var faults = Simulator.Faults.none;
    try testing.expectEqualStrings("0123", &try arrivalOrder(0, faults));
    faults.datagram_delay_ns_max = 5 * std.time.ns_per_ms;
    var reordered: u32 = 0;
    for (0..16) |seed| {
        var order = try arrivalOrder(seed, faults);
        // A seed is its schedule: the same one arrives in the same order.
        try testing.expectEqualStrings(&order, &try arrivalOrder(seed, faults));
        if (!std.mem.eql(u8, &order, "0123")) reordered += 1;
        std.mem.sort(u8, &order, {}, std.sort.asc(u8));
        try testing.expectEqualStrings("0123", &order);
    }
    try testing.expect(reordered >= 1);
}

test "loop: a datagram in flight lands on the socket holding its address when it arrives, if any" {
    var faults = Simulator.Faults.none;
    faults.datagram_delay_ns_max = 5 * std.time.ns_per_ms;
    var loop: Io = undefined;
    try loop.init(testing.allocator, options(3, faults));
    defer loop.deinit(testing.allocator);
    const sending = try loop.udpBind(&loopback.ip);
    defer loop.closeUdp(sending);
    var datagrams: Datagrams = .{};

    // The socket it was sent to is gone, and another holds its address.
    const first = try loop.udpBind(&loopback.ip);
    const to = loop.udpAddress(first);
    loop.sendTo(Datagrams, .transmit, &datagrams, sending, "moved", 0, &to, Datagrams.onTransmit);
    try loop.run();
    try testing.expectEqual(@as(u32, 1), loop.backend.flights.count);
    loop.closeUdp(first);
    const second = try loop.udpBind(&to);
    defer loop.closeUdp(second);
    var receiver: Receiver = .{};
    receiver.arm(&loop, second, 1);
    try loop.run();
    try testing.expectEqualStrings("moved", try receiver.bytes(0));

    // No socket holds its address: it is lost, and then nothing can happen.
    const third = try loop.udpBind(&loopback.ip);
    const gone = loop.udpAddress(third);
    loop.sendTo(Datagrams, .transmit, &datagrams, sending, "lost", 0, &gone, Datagrams.onTransmit);
    try loop.run();
    try testing.expectEqual(@as(u32, 1), loop.backend.flights.count);
    loop.closeUdp(third);
    receiver = .{};
    receiver.arm(&loop, second, 1);
    try testing.expectError(error.Deadlock, loop.run());
    try testing.expectEqual(@as(u32, 0), loop.backend.flights.count);
    loop.cancel(Receiver, .first, &receiver);
    try loop.run();
    try testing.expectError(error.Canceled, receiver.got[0].?.value);
}

/// A stream op of each kind and what it delivered, for the aimed faults.
const Aimed = struct {
    owner: Io.Owner = .{},
    accept: Io.Op = .{},
    dial: Io.Op = .{},
    recv: Io.Op = .{},
    send: Io.Op = .{},
    buffer: [8]u8 = undefined,
    accepted: ?types.Accept = null,
    connected: ?types.Connect = null,
    received: ?types.Recv = null,
    selected: ?types.RecvSelect = null,
    sent: ?types.Send = null,

    fn onSelect(aimed: *Aimed, outcome: types.RecvSelect) void {
        aimed.selected = outcome;
    }

    fn onAccept(aimed: *Aimed, outcome: types.Accept) void {
        aimed.accepted = outcome;
    }

    fn onConnect(aimed: *Aimed, outcome: types.Connect) void {
        aimed.connected = outcome;
    }

    fn onRecv(aimed: *Aimed, outcome: types.Recv) void {
        aimed.received = outcome;
    }

    fn onSend(aimed: *Aimed, outcome: types.Send) void {
        aimed.sent = outcome;
    }

    /// Dial `address` and, when `listener` is given, accept the connection.
    fn connectPair(aimed: *Aimed, loop: *Io, address: *const types.Address, listener: ?types.Listener) !void {
        aimed.connected = null;
        aimed.accepted = null;
        if (listener) |handle| loop.accept(Aimed, .accept, aimed, handle, onAccept);
        loop.connect(Aimed, .dial, aimed, address, onConnect);
        try loop.run();
    }
};

test "loop: an aimed dial fault fails that dial with its errno, and the next goes through" {
    var loop: Io = undefined;
    try loop.init(testing.allocator, options(7, Simulator.Faults.none));
    defer loop.deinit(testing.allocator);
    const listener = try loop.listen(&loopback, .{ .backlog = 4, .reuse_port = false });
    defer loop.closeListener(listener);
    const address: types.Address = .{ .ip = loop.listenerAddress(listener) };
    const prng = loop.backend.prng.state;
    loop.backend.failNextDial(&address, .address_unavailable);
    var aimed: Aimed = .{};

    try aimed.connectPair(&loop, &address, null);
    try testing.expectError(error.Unexpected, aimed.connected.?.value);
    try testing.expectEqual(types.ErrorClass.address_unavailable, Io.errorClass(aimed.connected.?.errno));
    // No draw for it, so no other fate moved.
    try testing.expectEqualSlices(u64, &prng, &loop.backend.prng.state);

    try aimed.connectPair(&loop, &address, listener);
    loop.closeSocket(try aimed.connected.?.value);
    loop.closeSocket(try aimed.accepted.?.value);
}

test "loop: a black-holed destination hangs every dial until it is cancelled" {
    var loop: Io = undefined;
    try loop.init(testing.allocator, options(7, Simulator.Faults.none));
    defer loop.deinit(testing.allocator);
    const listener = try loop.listen(&loopback, .{ .backlog = 4, .reuse_port = false });
    defer loop.closeListener(listener);
    const listening: types.Address = .{ .ip = loop.listenerAddress(listener) };
    // Nothing listens on the port after it: a black hole is not a refusal.
    var nowhere = listening;
    nowhere.ip.setPort(listening.ip.getPort() + 1);
    for ([_]types.Address{ listening, nowhere }) |address| {
        loop.backend.blackHole(&address);
        var aimed: Aimed = .{};
        loop.connect(Aimed, .dial, &aimed, &address, Aimed.onConnect);
        try testing.expectError(error.Deadlock, loop.run());
        try testing.expect(aimed.connected == null);
        loop.cancel(Aimed, .dial, &aimed);
        try loop.run();
        try testing.expectError(error.Canceled, aimed.connected.?.value);
    }
}

test "loop: an aimed accept fault fails one accept and leaves the connection queued" {
    var loop: Io = undefined;
    try loop.init(testing.allocator, options(7, Simulator.Faults.none));
    defer loop.deinit(testing.allocator);
    const listener = try loop.listen(&loopback, .{ .backlog = 4, .reuse_port = false });
    defer loop.closeListener(listener);
    const address: types.Address = .{ .ip = loop.listenerAddress(listener) };
    loop.backend.failNextAccept(listener, .fd_limit);
    var aimed: Aimed = .{};

    try aimed.connectPair(&loop, &address, listener);
    const client = try aimed.connected.?.value;
    try testing.expectError(error.Unexpected, aimed.accepted.?.value);
    try testing.expectEqual(types.ErrorClass.fd_limit, Io.errorClass(aimed.accepted.?.errno));
    loop.accept(Aimed, .accept, &aimed, listener, Aimed.onAccept);
    try loop.run();
    loop.closeSocket(try aimed.accepted.?.value);
    loop.closeSocket(client);
}

test "loop: aimed option faults fail the next option calls in order, then none" {
    var loop: Io = undefined;
    try loop.init(testing.allocator, options(7, Simulator.Faults.none));
    defer loop.deinit(testing.allocator);
    const listener = try loop.listen(&loopback, .{ .backlog = 4, .reuse_port = false });
    defer loop.closeListener(listener);
    const address: types.Address = .{ .ip = loop.listenerAddress(listener) };
    var aimed: Aimed = .{};
    try aimed.connectPair(&loop, &address, listener);
    const client = try aimed.connected.?.value;
    defer loop.closeSocket(client);
    const server = try aimed.accepted.?.value;
    defer loop.closeSocket(server);

    loop.backend.failNextSetOption(.out_of_memory);
    loop.backend.failNextSetOption(.invalid);
    try testing.expectError(error.Unexpected, loop.setNodelay(client));
    try testing.expectEqual(types.ErrorClass.out_of_memory, Io.errorClass(loop.lastErrno()));
    try testing.expectError(error.Unexpected, loop.setLingerRst(server));
    try testing.expectEqual(types.ErrorClass.invalid, Io.errorClass(loop.lastErrno()));
    // The failed call set nothing: the server closes gracefully, no reset.
    try testing.expect(!loop.backend.streams[@intCast(@backingInt(server))].linger_rst);
    try loop.setNodelay(client);
}

test "loop: an aimed transfer fault fails that socket's next op at once, and the connection serves on" {
    var loop: Io = undefined;
    try loop.init(testing.allocator, options(7, Simulator.Faults.none));
    defer loop.deinit(testing.allocator);
    const listener = try loop.listen(&loopback, .{ .backlog = 4, .reuse_port = false });
    defer loop.closeListener(listener);
    const address: types.Address = .{ .ip = loop.listenerAddress(listener) };
    var aimed: Aimed = .{};
    try aimed.connectPair(&loop, &address, listener);
    const client = try aimed.connected.?.value;
    defer loop.closeSocket(client);
    const server = try aimed.accepted.?.value;
    defer loop.closeSocket(server);

    try testing.expectEqual(server, loop.backend.peerSocket(client).?);
    try testing.expectEqual(client, loop.backend.peerSocket(server).?);
    // No data is coming, and the receive fails anyway: it was armed.
    loop.backend.failNextTransfer(server, .no_buffers);
    loop.recv(Aimed, .recv, &aimed, server, &aimed.buffer, Aimed.onRecv);
    try loop.run();
    try testing.expectError(error.Unexpected, aimed.received.?.value);
    try testing.expectEqual(types.ErrorClass.no_buffers, Io.errorClass(aimed.received.?.errno));

    // And the send path, with room for it in the peer's buffer.
    loop.backend.failNextTransfer(client, .out_of_memory);
    loop.send(Aimed, .send, &aimed, client, "on", Aimed.onSend);
    try loop.run();
    try testing.expectError(error.Unexpected, aimed.sent.?.value);
    try testing.expectEqual(types.ErrorClass.out_of_memory, Io.errorClass(aimed.sent.?.errno));

    loop.send(Aimed, .send, &aimed, client, "on", Aimed.onSend);
    loop.recv(Aimed, .recv, &aimed, server, &aimed.buffer, Aimed.onRecv);
    try loop.run();
    try testing.expectEqual(@as(u32, 2), try aimed.sent.?.value);
    try testing.expectEqualStrings("on", aimed.buffer[0..try aimed.received.?.value]);
}

test "loop: an aimed transfer fault never consumed goes with its socket" {
    var loop: Io = undefined;
    try loop.init(testing.allocator, options(7, Simulator.Faults.none));
    defer loop.deinit(testing.allocator);
    const listener = try loop.listen(&loopback, .{ .backlog = 4, .reuse_port = false });
    defer loop.closeListener(listener);
    const address: types.Address = .{ .ip = loop.listenerAddress(listener) };
    var aimed: Aimed = .{};
    try aimed.connectPair(&loop, &address, listener);
    const server = try aimed.accepted.?.value;
    const slot: usize = @intCast(@backingInt(server));
    loop.backend.failNextTransfer(server, .out_of_memory);
    loop.closeSocket(server);
    // Its peer is gone: the client's other end names nothing now.
    try testing.expect(loop.backend.peerSocket(try aimed.connected.?.value) == null);
    loop.closeSocket(try aimed.connected.?.value);
    try testing.expect(loop.backend.streams[slot].fault == null);
    // The slot's next tenant transfers cleanly.
    try aimed.connectPair(&loop, &address, listener);
    const client = try aimed.connected.?.value;
    defer loop.closeSocket(client);
    const reused = try aimed.accepted.?.value;
    defer loop.closeSocket(reused);
    loop.send(Aimed, .send, &aimed, client, "ok", Aimed.onSend);
    loop.recv(Aimed, .recv, &aimed, reused, &aimed.buffer, Aimed.onRecv);
    try loop.run();
    try testing.expectEqualStrings("ok", aimed.buffer[0..try aimed.received.?.value]);
}

test "loop: aimed dial faults are taken in turn per destination, a unix path among them" {
    var loop: Io = undefined;
    try loop.init(testing.allocator, options(7, Simulator.Faults.none));
    defer loop.deinit(testing.allocator);
    const listener = try loop.listen(&loopback, .{ .backlog = 4, .reuse_port = false });
    defer loop.closeListener(listener);
    const address: types.Address = .{ .ip = loop.listenerAddress(listener) };
    const path = "/zev-aimed.sock";
    const unix: types.Address = .{ .unix = path };
    const unix_listener = try loop.listen(&unix, .{ .backlog = 4, .reuse_port = false });
    defer loop.backend.testUnlink(path);
    defer loop.closeListener(unix_listener);
    loop.backend.failNextDial(&address, .address_unavailable);
    loop.backend.failNextDial(&unix, .fd_limit);
    loop.backend.failNextDial(&address, .out_of_memory);
    var aimed: Aimed = .{};

    // The unix path's fault is its own, though injected after the first.
    const expected = [_]struct { to: *const types.Address, class: types.ErrorClass }{
        .{ .to = &unix, .class = .fd_limit },
        .{ .to = &address, .class = .address_unavailable },
        .{ .to = &address, .class = .out_of_memory },
    };
    for (expected) |dial| {
        try aimed.connectPair(&loop, dial.to, null);
        try testing.expectError(error.Unexpected, aimed.connected.?.value);
        try testing.expectEqual(dial.class, Io.errorClass(aimed.connected.?.errno));
    }
    try aimed.connectPair(&loop, &unix, unix_listener);
    loop.closeSocket(try aimed.connected.?.value);
    loop.closeSocket(try aimed.accepted.?.value);

    loop.backend.blackHole(&unix);
    loop.connect(Aimed, .dial, &aimed, &unix, Aimed.onConnect);
    aimed.connected = null;
    try testing.expectError(error.Deadlock, loop.run());
    loop.cancel(Aimed, .dial, &aimed);
    try loop.run();
    try testing.expectError(error.Canceled, aimed.connected.?.value);
}

test "loop: under certain kernel pressure a transfer fails out of memory, and the connection stays" {
    var loop: Io = undefined;
    try loop.init(testing.allocator, options(7, Simulator.Faults.none));
    defer loop.deinit(testing.allocator);
    const listener = try loop.listen(&loopback, .{ .backlog = 4, .reuse_port = false });
    defer loop.closeListener(listener);
    const address: types.Address = .{ .ip = loop.listenerAddress(listener) };
    var aimed: Aimed = .{};
    try aimed.connectPair(&loop, &address, listener);
    const client = try aimed.connected.?.value;
    defer loop.closeSocket(client);
    const server = try aimed.accepted.?.value;
    defer loop.closeSocket(server);

    loop.backend.options.faults.pressure_ppm = 1_000_000;
    loop.send(Aimed, .send, &aimed, client, "hi", Aimed.onSend);
    try loop.run();
    try testing.expectError(error.Unexpected, aimed.sent.?.value);
    try testing.expectEqual(types.ErrorClass.out_of_memory, Io.errorClass(aimed.sent.?.errno));
    loop.backend.options.faults.pressure_ppm = 0;
    loop.send(Aimed, .send, &aimed, client, "hi", Aimed.onSend);
    try loop.run();
    try testing.expectEqual(@as(u32, 2), try aimed.sent.?.value);

    // Data waits, and the receive fails anyway, taking no provided buffer.
    loop.backend.options.faults.pressure_ppm = 1_000_000;
    const free = loop.backend.buffer_free_len;
    loop.recvSelect(Aimed, .recv, &aimed, server, Aimed.onSelect);
    try loop.run();
    try testing.expectError(error.Unexpected, aimed.selected.?.value);
    try testing.expectEqual(types.ErrorClass.out_of_memory, Io.errorClass(aimed.selected.?.errno));
    try testing.expectEqual(free, loop.backend.buffer_free_len);
    loop.recv(Aimed, .recv, &aimed, server, &aimed.buffer, Aimed.onRecv);
    try loop.run();
    try testing.expectError(error.Unexpected, aimed.received.?.value);
    loop.backend.options.faults.pressure_ppm = 0;
    loop.recv(Aimed, .recv, &aimed, server, &aimed.buffer, Aimed.onRecv);
    try loop.run();
    try testing.expectEqualStrings("hi", aimed.buffer[0..try aimed.received.?.value]);
}

/// A loop whose run may end with stranded ops still armed, which `deinit`
/// refuses: its tables live in an arena the test frees instead.
fn initStranding(loop: *Io, arena: *std.heap.ArenaAllocator, faults: Simulator.Faults) !types.Listener {
    try loop.init(arena.allocator(), options(8, faults));
    return loop.listen(&loopback, .{ .backlog = 4, .reuse_port = false });
}

test "loop: a stranded waiting op never delivers, and its cancel lands having found nothing" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var loop: Io = undefined;
    const listener = try initStranding(&loop, &arena, Simulator.Faults.none);
    const address: types.Address = .{ .ip = loop.listenerAddress(listener) };
    var aimed: Aimed = .{};
    try aimed.connectPair(&loop, &address, listener);
    const client = try aimed.connected.?.value;
    const server = try aimed.accepted.?.value;

    loop.recv(Aimed, .recv, &aimed, server, &aimed.buffer, Aimed.onRecv);
    try loop.tick(.nowait);
    try testing.expect(loop.backend.hasPending(.recv));
    try testing.expectEqual(@as(u32, 1), loop.backend.strandPending(.recv));
    try testing.expect(!loop.backend.hasPending(.recv));
    try testing.expectEqual(@as(u32, 0), loop.backend.strandPending(.recv));
    // Data arrives and the receive still never sees it.
    loop.send(Aimed, .send, &aimed, client, "lost", Aimed.onSend);
    try testing.expectError(error.Deadlock, loop.run());
    try testing.expectEqual(@as(u32, 4), try aimed.sent.?.value);
    try testing.expect(aimed.received == null);
    loop.cancel(Aimed, .recv, &aimed);
    try testing.expectError(error.Deadlock, loop.run());
    try testing.expect(aimed.received == null);
    try testing.expectEqual(@as(u32, 0), loop.cancels_in_flight);
    try testing.expectEqual(@as(u32, 1), loop.ops_in_flight);
    // It still counts against its socket, so closing that is the caller's
    // bug the close check catches; a harness lets it go with the socket.
    const stream = &loop.backend.streams[@intCast(@backingInt(server))];
    try testing.expectEqual(@as(u8, 1), stream.armed);
    try testing.expectEqual(@as(u8, 1), stream.stranded);
    try testing.expectEqual(@as(u32, 0), loop.backend.abandon(server));
    loop.closeSocket(client);
}

test "loop: a strand takes a completion already queued, and a timer keeps the run going past it" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var faults = Simulator.Faults.none;
    faults.delay_ns_max = std.time.ns_per_ms;
    var loop: Io = undefined;
    const listener = try initStranding(&loop, &arena, faults);
    const address: types.Address = .{ .ip = loop.listenerAddress(listener) };
    var aimed: Aimed = .{};
    try aimed.connectPair(&loop, &address, listener);
    const client = try aimed.connected.?.value;

    // The send completes at once, and its completion waits out the delay.
    loop.send(Aimed, .send, &aimed, client, "gone", Aimed.onSend);
    try loop.tick(.nowait);
    try testing.expect(loop.backend.hasPending(.send));
    try testing.expectEqual(@as(u32, 1), loop.backend.strandPending(.send));
    // A watchdog's timer: the run is not a deadlock while it is armed.
    var clock: Clock = .{ .loop = &loop };
    loop.timerSet(Clock, .first, &clock, loop.now() + std.time.ns_per_s, Clock.onFirst);
    try testing.expectError(error.Deadlock, loop.run());
    try testing.expectEqualStrings("1", clock.order[0..clock.order_len]);
    try testing.expect(aimed.sent == null);
}

test "loop: strandNext takes only the next op of its kinds, a cancel among them" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var loop: Io = undefined;
    const listener = try initStranding(&loop, &arena, Simulator.Faults.none);
    const listening: types.Address = .{ .ip = loop.listenerAddress(listener) };
    loop.backend.blackHole(&listening);
    var aimed: Aimed = .{};
    loop.connect(Aimed, .dial, &aimed, &listening, Aimed.onConnect);
    try loop.tick(.nowait);
    try testing.expect(loop.backend.hasPending(.connect));

    loop.backend.strandNext(.initMany(&.{ .write, .cancel }));
    try testing.expect(loop.backend.strandedNext() == null);
    loop.cancel(Aimed, .dial, &aimed);
    try testing.expectEqual(@as(?Simulator.StrandKind, .cancel), loop.backend.strandedNext());
    // The cancel never lands, and never reaches the dial, which still hangs.
    try testing.expectError(error.Deadlock, loop.run());
    try testing.expectEqual(@as(u32, 1), loop.cancels_in_flight);
    try testing.expect(aimed.connected == null);
    try testing.expect(loop.backend.hasPending(.connect));
    try testing.expectEqual(@as(u32, 1), loop.backend.strandPending(.connect));
    try testing.expect(!loop.backend.hasPending(.connect));

    // The latch fired once: the next cancel lands as ever, finding nothing.
    loop.cancel(Aimed, .dial, &aimed);
    try testing.expectError(error.Deadlock, loop.run());
    try testing.expectEqual(@as(u32, 1), loop.cancels_in_flight);
}

test "loop: strandNext on an op kind takes it at submit, before it reaches anything" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var loop: Io = undefined;
    _ = try initStranding(&loop, &arena, Simulator.Faults.none);
    const file = try loop.backend.fileCreate();
    var datagrams: Datagrams = .{};
    loop.backend.strandNext(.initOne(.write));
    loop.write(Datagrams, .write, &datagrams, file, "never", Datagrams.onWrite);
    try testing.expectEqual(@as(?Simulator.StrandKind, .write), loop.backend.strandedNext());
    try testing.expect(!loop.backend.hasPending(.write));
    try testing.expectError(error.Deadlock, loop.run());
    try testing.expect(datagrams.written == null);
    try testing.expectEqual(@as(usize, 0), loop.backend.fileBytes(file).len);

    // Armed again, it forgets what it took and waits for the next.
    loop.backend.strandNext(.initOne(.send_to));
    try testing.expect(loop.backend.strandedNext() == null);
}

test "loop: a stalled file's writes complete late, side by side, and its bytes land at once" {
    var loop: Io = undefined;
    try loop.init(testing.allocator, options(9, Simulator.Faults.none));
    defer loop.deinit(testing.allocator);
    const file = try loop.backend.fileCreate();
    loop.backend.stallWrites(file, 30 * std.time.ns_per_ms);
    var first: Datagrams = .{};
    var second: Datagrams = .{};
    const start = loop.now();
    loop.write(Datagrams, .write, &first, file, "one ", Datagrams.onWrite);
    loop.write(Datagrams, .write, &second, file, "two", Datagrams.onWrite);
    try loop.tick(.nowait);
    // Performed: the bytes are in the file, and the completions are owed.
    try testing.expectEqualStrings("one two", loop.backend.fileBytes(file));
    try testing.expect(first.written == null and second.written == null);
    try loop.run();
    try testing.expectEqual(@as(u32, 4), try first.written.?.value);
    try testing.expectEqual(@as(u32, 3), try second.written.?.value);
    // Side by side: one stall for both, not two in turn.
    try testing.expectEqual(start + 30 * std.time.ns_per_ms, loop.now());

    loop.backend.stallWrites(file, 0);
    loop.write(Datagrams, .write, &first, file, "!", Datagrams.onWrite);
    try loop.run();
    try testing.expectEqual(start + 30 * std.time.ns_per_ms, loop.now());
}

test "loop: an aimed write fault fails the next write with its errno, writing nothing, then none" {
    var loop: Io = undefined;
    try loop.init(testing.allocator, options(9, Simulator.Faults.none));
    defer loop.deinit(testing.allocator);
    const file = try loop.backend.fileCreate();
    var datagrams: Datagrams = .{};
    const prng = loop.backend.prng.state;
    for ([_]Simulator.Errno{ .io, .no_space }, [_]types.ErrorClass{ .io, .other }) |code, class| {
        loop.backend.failNextWrite(file, code);
        loop.write(Datagrams, .write, &datagrams, file, "lost", Datagrams.onWrite);
        try loop.run();
        try testing.expectError(error.Unexpected, datagrams.written.?.value);
        try testing.expectEqual(class, Io.errorClass(datagrams.written.?.errno));
        try testing.expectEqual(@as(usize, 0), loop.backend.fileBytes(file).len);
    }
    try testing.expectEqualSlices(u64, &prng, &loop.backend.prng.state);
    loop.write(Datagrams, .write, &datagrams, file, "kept", Datagrams.onWrite);
    try loop.run();
    try testing.expectEqualStrings("kept", loop.backend.fileBytes(file));
}

test "loop: a cancel after a stalled write is performed finds nothing, and the write delivers once" {
    var faults = Simulator.Faults.none;
    faults.delay_ns_max = std.time.ns_per_ms;
    var loop: Io = undefined;
    try loop.init(testing.allocator, options(9, faults));
    defer loop.deinit(testing.allocator);
    const file = try loop.backend.fileCreate();
    loop.backend.stallWrites(file, 30 * std.time.ns_per_ms);
    var writer: Datagrams = .{};
    loop.write(Datagrams, .write, &writer, file, "done", Datagrams.onWrite);
    try loop.tick(.nowait);
    try testing.expectEqualStrings("done", loop.backend.fileBytes(file));
    const cancels = loop.counters.cancel_completions;
    loop.cancel(Datagrams, .write, &writer);
    try loop.run();
    try testing.expectEqual(cancels + 1, loop.counters.cancel_completions);
    try testing.expectEqual(@as(u32, 4), try writer.written.?.value);

    // A failure waits out the stall as well; and a reused slot forgets both.
    const start = loop.now();
    loop.backend.failNextWrite(file, .io);
    loop.write(Datagrams, .write, &writer, file, "lost", Datagrams.onWrite);
    try loop.run();
    try testing.expectError(error.Unexpected, writer.written.?.value);
    try testing.expect(loop.now() >= start + 30 * std.time.ns_per_ms);
    loop.backend.failNextWrite(file, .no_space);
    loop.backend.testFileClose(file, "unused");
    const reused = try loop.backend.fileCreate();
    try testing.expectEqual(file, reused);
    const again = loop.now();
    loop.write(Datagrams, .write, &writer, reused, "fresh", Datagrams.onWrite);
    try loop.run();
    try testing.expectEqual(@as(u32, 5), try writer.written.?.value);
    try testing.expect(loop.now() < again + 30 * std.time.ns_per_ms);
}

test "loop: a dial over IPv6 comes from ::1, and one over IPv4 from 127.0.0.1" {
    var loop: Io = undefined;
    try loop.init(testing.allocator, options(10, Simulator.Faults.none));
    defer loop.deinit(testing.allocator);
    var loopback6: [16]u8 = @splat(0);
    loopback6[15] = 1;
    const listen6: types.Address = .{ .ip = .{ .ip6 = .{ .bytes = loopback6, .port = 0 } } };
    for ([_]types.Address{ loopback, listen6 }) |bind| {
        const listener = try loop.listen(&bind, .{ .backlog = 4, .reuse_port = false });
        defer loop.closeListener(listener);
        const address: types.Address = .{ .ip = loop.listenerAddress(listener) };
        var aimed: Aimed = .{};
        try aimed.connectPair(&loop, &address, listener);
        const client = try aimed.connected.?.value;
        defer loop.closeSocket(client);
        const server = try aimed.accepted.?.value;
        defer loop.closeSocket(server);
        const peer = loop.peerAddress(server);
        try testing.expectEqual(std.meta.activeTag(bind.ip), std.meta.activeTag(peer));
        try testing.expect(peer.eql(&loop.localAddress(client)));
        // Loopback itself, on the port the dial took.
        var expected = bind.ip;
        expected.setPort(peer.getPort());
        try testing.expect(peer.eql(&expected));
    }
}

test "loop: a short-writing file takes part of each write, at least a byte, and all of it in the end" {
    var loop: Io = undefined;
    try loop.init(testing.allocator, options(11, Simulator.Faults.none));
    defer loop.deinit(testing.allocator);
    const file = try loop.backend.fileCreate();
    loop.backend.shortWrites(file, 1_000_000);
    var writer: Datagrams = .{};
    const line = "a line of the log\n";
    var written: usize = 0;
    var writes: u32 = 0;
    while (written < line.len) : (writes += 1) {
        assert(writes < line.len);
        loop.write(Datagrams, .write, &writer, file, line[written..], Datagrams.onWrite);
        try loop.run();
        const moved = try writer.written.?.value;
        try testing.expect(moved >= 1);
        // Short whenever more than a byte was asked for.
        if (line.len - written > 1) try testing.expect(moved < line.len - written);
        written += moved;
    }
    try testing.expect(writes >= 2);
    try testing.expectEqualStrings(line, loop.backend.fileBytes(file));
}

test "loop: a dial under certain pressure fails with the errno the faults name" {
    var faults = Simulator.Faults.none;
    faults.dial_pressure_ppm = 1_000_000;
    faults.pressure_errno = .address_unavailable;
    var loop: Io = undefined;
    try loop.init(testing.allocator, options(12, faults));
    defer loop.deinit(testing.allocator);
    const listener = try loop.listen(&loopback, .{ .backlog = 4, .reuse_port = false });
    defer loop.closeListener(listener);
    const address: types.Address = .{ .ip = loop.listenerAddress(listener) };
    var aimed: Aimed = .{};
    try aimed.connectPair(&loop, &address, null);
    try testing.expectError(error.Unexpected, aimed.connected.?.value);
    try testing.expectEqual(types.ErrorClass.address_unavailable, Io.errorClass(aimed.connected.?.errno));
}

test "loop: abandoning a socket strands what is armed on it, queued or waiting, and closes it" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var faults = Simulator.Faults.none;
    faults.delay_ns_max = std.time.ns_per_ms;
    var loop: Io = undefined;
    const listener = try initStranding(&loop, &arena, faults);
    const address: types.Address = .{ .ip = loop.listenerAddress(listener) };
    var aimed: Aimed = .{};
    try aimed.connectPair(&loop, &address, listener);
    const client = try aimed.connected.?.value;
    const server = try aimed.accepted.?.value;
    // A receive waiting on nothing, and a send whose completion is queued.
    loop.recv(Aimed, .recv, &aimed, server, &aimed.buffer, Aimed.onRecv);
    loop.send(Aimed, .send, &aimed, server, "queued", Aimed.onSend);
    try loop.tick(.nowait);
    try testing.expectEqual(@as(u32, 2), loop.backend.abandon(server));
    try testing.expectEqual(@as(u32, 1), loop.backend.openSockets());
    try testing.expectError(error.Deadlock, loop.run());
    try testing.expect(aimed.received == null);
    try testing.expect(aimed.sent == null);

    // A buffer-select receive, waiting and then with its completion queued:
    // the queued one keeps the buffer it took.
    var second: Aimed = .{};
    // The stranded ops above are armed for good: every run now ends in
    // Deadlock, once what can deliver has.
    second.connectPair(&loop, &address, listener) catch |err| switch (err) {
        error.Deadlock => {},
        else => return err,
    };
    const dialler = try second.connected.?.value;
    const taker = try second.accepted.?.value;
    loop.recvSelect(Aimed, .recv, &second, taker, Aimed.onSelect);
    try loop.tick(.nowait);
    try testing.expectEqual(@as(u32, 1), loop.backend.abandon(taker));
    var third: Aimed = .{};
    // The stranded ops above are armed for good: every run now ends in
    // Deadlock, once what can deliver has.
    third.connectPair(&loop, &address, listener) catch |err| switch (err) {
        error.Deadlock => {},
        else => return err,
    };
    const writer = try third.connected.?.value;
    const reader = try third.accepted.?.value;
    const free = loop.backend.buffer_free_len;
    loop.send(Aimed, .send, &third, writer, "x", Aimed.onSend);
    loop.recvSelect(Aimed, .recv, &third, reader, Aimed.onSelect);
    try testing.expectEqual(free - 1, loop.backend.buffer_free_len);
    try testing.expectEqual(@as(u32, 1), loop.backend.abandon(reader));
    try testing.expectEqual(free - 1, loop.backend.buffer_free_len);
    try testing.expect(second.selected == null and third.selected == null);
    loop.closeSocket(client);
    loop.closeSocket(dialler);
}

test "loop: a dial or an accept whose completion is still queued is abandoned with its socket" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var faults = Simulator.Faults.none;
    faults.delay_ns_max = 5 * std.time.ns_per_ms;
    var loop: Io = undefined;
    const listener = try initStranding(&loop, &arena, faults);
    const address: types.Address = .{ .ip = loop.listenerAddress(listener) };
    var aimed: Aimed = .{};
    loop.connect(Aimed, .dial, &aimed, &address, Aimed.onConnect);
    loop.accept(Aimed, .accept, &aimed, listener, Aimed.onAccept);
    try loop.tick(.nowait);
    // Dialled and accepted: both sockets are open, neither owner told yet.
    try testing.expectEqual(@as(u32, 2), loop.backend.openSockets());
    try testing.expect(aimed.connected == null and aimed.accepted == null);
    try testing.expectEqual(@as(u32, 2), loop.backend.abandonQueuedSockets());
    try testing.expectEqual(@as(u32, 0), loop.backend.openSockets());
    // A refused dial owns no socket, and is left to deliver.
    loop.closeListener(listener);
    var refused: Aimed = .{};
    loop.connect(Aimed, .dial, &refused, &address, Aimed.onConnect);
    try loop.tick(.nowait);
    try testing.expectEqual(@as(u32, 0), loop.backend.abandonQueuedSockets());
    try testing.expectError(error.Deadlock, loop.run());
    try testing.expectError(error.Refused, refused.connected.?.value);
    try testing.expect(aimed.connected == null and aimed.accepted == null);
}

test "loop: a socket a strand took with its dial or accept is abandoned at teardown" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var faults = Simulator.Faults.none;
    faults.delay_ns_max = 5 * std.time.ns_per_ms;
    var loop: Io = undefined;
    const listener = try initStranding(&loop, &arena, faults);
    const address: types.Address = .{ .ip = loop.listenerAddress(listener) };
    var aimed: Aimed = .{};
    loop.connect(Aimed, .dial, &aimed, &address, Aimed.onConnect);
    loop.accept(Aimed, .accept, &aimed, listener, Aimed.onAccept);
    try loop.tick(.nowait);
    // Both completions are decided, each with its socket, and a strand
    // takes them: the sockets stay open, and neither owner will learn one.
    try testing.expectEqual(@as(u32, 1), loop.backend.strandPending(.connect));
    try testing.expectEqual(@as(u32, 1), loop.backend.strandPending(.accept));
    try testing.expectEqual(@as(u32, 2), loop.backend.openSockets());
    try testing.expectEqual(@as(u32, 2), loop.backend.abandonQueuedSockets());
    try testing.expectEqual(@as(u32, 0), loop.backend.openSockets());
    try testing.expectEqual(@as(u32, 0), loop.backend.abandonQueuedSockets());
    try testing.expect(aimed.connected == null and aimed.accepted == null);
}

test "loop: a connection still waiting in a listener's backlog is abandoned at teardown" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var loop: Io = undefined;
    const listener = try initStranding(&loop, &arena, Simulator.Faults.none);
    const address: types.Address = .{ .ip = loop.listenerAddress(listener) };
    var aimed: Aimed = .{};
    try aimed.connectPair(&loop, &address, null);
    loop.closeSocket(try aimed.connected.?.value);
    // Its dialer is gone, and its other end waits on an accept nobody makes.
    try testing.expectEqual(@as(u32, 1), loop.backend.openSockets());
    try testing.expectEqual(@as(u32, 1), loop.backend.abandonQueuedSockets());
    try testing.expectEqual(@as(u32, 0), loop.backend.openSockets());
    // The listener is still open, its backlog empty: the next pair is its own.
    try aimed.connectPair(&loop, &address, listener);
    loop.closeSocket(try aimed.connected.?.value);
    loop.closeSocket(try aimed.accepted.?.value);
    try testing.expectEqual(@as(u32, 0), loop.backend.openSockets());
    loop.closeListener(listener);
}
