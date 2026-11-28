//! The generic layer under the simulator: delivery discipline, timers,
//! posts, cancels and drain, with no faults so each assertion is exact.

const builtin = @import("builtin");
const std = @import("std");

const Loop = @import("loop.zig").Loop;
const root = @import("root.zig");
const Simulator = @import("backend/Simulator.zig");
const types = @import("types.zig");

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

    loop.sendTo(Datagrams, .transmit, &datagrams, socket, "aaaabbbb", 4, &peer, Datagrams.onTransmit);
    try loop.run();
    try testing.expectError(error.Unsupported, datagrams.sent.?.value);
    try testing.expectEqual(types.ErrorClass.io, Io.errorClass(datagrams.sent.?.errno));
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
