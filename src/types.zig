//! The vocabulary shared by the generic layer and every backend: handles,
//! addresses, the operation records a backend is asked to perform, the
//! completion records it hands back, and the narrow error sets callers see.
//!
//! Nothing here names an OS interface. Errnos are numbers in the backend's
//! own numbering; only the backend knows what they mean, and it says so
//! through `ErrorClass` (DESIGN.md §4).

const std = @import("std");

const assert = std.debug.assert;

pub const IpAddress = std.Io.net.IpAddress;

/// A connected stream socket. Real backends carry an fd; the simulator
/// carries an index into its socket table.
pub const Socket = enum(i32) { _ };

/// A listening stream socket, a type of its own so a data op cannot be
/// handed one.
pub const Listener = enum(i32) { _ };

/// A bound datagram socket, a type of its own so a stream op cannot be
/// handed one.
pub const UdpSocket = enum(i32) { _ };

/// A file the caller opened for appending (an access log). zev writes to
/// it and never opens or closes it.
pub const File = enum(i32) { _ };

/// A dial or listen destination: an IP address, or the path of a
/// filesystem `AF_UNIX` socket. The path is borrowed and must outlive
/// every operation that names it. How long a path may be is the backend's
/// (`Loop.unix_path_bytes_max`): Linux's `sockaddr_un` holds 107 bytes and
/// Darwin's 103, and the shorter platform does not set the limit.
pub const Address = union(enum) {
    ip: IpAddress,
    unix: []const u8,
};

/// The most provided buffers one group holds: io_uring's buffer ids are
/// 16-bit and its rings hold at most 2^15 entries (documented:
/// io_uring_register_buf_ring(3)).
pub const buffer_count_max: u16 = 1 << 15;

/// `UDP_MAX_SEGMENTS`: the most datagrams one segmented send carries.
pub const udp_segments_max: u16 = 64;

pub const ShutdownHow = enum(u8) {
    /// Force an armed receive to complete while the socket stays writable.
    read,
    write,
    both,
};

pub const ListenOptions = struct {
    backlog: u31,
    /// Whether several processes may bind the same address and port.
    reuse_port: bool,
};

/// The backend-neutral meaning of an errno: what the generic layer maps
/// into each operation's error set, and what a caller classifies pressure
/// by. Backends own the errno numbers; this is their shared vocabulary.
pub const ErrorClass = enum(u8) {
    canceled,
    reset,
    broken_pipe,
    refused,
    unreachable_host,
    timed_out,
    /// The provided-buffer group was empty when data arrived (ENOBUFS on a
    /// buffer-select receive). Backpressure, not a fault.
    no_buffers,
    out_of_memory,
    fd_limit,
    address_unavailable,
    address_in_use,
    access_denied,
    unsupported,
    io,
    /// The kernel refused the call's arguments (EINVAL). A segmented
    /// datagram send acts on it: Linux's answer to a segment the path
    /// cannot carry. Anywhere else it is a failure like `other`.
    invalid,
    other,
};

pub const AcceptError = error{ Canceled, Unexpected };
pub const ConnectError = error{ Refused, Unreachable, Canceled, Unexpected };
pub const RecvError = error{ EndOfStream, Reset, Canceled, Unexpected };
pub const RecvSelectError = error{ EndOfStream, Reset, Canceled, NoBuffers, Unexpected };
pub const SendError = error{ Reset, Canceled, Unexpected };
pub const RecvFromError = error{ Canceled, Unexpected };
pub const SendToError = error{ Canceled, Unsupported, Unexpected };
pub const WriteError = error{ Canceled, Unexpected };
pub const WaitError = error{ Canceled, Unexpected };

pub const ListenError = error{
    AddressInUse,
    AddressUnavailable,
    AccessDenied,
    /// The host has no such address family (no IPv6, say).
    AddressFamilyUnsupported,
    NameTooLong,
    SystemResources,
    Unexpected,
};

pub const SetOptionError = error{Unexpected};

