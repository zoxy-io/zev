//! zev: a zero-allocation, io_uring-first event loop for Zig (docs/DESIGN.md).
//!
//! A caller instantiates `Loop(Backend)` once and embeds `Op`, `Timer`,
//! `Post` and exactly one `Owner` in the structs that use them:
//!
//!     const Io = zev.Loop(zev.Platform);
//!     const Stream = struct {
//!         owner: Io.Owner = .{},
//!         recv: Io.Op = .{},
//!         deadline: Io.Timer = .{},
//!     };
//!     loop.recv(Stream, .recv, stream, socket, buffer, onRecv);

const builtin = @import("builtin");
const std = @import("std");

const types = @import("types.zig");

pub const Loop = @import("loop.zig").Loop;
pub const completions_per_tick_max = @import("loop.zig").completions_per_tick_max;
pub const timers_per_tick_max = @import("loop.zig").timers_per_tick_max;

pub const contract = @import("contract.zig");
pub const Authority = contract.Authority;
pub const ReapError = contract.ReapError;

pub const Simulator = @import("backend/Simulator.zig");
/// The production backend, on Linux.
pub const IoUring = if (builtin.os.tag == .linux) @import("backend/IoUring.zig") else void;
/// The development backend, on macOS. It conforms to the API and has no
/// vote in it (docs/DESIGN.md §2).
pub const Kqueue = if (builtin.os.tag.isDarwin()) @import("backend/Kqueue.zig") else void;
/// The real backend for the target: io_uring on Linux, kqueue on macOS.
pub const Platform = if (builtin.os.tag == .linux) IoUring else Kqueue;

comptime {
    // The production cells callers multiply by their slot counts, checked
    // wherever a Linux build compiles — `zig build cross` from any host. A
    // change here is deliberate, with its reason in the commit.
    if (builtin.os.tag == .linux) {
        std.debug.assert(@sizeOf(Loop(IoUring).Op) == 16);
        std.debug.assert(@sizeOf(Loop(IoUring).DatagramOp) == 224);
    }
}

pub const IpAddress = types.IpAddress;
pub const Address = types.Address;
pub const Socket = types.Socket;
pub const Listener = types.Listener;
pub const UdpSocket = types.UdpSocket;
pub const File = types.File;
pub const ShutdownHow = types.ShutdownHow;
pub const ListenOptions = types.ListenOptions;
pub const ErrorClass = types.ErrorClass;
pub const Outcome = types.Outcome;
pub const Selected = types.Selected;
pub const Datagram = types.Datagram;

pub const Accept = types.Accept;
pub const Connect = types.Connect;
pub const Recv = types.Recv;
pub const RecvSelect = types.RecvSelect;
pub const Send = types.Send;
pub const RecvFrom = types.RecvFrom;
pub const SendTo = types.SendTo;
pub const Write = types.Write;
pub const Wait = types.Wait;

pub const AcceptError = types.AcceptError;
pub const ConnectError = types.ConnectError;
pub const RecvError = types.RecvError;
pub const RecvSelectError = types.RecvSelectError;
pub const SendError = types.SendError;
pub const RecvFromError = types.RecvFromError;
pub const SendToError = types.SendToError;
pub const WriteError = types.WriteError;
pub const WaitError = types.WaitError;
pub const ListenError = types.ListenError;
pub const SetOptionError = types.SetOptionError;

test {
    _ = @import("heap.zig");
    // The io_uring backend's own tests: the kernel answers only it can get.
    if (builtin.os.tag == .linux) _ = @import("backend/IoUring.zig");
    _ = @import("backend/sockaddr.zig");
    _ = @import("backend/waiters.zig");
    _ = @import("loop_test.zig");
    _ = @import("conformance_test.zig");
    _ = @import("example_test.zig");
}
