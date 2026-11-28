# zev

A zero-allocation, io_uring-first event loop for Zig 0.17, built for
[zoxy](https://github.com/zoxy-io/zoxy)'s single-threaded proxy.

- **Exactly one delivery per armed op**, cancels included, owned by the
  library: callbacks never run inside the call that armed or cancelled
  their op, nor inside another callback.
- **Userspace timers** that move earlier or later synchronously and ride
  the backend's one wait per tick — no timer ever costs a syscall.
- **No allocation after `init`**, and a completion queue that cannot
  overflow because the loop counts and asserts its bound.
- **Three backends under one generic layer**: io_uring (production), a
  deterministic simulator (seeded faults, virtual clock), and kqueue for
  macOS development.

```zig
const std = @import("std");
const zev = @import("zev");
const Io = zev.Loop(zev.Platform); // zev.Loop(zev.Simulator) under test

const Stream = struct {
    owner: Io.Owner = .{},
    recv: Io.Op = .{},
    idle: Io.Timer = .{},
    loop: *Io,
    socket: zev.Socket,
    buffer: [4096]u8 = undefined,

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
    }
};
```

The example is compiled and run by `src/example_test.zig`.

Read [docs/DESIGN.md](docs/DESIGN.md) for the design,
[docs/TIGER_STYLE.md](docs/TIGER_STYLE.md) for the rules, and
[CLAUDE.md](CLAUDE.md) for the gates. `zig build ci` runs them all;
`zig build test -Dlinux-docker` runs the io_uring backend against a real
kernel from macOS.
