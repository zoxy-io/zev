//! One contract suite, run on every backend the host can run (DESIGN.md
//! §10): io_uring on Linux, kqueue on macOS, the simulator everywhere. A
//! scenario asserts what the API promises — results, error mapping, exactly
//! one delivery, drain — never a backend's private behaviour. A kqueue
//! failure is fixed in the kqueue backend, never by weakening a scenario.

const std = @import("std");

const Loop = @import("loop.zig").Loop;
const types = @import("types.zig");

const assert = std.debug.assert;

/// A scenario that has not finished by this many ticks has hung.
const ticks_max: u32 = 10_000;
/// And one that has not finished by this much loop time has stalled.
const guard_ns: u64 = 5 * std.time.ns_per_s;

pub const ScenarioError = error{ ScenarioFailed, ScenarioStalled } ||
    types.ListenError || @import("contract.zig").ReapError ||
    @import("contract.zig").NotifierError || error{ SystemResources, OutOfMemory };

pub fn Suite(comptime Backend: type) type {
    return struct {
        pub const Io = Loop(Backend);

        pub const scenarios = .{
            .{ "echo with half-close", echo },
            .{ "unix socket paths outlive their listener", unixSocket },
            .{ "connect refused", connectRefused },
            .{ "a dual-stack listener sees IPv4 peers as IPv4", dualStack },
            .{ "cancel an idle accept", cancelAccept },
            .{ "cancel an idle receive", cancelRecv },
            .{ "shutdown forces an armed receive", shutdownForcesRecv },
            .{ "reset reaches the peer", resetReachesPeer },
            .{ "buffer select and exhaustion", bufferSelect },
            .{ "datagrams carry their sender", datagrams },
            .{ "a wildcard-bound datagram socket receives at its port", wildcardReceive },
            .{ "many receives wait on one datagram socket", manyReceives },
            .{ "file write appends", fileWrite },
            .{ "notifier wakes a waiter", notifier },
            .{ "timer fires on the loop clock", timerFires },
        };

        pub fn runAll(allocator: std.mem.Allocator, options: Io.Options) (ScenarioError || Backend.InitError)!void {
            inline for (scenarios) |entry| {
                var loop: Io = undefined;
                try loop.init(allocator, options);
                defer loop.deinit(allocator);
                entry[1](&loop) catch |err| {
                    std.debug.print("conformance[{s}]: scenario '{s}' failed: {t}\n", .{ Backend.name, entry[0], err });
                    return err;
                };
            }
        }

        /// Ticks the loop until `done`, under a guard timer and a tick bound.
        const Guard = struct {
            owner: Io.Owner = .{},
            timer: Io.Timer = .{},
            fired: bool = false,

            fn onFire(guard: *Guard) void {
                guard.fired = true;
            }
        };

        fn drive(loop: *Io, done: *const bool) ScenarioError!void {
            try driveUntil(loop, bool, done, flagSet);
        }

        fn driveUntil(
            loop: *Io,
            comptime Context: type,
            context: *const Context,
            comptime finished: fn (*const Context) bool,
        ) ScenarioError!void {
            var guard: Guard = .{};
            loop.timerSet(Guard, .timer, &guard, loop.now() + guard_ns, Guard.onFire);
            defer loop.timerStop(Guard, .timer, &guard);
            var ticks: u32 = 0;
            while (!finished(context)) : (ticks += 1) {
                if (guard.fired or ticks >= ticks_max) return error.ScenarioStalled;
                try loop.tick(.wait);
            }
        }

        fn flagSet(flag: *const bool) bool {
            return flag.*;
        }

        fn cancelsSettled(loop: *const Io) bool {
            return loop.cancels_in_flight == 0;
        }

        fn expect(ok: bool) ScenarioError!void {
            if (!ok) return error.ScenarioFailed;
        }

        const loopback4: types.IpAddress = .{ .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = 0 } };

        /// A connected pair: one accepted, one dialled.
        const Pair = struct {
            owner: Io.Owner = .{},
            accept: Io.Op = .{},
            connect: Io.Op = .{},
            send: Io.Op = .{},
            sent: bool = false,
            send_failed: bool = false,
            server: ?types.Socket = null,
            client: ?types.Socket = null,
            address: types.Address = undefined,
            done: bool = false,

            fn onAccept(pair: *Pair, outcome: types.Accept) void {
                pair.server = outcome.value catch null;
                pair.done = pair.server != null and pair.client != null;
            }

            fn onConnect(pair: *Pair, outcome: types.Connect) void {
                pair.client = outcome.value catch null;
                pair.done = pair.server != null and pair.client != null;
            }

            fn open(pair: *Pair, loop: *Io) ScenarioError!types.Listener {
                return pair.openAt(loop, &.{ .ip = loopback4 });
            }

            fn openAt(pair: *Pair, loop: *Io, address: *const types.Address) ScenarioError!types.Listener {
                const listener = try loop.listen(address, .{ .backlog = 8, .reuse_port = false });
                pair.address = switch (address.*) {
                    .ip => .{ .ip = loop.listenerAddress(listener) },
                    .unix => address.*,
                };
                loop.accept(Pair, .accept, pair, listener, onAccept);
                loop.connect(Pair, .connect, pair, &pair.address, onConnect);
                try drive(loop, &pair.done);
                return listener;
            }

            fn onSend(pair: *Pair, outcome: types.Send) void {
                pair.sent = true;
                // Short or failed under faults: only the delivery is
                // recorded, and a scenario checks what landed.
                pair.send_failed = if (outcome.value) |bytes| bytes == 0 else |_| true;
            }

            fn close(pair: *Pair, loop: *Io, listener: types.Listener) void {
                if (pair.server) |socket| loop.closeSocket(socket);
                if (pair.client) |socket| loop.closeSocket(socket);
                loop.closeListener(listener);
            }
        };

        /// One stream endpoint that sends `message` then reads until end of
        /// stream; the other echoes what it reads and half-closes after it.
        const Endpoint = struct {
            owner: Io.Owner = .{},
            recv: Io.Op = .{},
            send: Io.Op = .{},
            loop: *Io,
            socket: types.Socket,
            outgoing: []const u8,
            sent: u32 = 0,
            incoming: [64]u8 = undefined,
            received: u32 = 0,
            echo: bool,
            ended: bool = false,
            failed: bool = false,

            fn start(endpoint: *Endpoint) void {
                if (endpoint.outgoing.len != 0) endpoint.armSend();
                endpoint.armRecv();
            }

            fn armRecv(endpoint: *Endpoint) void {
                const space = endpoint.incoming[endpoint.received..];
                endpoint.loop.recv(Endpoint, .recv, endpoint, endpoint.socket, space, onRecv);
            }

            fn armSend(endpoint: *Endpoint) void {
                const rest = endpoint.outgoing[endpoint.sent..];
                endpoint.loop.send(Endpoint, .send, endpoint, endpoint.socket, rest, onSend);
            }

            fn onRecv(endpoint: *Endpoint, outcome: types.Recv) void {
                const bytes = outcome.value catch |err| {
                    endpoint.failed = err != error.EndOfStream;
                    endpoint.ended = true;
                    // Half-close only once every echoed byte is out.
                    if (endpoint.echo and !endpoint.send.armed()) endpoint.loop.shutdown(endpoint.socket, .write);
                    return;
                };
                endpoint.received += bytes;
                if (endpoint.echo and !endpoint.send.armed()) {
                    endpoint.outgoing = endpoint.incoming[0..endpoint.received];
                    if (endpoint.sent < endpoint.outgoing.len) endpoint.armSend();
                }
                endpoint.armRecv();
            }

            fn onSend(endpoint: *Endpoint, outcome: types.Send) void {
                endpoint.sent += outcome.value catch {
                    endpoint.failed = true;
                    return;
                };
                if (endpoint.echo) endpoint.outgoing = endpoint.incoming[0..endpoint.received];
                if (endpoint.sent < endpoint.outgoing.len) return endpoint.armSend();
                if (!endpoint.echo or endpoint.ended) endpoint.loop.shutdown(endpoint.socket, .write);
            }
        };

        fn echo(loop: *Io) ScenarioError!void {
            var pair: Pair = .{};
            const listener = try pair.open(loop);
            defer pair.close(loop, listener);
            var server: Endpoint = .{ .loop = loop, .socket = pair.server.?, .outgoing = "", .echo = true };
            var client: Endpoint = .{ .loop = loop, .socket = pair.client.?, .outgoing = "ping through zev", .echo = false };
            server.start();
            client.start();
            try drive(loop, &client.ended);
            try drive(loop, &server.ended);
            try expect(!client.failed and !server.failed);
            try expect(std.mem.eql(u8, client.incoming[0..client.received], "ping through zev"));
            try expect(loop.ops_in_flight == 0);
        }

        /// A unix socket carries an exchange like any stream; its file
        /// outlives the listener, as on a real file system, so listening
        /// again needs the caller to remove it; a path past the backend's
        /// limit is refused.
        fn unixSocket(loop: *Io) ScenarioError!void {
            const path = "/tmp/zev-conformance.sock";
            loop.backend.testUnlink(path);
            const address: types.Address = .{ .unix = path };
            var pair: Pair = .{};
            const listener = try pair.openAt(loop, &address);
            var server: Endpoint = .{ .loop = loop, .socket = pair.server.?, .outgoing = "", .echo = true };
            var client: Endpoint = .{ .loop = loop, .socket = pair.client.?, .outgoing = "over a unix socket", .echo = false };
            server.start();
            client.start();
            try drive(loop, &client.ended);
            try drive(loop, &server.ended);
            pair.close(loop, listener);
            try expect(std.mem.eql(u8, client.incoming[0..client.received], "over a unix socket"));
            if (loop.listen(&address, .{ .backlog = 1, .reuse_port = false })) |again| {
                loop.closeListener(again);
                return error.ScenarioFailed;
            } else |err| try expect(err == error.AddressInUse);
            // The named error's errno is kept, and classifies the same way.
            try expect(Io.errorClass(loop.lastErrno()) == .address_in_use);
            loop.backend.testUnlink(path);
            loop.closeListener(try loop.listen(&address, .{ .backlog = 1, .reuse_port = false }));
            loop.backend.testUnlink(path);
            const long: [Io.unix_path_bytes_max + 1]u8 = @splat('z');
            if (loop.listen(&.{ .unix = &long }, .{ .backlog = 1, .reuse_port = false })) |_| {
                return error.ScenarioFailed;
            } else |err| try expect(err == error.NameTooLong);
        }

        /// An IPv4 client of a `[::]` listener arrives as `::ffff:a.b.c.d`;
        /// the backend unwraps it, so one client has one address whichever
        /// family accepted it. Skipped where the host has no IPv6.
        fn dualStack(loop: *Io) ScenarioError!void {
            const any6: types.IpAddress = .{ .ip6 = .{ .port = 0, .bytes = @splat(0) } };
            const listener = loop.listen(&.{ .ip = any6 }, .{ .backlog = 4, .reuse_port = false }) catch |err| switch (err) {
                error.AddressUnavailable, error.AddressFamilyUnsupported => return,
                else => return err,
            };
            defer loop.closeListener(listener);
            var pair: Pair = .{};
            var ip4 = loopback4;
            ip4.setPort(loop.listenerAddress(listener).getPort());
            pair.address = .{ .ip = ip4 };
            loop.accept(Pair, .accept, &pair, listener, Pair.onAccept);
            loop.connect(Pair, .connect, &pair, &pair.address, Pair.onConnect);
            try drive(loop, &pair.done);
            defer loop.closeSocket(pair.server.?);
            defer loop.closeSocket(pair.client.?);
            const peer = loop.peerAddress(pair.server.?);
            try expect(peer == .ip4);
            try expect(std.mem.eql(u8, &peer.ip4.bytes, &.{ 127, 0, 0, 1 }));
            try expect(loop.localAddress(pair.server.?) == .ip4);
        }

        const Dialer = struct {
            owner: Io.Owner = .{},
            connect: Io.Op = .{},
            outcome: ?types.Connect = null,
            deliveries: u32 = 0,
            done: bool = false,

            fn onConnect(dialer: *Dialer, outcome: types.Connect) void {
                dialer.outcome = outcome;
                dialer.deliveries += 1;
                dialer.done = true;
            }
        };

        fn connectRefused(loop: *Io) ScenarioError!void {
            const listener = try loop.listen(&.{ .ip = loopback4 }, .{ .backlog = 1, .reuse_port = false });
            const address: types.Address = .{ .ip = loop.listenerAddress(listener) };
            loop.closeListener(listener);
            var dialer: Dialer = .{};
            loop.connect(Dialer, .connect, &dialer, &address, Dialer.onConnect);
            try drive(loop, &dialer.done);
            try expect(dialer.deliveries == 1);
            if (dialer.outcome.?.value) |socket| {
                loop.closeSocket(socket);
                return error.ScenarioFailed;
            } else |err| {
                try expect(err == error.Refused);
                try expect(dialer.outcome.?.errno != 0);
            }
        }

        const Acceptor = struct {
            owner: Io.Owner = .{},
            accept: Io.Op = .{},
            outcome: ?types.Accept = null,
            deliveries: u32 = 0,
            done: bool = false,
            drained: bool = false,

            fn onAccept(acceptor: *Acceptor, outcome: types.Accept) void {
                acceptor.outcome = outcome;
                acceptor.deliveries += 1;
                acceptor.done = true;
            }

            fn onDrained(acceptor: *Acceptor) void {
                acceptor.drained = true;
            }
        };

        fn cancelAccept(loop: *Io) ScenarioError!void {
            const listener = try loop.listen(&.{ .ip = loopback4 }, .{ .backlog = 1, .reuse_port = false });
            defer loop.closeListener(listener);
            var acceptor: Acceptor = .{};
            loop.accept(Acceptor, .accept, &acceptor, listener, Acceptor.onAccept);
            // One tick so the backend has taken the op before it is cancelled.
            try loop.tick(.nowait);
            loop.cancel(Acceptor, .accept, &acceptor);
            loop.cancel(Acceptor, .accept, &acceptor);
            loop.close(Acceptor, &acceptor, Acceptor.onDrained);
            try drive(loop, &acceptor.drained);
            try expect(acceptor.deliveries == 1);
            if (acceptor.outcome.?.value) |_| return error.ScenarioFailed else |err| try expect(err == error.Canceled);
            try driveUntil(loop, Io, loop, cancelsSettled);
        }

        const Reader = struct {
            owner: Io.Owner = .{},
            recv: Io.Op = .{},
            buffer: [16]u8 = undefined,
            outcome: ?types.Recv = null,
            deliveries: u32 = 0,
            done: bool = false,

            fn onRecv(reader: *Reader, outcome: types.Recv) void {
                reader.outcome = outcome;
                reader.deliveries += 1;
                reader.done = true;
            }
        };

        fn cancelRecv(loop: *Io) ScenarioError!void {
            var pair: Pair = .{};
            const listener = try pair.open(loop);
            defer pair.close(loop, listener);
            var reader: Reader = .{};
            loop.recv(Reader, .recv, &reader, pair.server.?, &reader.buffer, Reader.onRecv);
            try loop.tick(.nowait);
            loop.cancel(Reader, .recv, &reader);
            try drive(loop, &reader.done);
            try expect(reader.deliveries == 1);
            if (reader.outcome.?.value) |_| return error.ScenarioFailed else |err| try expect(err == error.Canceled);
            try driveUntil(loop, Io, loop, cancelsSettled);
        }

        fn shutdownForcesRecv(loop: *Io) ScenarioError!void {
            var pair: Pair = .{};
            const listener = try pair.open(loop);
            defer pair.close(loop, listener);
            var reader: Reader = .{};
            loop.recv(Reader, .recv, &reader, pair.server.?, &reader.buffer, Reader.onRecv);
            try loop.tick(.nowait);
            loop.shutdown(pair.server.?, .read);
            try drive(loop, &reader.done);
            try expect(reader.deliveries == 1);
            if (reader.outcome.?.value) |_| return error.ScenarioFailed else |err| try expect(err == error.EndOfStream);
        }

        fn resetReachesPeer(loop: *Io) ScenarioError!void {
            var pair: Pair = .{};
            const listener = try pair.open(loop);
            defer loop.closeListener(listener);
            defer loop.closeSocket(pair.server.?);
            var reader: Reader = .{};
            loop.recv(Reader, .recv, &reader, pair.server.?, &reader.buffer, Reader.onRecv);
            try loop.tick(.nowait);
            loop.setLingerRst(pair.client.?) catch return error.ScenarioFailed;
            loop.closeSocket(pair.client.?);
            try drive(loop, &reader.done);
            if (reader.outcome.?.value) |_| return error.ScenarioFailed else |err| try expect(err == error.Reset);
        }

        const Selector = struct {
            owner: Io.Owner = .{},
            recv: Io.Op = .{},
            outcome: ?types.RecvSelect = null,
            done: bool = false,

            fn onRecv(selector: *Selector, outcome: types.RecvSelect) void {
                selector.outcome = outcome;
                selector.done = true;
            }
        };

        const selectors_max: u32 = 5;

        /// Each of the group's buffers goes to one receive; the next receive
        /// finds the group empty, and gets a buffer once one is returned.
        fn bufferSelect(loop: *Io) ScenarioError!void {
            const count = loop.bufferCount();
            try expect(count >= 1 and count < selectors_max);
            var pairs: [selectors_max]Pair = @splat(.{});
            var listeners: [selectors_max]types.Listener = undefined;
            for (pairs[0 .. count + 1], listeners[0 .. count + 1]) |*pair, *listener| listener.* = try pair.open(loop);
            defer for (pairs[0 .. count + 1], listeners[0 .. count + 1]) |*pair, listener| pair.close(loop, listener);
            var selectors: [selectors_max]Selector = @splat(.{});
            var ids: [selectors_max]u16 = undefined;
            for (selectors[0 .. count + 1], pairs[0 .. count + 1], 0..) |*selector, *pair, index| {
                loop.send(Pair, .send, pair, pair.client.?, "head", Pair.onSend);
                try drive(loop, &pair.sent);
                try expect(!pair.send_failed);
                loop.recvSelect(Selector, .recv, selector, pair.server.?, Selector.onRecv);
                try drive(loop, &selector.done);
                const selected = selector.outcome.?.value catch |err| {
                    try expect(index == count and err == error.NoBuffers);
                    continue;
                };
                try expect(index < count);
                // Transfers may be short: what landed is a prefix of what was sent.
                try expect(selected.len >= 1);
                try expect(std.mem.startsWith(u8, "head", loop.bufferSlice(selected.buffer_id)[0..selected.len]));
                ids[index] = selected.buffer_id;
            }
            loop.bufferReturn(ids[0]);
            const last = &selectors[count];
            last.* = .{};
            loop.recvSelect(Selector, .recv, last, pairs[count].server.?, Selector.onRecv);
            try drive(loop, &last.done);
            const retried = last.outcome.?.value catch return error.ScenarioFailed;
            try expect(retried.buffer_id == ids[0]);
            loop.bufferReturn(retried.buffer_id);
            for (ids[1..count]) |id| loop.bufferReturn(id);
        }

        const DatagramPeer = struct {
            owner: Io.Owner = .{},
            receive: Io.DatagramOp = .{},
            transmit: Io.DatagramOp = .{},
            buffer: [64]u8 = undefined,
            received: ?types.RecvFrom = null,
            sent: ?types.SendTo = null,
            done: bool = false,

            fn onReceive(peer: *DatagramPeer, outcome: types.RecvFrom) void {
                peer.received = outcome;
                peer.done = true;
            }

            fn onTransmit(peer: *DatagramPeer, outcome: types.SendTo) void {
                peer.sent = outcome;
            }

            fn transmitted(peer: *const DatagramPeer) bool {
                return peer.sent != null;
            }
        };

        fn datagrams(loop: *Io) ScenarioError!void {
            const a = try loop.udpBind(&loopback4);
            defer loop.closeUdp(a);
            const b = try loop.udpBind(&loopback4);
            defer loop.closeUdp(b);
            var receiver: DatagramPeer = .{};
            var sender: DatagramPeer = .{};
            loop.recvFrom(DatagramPeer, .receive, &receiver, b, &receiver.buffer, DatagramPeer.onReceive);
            const destination = loop.udpAddress(b);
            loop.sendTo(DatagramPeer, .transmit, &sender, a, "datagram", 0, &destination, DatagramPeer.onTransmit);
            try drive(loop, &receiver.done);
            try driveUntil(loop, DatagramPeer, &sender, DatagramPeer.transmitted);
            const datagram = receiver.received.?.value catch return error.ScenarioFailed;
            try expect(std.mem.eql(u8, receiver.buffer[0..datagram.len], "datagram"));
            try expect(datagram.peer.getPort() == loop.udpAddress(a).getPort());
            try expect((sender.sent.?.value catch 0) == "datagram".len);
            if (loop.udpSegmentsMax(a) >= 3) try segmented(loop, a, b, &receiver, &sender);
        }

        const receivers_count: u32 = 4;

        /// Bound to 0.0.0.0, a socket answers to every IPv4 address at its
        /// port: here a datagram addressed to loopback. Its reply comes from
        /// the address the request went to, as the route picks a source,
        /// never from 0.0.0.0, which no peer could match its request to.
        fn wildcardReceive(loop: *Io) ScenarioError!void {
            const any4: types.IpAddress = .{ .ip4 = .{ .bytes = .{ 0, 0, 0, 0 }, .port = 0 } };
            const wildcard = try loop.udpBind(&any4);
            defer loop.closeUdp(wildcard);
            const a = try loop.udpBind(&loopback4);
            defer loop.closeUdp(a);
            var receiver: DatagramPeer = .{};
            var sender: DatagramPeer = .{};
            loop.recvFrom(DatagramPeer, .receive, &receiver, wildcard, &receiver.buffer, DatagramPeer.onReceive);
            var destination = loopback4;
            destination.setPort(loop.udpAddress(wildcard).getPort());
            loop.sendTo(DatagramPeer, .transmit, &sender, a, "wildcard", 0, &destination, DatagramPeer.onTransmit);
            try drive(loop, &receiver.done);
            try driveUntil(loop, DatagramPeer, &sender, DatagramPeer.transmitted);
            const datagram = receiver.received.?.value catch return error.ScenarioFailed;
            try expect(std.mem.eql(u8, receiver.buffer[0..datagram.len], "wildcard"));
            try expect(datagram.peer.getPort() == loop.udpAddress(a).getPort());
            try expect((sender.sent.?.value catch 0) == "wildcard".len);

            receiver.sent = null;
            sender.done = false;
            loop.recvFrom(DatagramPeer, .receive, &sender, a, &sender.buffer, DatagramPeer.onReceive);
            loop.sendTo(DatagramPeer, .transmit, &receiver, wildcard, "reply", 0, &datagram.peer, DatagramPeer.onTransmit);
            try drive(loop, &sender.done);
            try driveUntil(loop, DatagramPeer, &receiver, DatagramPeer.transmitted);
            const reply = sender.received.?.value catch return error.ScenarioFailed;
            try expect(std.mem.eql(u8, sender.buffer[0..reply.len], "reply"));
            try expect(reply.peer.eql(&destination));
        }

        const Receiver = struct {
            owner: Io.Owner = .{},
            receive: Io.DatagramOp = .{},
            buffer: [16]u8 = undefined,
            outcome: ?types.RecvFrom = null,
            deliveries: u32 = 0,

            fn onReceive(receiver: *Receiver, outcome: types.RecvFrom) void {
                receiver.outcome = outcome;
                receiver.deliveries += 1;
            }
        };

        fn receiversSettled(receivers: *const [receivers_count]Receiver) bool {
            for (receivers) |receiver| {
                if (receiver.receive.armed()) return false;
            }
            return true;
        }

        fn received(receivers: *const [receivers_count]Receiver) u32 {
            var count: u32 = 0;
            for (receivers) |receiver| {
                if (receiver.outcome) |outcome| count += @intFromBool(outcome.value != error.Canceled);
            }
            return count;
        }

        fn twoReceived(receivers: *const [receivers_count]Receiver) bool {
            return received(receivers) == 2;
        }

        /// Datagrams arrive whole, so a socket may have many receives armed
        /// at once — a QUIC endpoint keeps eight. Two datagrams take two of
        /// them; cancelling all four delivers the other two `Canceled`, and
        /// every receive delivers exactly once.
        fn manyReceives(loop: *Io) ScenarioError!void {
            const a = try loop.udpBind(&loopback4);
            defer loop.closeUdp(a);
            const b = try loop.udpBind(&loopback4);
            defer loop.closeUdp(b);
            var receivers: [receivers_count]Receiver = @splat(.{});
            for (&receivers) |*receiver| {
                loop.recvFrom(Receiver, .receive, receiver, b, &receiver.buffer, Receiver.onReceive);
            }
            try loop.tick(.nowait);
            var senders: [2]DatagramPeer = .{ .{}, .{} };
            const destination = loop.udpAddress(b);
            for (&senders) |*sender| {
                loop.sendTo(DatagramPeer, .transmit, sender, a, "one", 0, &destination, DatagramPeer.onTransmit);
            }
            try driveUntil(loop, [receivers_count]Receiver, &receivers, twoReceived);
            for (&receivers) |*receiver| loop.cancel(Receiver, .receive, receiver);
            try driveUntil(loop, [receivers_count]Receiver, &receivers, receiversSettled);
            try driveUntil(loop, Io, loop, cancelsSettled);
            for (receivers) |receiver| try expect(receiver.deliveries == 1);
            try expect(received(&receivers) == 2);
            for (&senders) |*sender| try driveUntil(loop, DatagramPeer, sender, DatagramPeer.transmitted);
        }

        /// UDP GSO: three segments in one send arrive as three datagrams.
        fn segmented(loop: *Io, a: types.UdpSocket, b: types.UdpSocket, receiver: *DatagramPeer, sender: *DatagramPeer) ScenarioError!void {
            sender.sent = null;
            const destination = loop.udpAddress(b);
            loop.sendTo(DatagramPeer, .transmit, sender, a, "aaaabbbbcc", 4, &destination, DatagramPeer.onTransmit);
            const expected = [_][]const u8{ "aaaa", "bbbb", "cc" };
            for (expected) |segment| {
                receiver.done = false;
                loop.recvFrom(DatagramPeer, .receive, receiver, b, &receiver.buffer, DatagramPeer.onReceive);
                try drive(loop, &receiver.done);
                const datagram = receiver.received.?.value catch return error.ScenarioFailed;
                try expect(std.mem.eql(u8, receiver.buffer[0..datagram.len], segment));
            }
            try driveUntil(loop, DatagramPeer, sender, DatagramPeer.transmitted);
            try expect((sender.sent.?.value catch 0) == 10);
        }

        const Writer = struct {
            owner: Io.Owner = .{},
            write: Io.Op = .{},
            outcome: ?types.Write = null,
            done: bool = false,

            fn onWrite(writer: *Writer, outcome: types.Write) void {
                writer.outcome = outcome;
                writer.done = true;
            }
        };

        fn fileWrite(loop: *Io) ScenarioError!void {
            const path = "/tmp/zev-conformance-write.log";
            const file = try loop.backend.testFileCreate(path);
            defer loop.backend.testFileClose(file, path);
            var writer: Writer = .{};
            for ([_][]const u8{ "first line\n", "second line\n" }) |line| {
                writer.done = false;
                loop.write(Writer, .write, &writer, file, line, Writer.onWrite);
                try drive(loop, &writer.done);
                try expect((writer.outcome.?.value catch 0) == line.len);
            }
            var buffer: [64]u8 = undefined;
            try expect(std.mem.eql(u8, loop.backend.testFileRead(file, &buffer), "first line\nsecond line\n"));
        }

        const Waiter = struct {
            owner: Io.Owner = .{},
            wait: Io.Op = .{},
            outcome: ?types.Wait = null,
            deliveries: u32 = 0,
            done: bool = false,

            fn onWait(waiter: *Waiter, outcome: types.Wait) void {
                waiter.outcome = outcome;
                waiter.deliveries += 1;
                waiter.done = true;
            }
        };

        fn notifier(loop: *Io) ScenarioError!void {
            var wakeup: Io.Notifier = undefined;
            try loop.notifierInit(&wakeup);
            defer loop.notifierDeinit(&wakeup);
            var waiter: Waiter = .{};
            loop.wait(Waiter, .wait, &waiter, &wakeup, Waiter.onWait);
            try loop.tick(.nowait);
            try expect(!waiter.done);
            wakeup.notify();
            wakeup.notify();
            try drive(loop, &waiter.done);
            try expect(waiter.deliveries == 1);
            _ = waiter.outcome.?.value catch return error.ScenarioFailed;
            // A waiter can be cancelled too, and still delivers once.
            waiter.done = false;
            loop.wait(Waiter, .wait, &waiter, &wakeup, Waiter.onWait);
            try loop.tick(.nowait);
            loop.cancel(Waiter, .wait, &waiter);
            try drive(loop, &waiter.done);
            try expect(waiter.deliveries == 2);
            try driveUntil(loop, Io, loop, cancelsSettled);
        }

        const Alarm = struct {
            owner: Io.Owner = .{},
            timer: Io.Timer = .{},
            fired_at: u64 = 0,
            loop: *Io,
            done: bool = false,

            fn onFire(alarm: *Alarm) void {
                alarm.fired_at = alarm.loop.now();
                alarm.done = true;
            }
        };

        fn timerFires(loop: *Io) ScenarioError!void {
            var alarm: Alarm = .{ .loop = loop };
            const start = loop.now();
            const delay = 5 * std.time.ns_per_ms;
            loop.timerSet(Alarm, .timer, &alarm, start + delay, Alarm.onFire);
            try drive(loop, &alarm.done);
            try expect(alarm.fired_at >= start + delay);
            try expect(!alarm.timer.armed());
        }
    };
}
