# zev

[![CI](https://github.com/zoxy-io/zev/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/zoxy-io/zev/actions/workflows/ci.yml)

zev is the single-threaded Zig event loop behind [zoxy](https://github.com/zoxy-io/zoxy).
It handles stream sockets, datagrams, file writes and timers without allocating
after `init`. Each armed I/O operation gets one callback, even if cancelled.
Callbacks run from the loop, never inline or nested.

`zev.Platform` uses io_uring on Linux 6.1+ and kqueue on macOS for development.
For tests, `zev.Loop(zev.Simulator)` provides a virtual clock and seeded I/O faults.

## Install

With Zig 0.17.1, run `zig fetch --save git+https://github.com/zoxy-io/zev.git`.
Then add the module to your executable in `build.zig`:

```zig
const dep = b.dependency("zev", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("zev", dep.module("zev"));
```

## Run a timer

This program prints `timeout` once and exits. The timer lives in `Alarm`;
`run()` returns when there is no work left.

```zig
const std = @import("std");
const zev = @import("zev");
const Io = zev.Loop(zev.Platform);

const Alarm = struct {
    owner: Io.Owner = .{},
    timer: Io.Timer = .{},

    fn onTimeout(_: *Alarm) void {
        std.debug.print("timeout\n", .{});
    }
};

pub fn main(init: std.process.Init) !void {
    var loop: Io = undefined;
    try loop.init(init.gpa, .{
        .ops_max = 1,
        .cancels_max = 0,
        .timers_max = 1,
        .submission_entries = 1,
        .buffer_count = 0,
        .buffer_bytes = 0,
        .backend = .{},
    });
    defer loop.deinit(init.gpa);

    var alarm: Alarm = .{};
    const deadline = loop.now() + 10 * std.time.ns_per_ms;
    loop.timerSet(Alarm, .timer, &alarm, deadline, Alarm.onTimeout);
    errdefer loop.timerStop(Alarm, .timer, &alarm);
    try loop.run();
}
```

For socket I/O, see the [stream with an idle timeout](src/example_test.zig).
The [design](docs/DESIGN.md) covers cancellation, owner lifetimes and memory budgets.
