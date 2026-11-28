//! The README's example, compiled and run under the simulator so the
//! README cannot drift from the API.

const std = @import("std");
const zev = @import("root.zig");

const Io = zev.Loop(zev.Simulator);

// --- README example begins -------------------------------------------------
const Stream = struct {
    owner: Io.Owner = .{},
    recv: Io.Op = .{},
    idle: Io.Timer = .{},
    loop: *Io,
    socket: zev.Socket,
    buffer: [4096]u8 = undefined,
    closed: bool = false,

    fn start(stream: *Stream) void {
        stream.armIdle();
        stream.loop.recv(Stream, .recv, stream, stream.socket, &stream.buffer, onRecv);
    }

    fn armIdle(stream: *Stream) void {
        // Earlier or later, armed or not: a store or a heap move, never a syscall.
        stream.loop.timerSet(Stream, .idle, stream, stream.loop.now() + 30 * std.time.ns_per_s, onIdle);
    }

    fn onRecv(stream: *Stream, outcome: zev.Recv) void {
        const bytes = outcome.value catch return stream.teardown();
        _ = bytes; // ... use stream.buffer[0..bytes]
        stream.armIdle();
        stream.loop.recv(Stream, .recv, stream, stream.socket, &stream.buffer, onRecv);
    }

    fn onIdle(stream: *Stream) void {
        stream.teardown();
    }

    /// Teardown is a state: force what is armed, then wait for the drain.
    fn teardown(stream: *Stream) void {
        if (stream.owner.closing()) return;
        stream.loop.timerStop(Stream, .idle, stream);
        stream.loop.shutdown(stream.socket, .both); // the armed recv completes
        stream.loop.close(Stream, stream, onDrained);
    }

    fn onDrained(stream: *Stream) void {
        stream.loop.closeSocket(stream.socket); // nothing references it now
        stream.closed = true;
    }
};
// --- README example ends ---------------------------------------------------

const Acceptor = struct {
    owner: Io.Owner = .{},
    accept: Io.Op = .{},
    connect: Io.Op = .{},
    server: ?zev.Socket = null,
    client: ?zev.Socket = null,

    fn onAccept(acceptor: *Acceptor, outcome: zev.Accept) void {
        acceptor.server = outcome.value catch unreachable;
    }

    fn onConnect(acceptor: *Acceptor, outcome: zev.Connect) void {
        acceptor.client = outcome.value catch unreachable;
    }
};

test "example: an idle stream tears itself down and drains" {
    var loop: Io = undefined;
    try loop.init(std.testing.allocator, .{
        .ops_max = 8,
        .cancels_max = 1,
        .timers_max = 1,
        .submission_entries = 8,
        .buffer_count = 0,
        .buffer_bytes = 0,
        .backend = .{
            .seed = 0,
            .sockets_max = 2,
            .listeners_max = 1,
            .udp_sockets_max = 0,
            .socket_buffer_bytes = 64,
            .datagrams_max = 0,
            .datagram_bytes_max = 0,
            .files_max = 0,
            .file_bytes_max = 0,
            .notifiers_max = 0,
            .faults = zev.Simulator.Faults.none,
        },
    });
    defer loop.deinit(std.testing.allocator);
    const listener = try loop.listen(&.{ .ip = .{ .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = 0 } } }, .{ .backlog = 1, .reuse_port = false });
    defer loop.closeListener(listener);
    const address: zev.Address = .{ .ip = loop.listenerAddress(listener) };
    var acceptor: Acceptor = .{};
    loop.accept(Acceptor, .accept, &acceptor, listener, Acceptor.onAccept);
    loop.connect(Acceptor, .connect, &acceptor, &address, Acceptor.onConnect);
    try loop.run();

    var stream: Stream = .{ .loop = &loop, .socket = acceptor.server.? };
    stream.start();
    try loop.run();
    try std.testing.expect(stream.closed);
    try std.testing.expect(loop.now() >= 30 * std.time.ns_per_s);
    loop.closeSocket(acceptor.client.?);
}