/// What one operation delivered: its value or a narrow error, and the raw
/// errno behind the error (zero on success), so mapping never loses the
/// cause (docs/TIGER_STYLE.md, All errors handled).
pub fn Outcome(comptime Value: type, comptime Error: type) type {
    return struct {
        value: Error!Value,
        errno: u16,
    };
}

/// A buffer-select receive's success: how many bytes landed, and which of
/// the group's buffers holds them. The id is a claim ticket, valid until
/// returned to the group.
pub const Selected = struct {
    len: u32,
    buffer_id: u16,
};

/// One datagram: its length (zero is legal) and its sender. `len` equal to
/// the buffer's length means it may have been cut.
pub const Datagram = struct {
    len: u32,
    peer: IpAddress,
};

pub const Accept = Outcome(Socket, AcceptError);
pub const Connect = Outcome(Socket, ConnectError);
pub const Recv = Outcome(u32, RecvError);
pub const RecvSelect = Outcome(Selected, RecvSelectError);
pub const Send = Outcome(u32, SendError);
pub const RecvFrom = Outcome(Datagram, RecvFromError);
pub const SendTo = Outcome(u32, SendToError);
pub const Write = Outcome(u32, WriteError);
pub const Wait = Outcome(void, WaitError);

/// The outcome type an operation kind delivers.
pub fn OutcomeOf(comptime kind: Kind) type {
    return switch (kind) {
        .none => @compileError("zev: no operation delivers kind .none"),
        .accept => Accept,
        .connect => Connect,
        .recv => Recv,
        .recv_select => RecvSelect,
        .send => Send,
        .recv_from => RecvFrom,
        .send_to => SendTo,
        .write => Write,
        .wait => Wait,
    };
}

/// The closed set of operations. Each armed op delivers exactly one
/// terminal completion (DESIGN.md §3).
pub const Kind = enum(u8) {
    none,
    accept,
    connect,
    recv,
    recv_select,
    send,
    recv_from,
    send_to,
    write,
    wait,
};

/// One operation as the generic layer hands it to a backend. Pointers and
/// slices are borrowed from the caller and must stay valid until the
/// operation's completion is delivered.
pub const Operation = union(Kind) {
    none: void,
    accept: struct { listener: Listener },
    connect: struct { address: *const Address },
    recv: struct { socket: Socket, buffer: []u8 },
    recv_select: struct { socket: Socket },
    send: struct { socket: Socket, bytes: []const u8 },
    /// `datagram` is the op's `Backend.DatagramState`, type-erased: the
    /// message header the kernel reads and writes lives there.
    recv_from: struct { socket: UdpSocket, buffer: []u8, datagram: *anyopaque },
    send_to: struct {
        socket: UdpSocket,
        bytes: []const u8,
        /// Zero: `bytes` is one datagram. Otherwise datagrams of
        /// `segment_bytes` each, the last possibly shorter, sent as one op.
        segment_bytes: u16,
        peer: IpAddress,
        datagram: *anyopaque,
    },
    write: struct { file: File, bytes: []const u8 },
    /// `notifier` is the `Backend.NotifierState` to wait on, type-erased.
    wait: struct { notifier: *anyopaque },
};

/// What a backend hands back for one submission: the caller's tag, the
/// kernel-style result (a value, or a negated errno in the backend's own
/// numbering), and flags in io_uring's CQE encoding — the buffer id of a
/// buffer-select receive rides in the upper 16 bits with bit 0 set.
pub const Completion = struct {
    user_data: u64,
    result: i32,
    flags: u32,

    pub const flag_buffer: u32 = 1 << 0;
    pub const buffer_shift: u5 = 16;

    pub fn bufferId(completion: *const Completion) ?u16 {
        if (completion.flags & flag_buffer == 0) return null;
        return @intCast(completion.flags >> buffer_shift);
    }
};

/// The tag every cancel submission carries, so its own completion is
/// recognised and consumed by the loop rather than delivered. No op cell
/// can encode to it: its pointer half is not a user-space address.
pub const cancel_user_data: u64 = std.math.maxInt(u64);

comptime {
    assert(@sizeOf(Completion) == 16);
    assert(udp_segments_max == 64);
}
