//! The backend contract (DESIGN.md §2). A backend is minimal by design: it
//! performs operation records, hands back completion records up to a wait
//! deadline, reads a monotonic clock, and owns the few socket syscalls that
//! are synchronous. Everything a caller relies on for ordering — timers,
//! cancel bookkeeping, deferred delivery, the per-tick bound and the frozen
//! clock — lives once, in the generic layer above it, so no backend can
//! diverge on it.
//!
//! `assertBackend` checks every declaration by its full signature, not by
//! name, so a drifted backend fails to compile with the declaration and the
//! expected type in the message.

const std = @import("std");

const types = @import("types.zig");

/// Whether a backend may shape the API (docs/TIGER_STYLE.md, Backends).
pub const Authority = enum {
    /// io_uring and the simulator: the contract exists because of them.
    defining,
    /// kqueue: implements the contract for development and has no vote.
    conforming,
};

pub const ReapError = error{
    /// Simulator only: work is pending and nothing can ever become ready.
    Deadlock,
    SystemResources,
    Unexpected,
};

pub const NotifierError = error{ SystemResources, Unexpected };

/// What the generic layer hands `Backend.init`: every count the caller
/// stated, already checked against each other.
pub fn Config(comptime BackendOptions: type) type {
    return struct {
        /// Completions that can be outstanding at once: armed ops plus
        /// cancels in flight. The completion queue is sized to hold all of
        /// them, so it cannot overflow.
        completion_entries: u32,
        /// Operations one tick may stage before the backend must flush.
        submission_entries: u16,
        /// Provided buffers in the one buffer group; zero for none.
        buffer_count: u16,
        buffer_bytes: u32,
        backend: BackendOptions,
    };
}

pub fn assertBackend(comptime B: type) void {
    comptime {
        for ([_][]const u8{
            "Options",
            "OpState",
            "DatagramState",
            "NotifierState",
            "InitError",
        }) |name| {
            if (!@hasDecl(B, name)) missing(B, name);
            if (@TypeOf(@field(B, name)) != type) wrongKind(B, name, "a type");
        }
        if (!@hasDecl(B, "authority")) missing(B, "authority");
        if (@TypeOf(B.authority) != Authority) wrongKind(B, "authority", "a zev Authority");
        if (!@hasDecl(B, "name")) missing(B, "name");
        if (!@hasDecl(B, "unix_path_bytes_max")) missing(B, "unix_path_bytes_max");
        if (@TypeOf(B.unix_path_bytes_max) != u32) wrongKind(B, "unix_path_bytes_max", "a u32");

        const signatures = .{
            .{ "init", fn (*B, std.mem.Allocator, Config(B.Options)) B.InitError!void },
            .{ "deinit", fn (*B, std.mem.Allocator) void },
            .{ "submit", fn (*B, u64, *B.OpState, *const types.Operation) void },
            .{ "cancel", fn (*B, u64, *B.OpState) void },
            .{ "reap", fn (*B, []types.Completion, ?u64) ReapError!u32 },
            .{ "nowNs", fn (*B) u64 },
            .{ "errorClass", fn (u16) types.ErrorClass },
            .{ "finishConnect", fn (*B, *B.OpState, i32) i32 },
            .{ "datagramPeer", fn (*const B.DatagramState) types.IpAddress },
            .{ "bufferSlice", fn (*B, u16) []u8 },
            .{ "bufferReturn", fn (*B, u16) void },
            .{ "notifierInit", fn (*B, *B.NotifierState) NotifierError!void },
            .{ "notifierDeinit", fn (*B, *B.NotifierState) void },
            .{ "notify", fn (*B.NotifierState) void },
            .{ "listen", fn (*B, *const types.Address, types.ListenOptions) types.ListenError!types.Listener },
            .{ "listenerAddress", fn (*B, types.Listener) types.IpAddress },
            .{ "closeListener", fn (*B, types.Listener) void },
            .{ "udpBind", fn (*B, *const types.IpAddress) types.ListenError!types.UdpSocket },
            .{ "udpAddress", fn (*B, types.UdpSocket) types.IpAddress },
            .{ "udpSegmentsMax", fn (*B, types.UdpSocket) u16 },
            .{ "closeUdp", fn (*B, types.UdpSocket) void },
            .{ "close", fn (*B, types.Socket) void },
            .{ "shutdown", fn (*B, types.Socket, types.ShutdownHow) void },
            .{ "setNodelay", fn (*B, types.Socket) types.SetOptionError!void },
            .{ "setLingerRst", fn (*B, types.Socket) types.SetOptionError!void },
            .{ "peerAddress", fn (*B, types.Socket) types.IpAddress },
            .{ "localAddress", fn (*B, types.Socket) types.IpAddress },
            .{ "lastErrno", fn (*const B) u16 },
        };
        for (signatures) |entry| {
            const name: []const u8 = entry[0];
            const Expected: type = entry[1];
            if (!@hasDecl(B, name)) missing(B, name);
            const Actual = @TypeOf(@field(B, name));
            if (Actual != Expected) {
                @compileError("zev backend " ++ @typeName(B) ++ "." ++ name ++
                    " has type " ++ @typeName(Actual) ++ ", the contract requires " ++
                    @typeName(Expected));
            }
        }
    }
}

fn missing(comptime B: type, comptime name: []const u8) noreturn {
    @compileError("zev backend " ++ @typeName(B) ++ " is missing the public declaration '" ++
        name ++ "' (src/contract.zig)");
}

fn wrongKind(comptime B: type, comptime name: []const u8, comptime expected: []const u8) noreturn {
    @compileError("zev backend " ++ @typeName(B) ++ "." ++ name ++ " must be " ++ expected);
}
