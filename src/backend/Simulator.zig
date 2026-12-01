//! The deterministic simulator backend (DESIGN.md §6): virtual stream and
//! datagram sockets, a virtual clock, and a seeded adversary that delays
//! completions, cuts reads and writes short, resets connections, refuses
//! or black-holes dials and drops datagrams. One seed replays exactly: no
//! wall clock, no unseeded randomness, no address-dependent order.
//!
//! It is never kinder than the kernel (docs/TIGER_STYLE.md, Backends):
//! short transfers are the rule under faults, completions on two sockets
//! arrive in any order, and a cancel races its target the way io_uring's
//! does — a target that already completed keeps its own result.
//!
//! It also checks the caller: closing a socket with an op still armed on it
//! is an assertion here, where a real kernel would complete the op against
//! a reused descriptor.

const std = @import("std");

const contract = @import("../contract.zig");
const heap_module = @import("../heap.zig");
const types = @import("../types.zig");

const assert = std.debug.assert;

const Simulator = @This();

pub const name = "simulator";
pub const authority: contract.Authority = .defining;
/// Linux's: the simulator models the production platform.
pub const unix_path_bytes_max: u32 = 107;

/// The simulator's own errno numbering. Only `errorClass` reads it.
pub const Errno = enum(u16) {
    canceled = 1,
    reset = 2,
    broken_pipe = 3,
    refused = 4,
    no_buffers = 5,
    out_of_memory = 6,
    not_found = 7,
    fd_limit = 8,
    unreachable_host = 9,
    io = 10,
    no_space = 11,
    address_in_use = 12,
    name_too_long = 13,
    /// EADDRNOTAVAIL: the ephemeral port range is exhausted.
    address_unavailable = 14,
    /// EINVAL: refused arguments, which only a segmented send acts on.
    invalid = 15,
};

pub const Faults = struct {
    /// Every completion is delayed by a uniform draw from [0, this].
    delay_ns_max: u64,
    /// Virtual time one reap costs, drawn from [0, this]: the staleness a
    /// tick's frozen clock carries.
    tick_ns_max: u64,
    /// Parts per million. A transfer that could move n bytes moves fewer.
    partial_ppm: u32,
    /// A transfer attempt resets its connection instead.
    reset_ppm: u32,
    /// A transfer attempt fails under kernel pressure instead, with
    /// `pressure_errno`; the connection is untouched and the next attempt
    /// may succeed.
    pressure_ppm: u32,
    /// A dial fails under kernel pressure instead, with `pressure_errno`:
    /// the exhaustion `socket()` meets (ENFILE) or `connect()` does
    /// (EADDRNOTAVAIL), our own and not the origin's verdict, as a refusal
    /// is.
    dial_pressure_ppm: u32,
    /// The errno a pressure fault fails with: ENOMEM unless a scenario
    /// names another, so each class a caller tells apart is reachable.
    pressure_errno: Errno,
    /// A dial with a listener behind it is refused anyway.
    refuse_ppm: u32,
    /// A dial never completes; only a cancel ends it.
    black_hole_ppm: u32,
    /// A datagram is lost.
    drop_ppm: u32,
    /// Every datagram is in flight for a uniform draw from [0, this] before
    /// it reaches its socket, so datagrams can arrive out of order. While
    /// in flight it is the network's: the socket it is for may close.
    datagram_delay_ns_max: u64,
    /// An accept finds the fd table full (EMFILE); the connection waits.
    fd_limit_ppm: u32,
    /// A dial finds no route (EHOSTUNREACH).
    unreachable_ppm: u32,
    /// A segmented datagram send is refused, by the device (EIO) or by a
    /// path too narrow for its segments (EINVAL), each half the time.
    gso_refused_ppm: u32,
    /// A datagram arrives twice, each copy its own receive.
    duplicate_ppm: u32,
    /// A datagram arrives with one octet changed.
    corrupt_ppm: u32,
    /// A send is NAT-rebound: from it on, its socket's datagrams carry a
    /// new source port, for good, and replies to that port still arrive.
    rebind_ppm: u32,
    /// A datagram arrives from source port 0, as a spoofed or broken
    /// sender's can: Linux delivers it (`__udp4_lib_rcv` checks no source
    /// port), and no reply can go to it, since `sendTo` asserts a port.
    zero_source_ppm: u32,

    /// No faults and no delay: the order a cost scenario counts in.
    pub const none: Faults = .{
        .delay_ns_max = 0,
        .tick_ns_max = 0,
        .partial_ppm = 0,
        .reset_ppm = 0,
        .pressure_ppm = 0,
        .dial_pressure_ppm = 0,
        .pressure_errno = .out_of_memory,
        .refuse_ppm = 0,
        .black_hole_ppm = 0,
        .drop_ppm = 0,
        .datagram_delay_ns_max = 0,
        .fd_limit_ppm = 0,
        .unreachable_ppm = 0,
        .gso_refused_ppm = 0,
        .duplicate_ppm = 0,
        .corrupt_ppm = 0,
        .rebind_ppm = 0,
        .zero_source_ppm = 0,
    };
};

pub const Options = struct {
    seed: u64,
    sockets_max: u16,
    listeners_max: u8,
    udp_sockets_max: u8,
    socket_buffer_bytes: u32,
    datagrams_max: u16,
    datagram_bytes_max: u16,
    files_max: u8,
    file_bytes_max: u32,
    notifiers_max: u8,
    faults: Faults,
};

pub const InitError = error{OutOfMemory};

pub const OpState = struct {
    user_data: u64 = 0,
    operation: types.Operation = .none,
    /// The deferred list: writes and datagram sends wait one reap, so a
    /// cancel can win against them as it can against a queued kernel op.
    next: ?*OpState = null,
    status: Status = .idle,

    pub const Status = enum(u8) {
        idle,
        /// Waiting on its resource: data, a peer, a connection, a notify.
        pending,
        /// Its completion is decided and queued for delivery.
        scheduled,
        /// Taken by a strand (`strandPending`, `strandNext`): it waits on
        /// nothing and never completes, and a cancel finds nothing.
        stranded,
    };
};

pub const DatagramState = struct {
    peer: types.IpAddress = unspecified,
};

pub const NotifierState = struct {
    index: u8 = notifier_none,
    notified: bool = false,
    waiter: ?*OpState = null,
};

const notifier_none: u8 = std.math.maxInt(u8);
const index_none: u16 = std.math.maxInt(u16);
const backlog_max: u8 = 64;
const ephemeral_port_first: u16 = 40000;
const unspecified: types.IpAddress = .{ .ip4 = .{ .bytes = .{ 0, 0, 0, 0 }, .port = 0 } };

const Event = struct {
    key_ns: u64 = 0,
    sequence: u64 = 0,
    heap_index: u32 = heap_module.index_none,
    user_data: u64 = 0,
    result: i32 = 0,
    flags: u32 = 0,
    op: ?*OpState = null,
    next_free: u32 = 0,
};

/// A datagram in flight: on the network, due at `key_ns`, ties in the
/// order they were sent.
const Flight = struct {
    key_ns: u64 = 0,
    sequence: u64 = 0,
    heap_index: u32 = heap_module.index_none,
    from: types.IpAddress = unspecified,
    to: types.IpAddress = unspecified,
    /// This flight's own slot of the network's slab, fixed at init.
    bytes: []u8 = &.{},
    len: u16 = 0,
    corruption: ?Corruption = null,
    next_free: u32 = 0,
};

const Stream = struct {
    open: bool = false,
    peer: u16 = index_none,
    local: types.IpAddress = unspecified,
    remote: types.IpAddress = unspecified,
    inbox: []u8 = &.{},
    inbox_head: u32 = 0,
    inbox_len: u32 = 0,
    /// The peer sent FIN: once `inbox` drains, receives see end of stream.
    peer_write_closed: bool = false,
    read_shut: bool = false,
    write_shut: bool = false,
    reset: bool = false,
    linger_rst: bool = false,
    /// A test's fault for the next transfer on this socket (`failNextTransfer`).
    fault: ?Errno = null,
    recv_op: ?*OpState = null,
    send_op: ?*OpState = null,
    /// Ops armed on this socket, pending or scheduled.
    armed: u8 = 0,
    /// Of those, the ones stranded (`strandPending`, `strandNext`): armed
    /// for good, so a close under one is the caller's bug, which the close
    /// check catches; only `abandon` lets them go.
    stranded: u8 = 0,
    /// Made by a dial or an accept whose decided completion a strand took:
    /// open, as the kernel's file is once installed, and its owner will
    /// never learn it. `abandonQueuedSockets` lets it go at teardown.
    orphaned: bool = false,
};

const ListenerEntry = struct {
    open: bool = false,
    /// A unix listener's own copy of its path, which `address` points at:
    /// the caller's bytes need not outlive the `listen` call.
    unix_path: [unix_path_bytes_max]u8 = undefined,
    address: types.Address = .{ .ip = unspecified },
    backlog: [backlog_max]u16 = undefined,
    backlog_len: u8 = 0,
    backlog_max: u8 = 0,
    accept_op: ?*OpState = null,
    /// A test's fault for the next accept (`failNextAccept`).
    accept_fault: ?Errno = null,
};

const UdpEntry = struct {
    open: bool = false,
    address: types.IpAddress = unspecified,
    /// The address peers see: the bound one until a NAT rebind moves its
    /// port. Datagrams to either reach this socket — kinder than a NAT,
    /// which loses the old mapping, but a simulated peer knows only the
    /// bound address (`udpAddress`), so it must stay reachable.
    external: types.IpAddress = unspecified,
    slab: []u8 = &.{},
    lengths: []u16 = &.{},
    senders: []types.IpAddress = &.{},
    head: u16 = 0,
    len: u16 = 0,
    /// Receives waiting for a datagram, oldest first, linked through
    /// `OpState.next`: many may wait on one socket, as on io_uring, and
    /// each takes one whole datagram.
    recv_head: ?*OpState = null,
    recv_tail: ?*OpState = null,
    armed: u32 = 0,
    /// Of those, the ones stranded, as a stream's.
    stranded: u32 = 0,

    /// Take a receive off the waiting queue, wherever it is in it.
    fn unlinkReceive(entry: *UdpEntry, state: *OpState) void {
        var previous: ?*OpState = null;
        var node = entry.recv_head;
        while (node) |current| : (node = current.next) {
            if (current != state) {
                previous = current;
                continue;
            }
            if (previous) |before| before.next = current.next else entry.recv_head = current.next;
            if (entry.recv_tail == current) entry.recv_tail = previous;
            current.next = null;
            return;
        }
    }
};

const FileEntry = struct {
    open: bool = false,
    bytes: []u8 = &.{},
    len: u32 = 0,
    /// How much later than otherwise each write completes (`stallWrites`).
    stall_ns: u64 = 0,
    /// A test's fault for the next write (`failNextWrite`).
    fault: ?Errno = null,
    /// The odds a write moves fewer bytes than it asked (`shortWrites`).
    short_ppm: u32 = 0,
};

options: Options,
prng: Prng,
now_ns: u64,
events: heap_module.Heap(Event),
event_pool: []Event,
event_slots: []*Event,
event_free: u32,
event_sequence: u64,
deferred_head: ?*OpState,
deferred_tail: ?*OpState,
/// The network's datagrams in flight (`datagram_delay_ns_max`): as many as
/// every socket's receive queue holds together. One sent when all are in
/// flight is lost, as on a congested network.
flights: heap_module.Heap(Flight),
flight_pool: []Flight,
flight_slots: []*Flight,
flight_free: u32,
flight_sequence: u64,
/// Unix socket paths whose file still exists: bound by a listener, open or
/// closed, and not yet removed by the caller (`testUnlink`).
/// Copies, so the caller's bytes need not outlive the call. Sized four
/// paths per listener: a harness that leaves more stale files than that
/// behind without removing them gets `SystemResources`.
unix_paths: [][unix_path_bytes_max]u8,
unix_path_lens: []u8,
unix_paths_len: u32,
streams: []Stream,
listeners: []ListenerEntry,
udp: []UdpEntry,
files: []FileEntry,
notifiers: []?*NotifierState,
buffer_slab: []u8,
buffer_bytes: u32,
buffer_free: []u16,
buffer_free_len: u16,
port_next: u16,
memory: []u8,
/// The errno behind the last synchronous call that failed (`lastErrno`).
sync_errno: u16,
/// Faults a test aimed at the next dial to a destination (`failNextDial`),
/// consumed by the first dial that matches, in the order injected.
dial_faults: [aimed_faults_max]DialFault,
dial_faults_len: u8,
/// Faults a test aimed at the next option calls (`failNextSetOption`), in order.
set_option_faults: [aimed_faults_max]Errno,
set_option_faults_len: u8,
/// Destinations a test black-holed (`blackHole`): every dial to one hangs.
black_holes: [aimed_faults_max]Destination,
black_holes_len: u8,
/// Dials that wait on nothing (black-holed, or behind a full backlog),
/// linked through `OpState.next`, so a strand can find them.
hung_head: ?*OpState,
/// The kinds `strandNext` waits for, and the kind it took once it has.
strand_next: std.EnumSet(StrandKind),
stranded_next: ?StrandKind,
/// A test aimed the next reap at kernel pressure (`failNextReap`).
reap_fault: bool,

pub fn init(simulator: *Simulator, allocator: std.mem.Allocator, config: contract.Config(Options)) InitError!void {
    const options = config.backend;
    assert(options.sockets_max >= 2);
    assert(options.socket_buffer_bytes >= 1);
    // A datagram held longer than this is a lost one: model it as a drop.
    assert(options.faults.datagram_delay_ns_max <= std.time.ns_per_hour);
    // A pressure fault is a failure: never a cancel, which only a cancel makes.
    assert(options.faults.pressure_errno != .canceled);
    const entries = config.completion_entries;
    simulator.* = .{
        .options = options,
        .prng = Prng.init(options.seed),
        .now_ns = std.time.ns_per_s,
        .events = undefined,
        .event_pool = try allocator.alloc(Event, entries),
        .event_slots = undefined,
        .event_free = 0,
        .event_sequence = 0,
        .deferred_head = null,
        .deferred_tail = null,
        .flights = undefined,
        .flight_pool = &.{},
        .flight_slots = &.{},
        .flight_free = 0,
        .flight_sequence = 0,
        .unix_paths = &.{},
        .unix_path_lens = &.{},
        .unix_paths_len = 0,
        .streams = undefined,
        .listeners = undefined,
        .udp = undefined,
        .files = undefined,
        .notifiers = undefined,
        .buffer_slab = undefined,
        .buffer_bytes = config.buffer_bytes,
        .buffer_free = undefined,
        .buffer_free_len = config.buffer_count,
        .port_next = ephemeral_port_first,
        .memory = undefined,
        .sync_errno = 0,
        .dial_faults = undefined,
        .dial_faults_len = 0,
        .set_option_faults = undefined,
        .set_option_faults_len = 0,
        .black_holes = undefined,
        .black_holes_len = 0,
        .hung_head = null,
        .strand_next = .empty,
        .stranded_next = null,
        .reap_fault = false,
    };
    errdefer allocator.free(simulator.event_pool);
    simulator.event_slots = try allocator.alloc(*Event, entries);
    errdefer allocator.free(simulator.event_slots);
    simulator.events = heap_module.Heap(Event).init(simulator.event_slots);
    for (simulator.event_pool, 0..) |*event, index| event.* = .{ .next_free = @intCast(index + 1) };
    try simulator.initTables(allocator, config);
}

/// The byte region every buffer is carved from, allocated without the fill
/// a safe build's `Allocator.alloc` writes over all of it (0xaa), and freed
/// without the one `free` writes. At the sizes zoxy's sweep asks for that
/// is about 20 MiB an init, two inits a seed, and it was the largest part
/// of what a seed cost (28% of a ReleaseSafe sweep, by perf). Every byte
/// is written before it is read: inboxes, slabs, files and buffers are
/// read only up to the length written. What this trades away is the fill's
/// deterministic catch of a read past that length; such a read now sees
/// recycled bytes, which usually differ between a seed's two runs and fail
/// the replay check, but need not.
fn allocUnfilled(allocator: std.mem.Allocator, len: usize) error{OutOfMemory}![]u8 {
    // The vtable takes no empty allocation; `alloc` answers one itself.
    if (len == 0) return &.{};
    const bytes = allocator.rawAlloc(len, .@"1", @returnAddress()) orelse return error.OutOfMemory;
    const memory = bytes[0..len];
    assert(memory.len == len);
    return memory;
}

fn freeUnfilled(allocator: std.mem.Allocator, memory: []u8) void {
    if (memory.len == 0) return;
    assert(memory.len >= 1);
    allocator.rawFree(memory, .@"1", @returnAddress());
}

fn initTables(simulator: *Simulator, allocator: std.mem.Allocator, config: contract.Config(Options)) InitError!void {
    assert(config.backend.listeners_max >= 1 or config.backend.sockets_max >= 2);
    const options = config.backend;
    const stream_bytes = @as(usize, options.sockets_max) * options.socket_buffer_bytes;
    const udp_bytes = @as(usize, options.udp_sockets_max) * options.datagrams_max * options.datagram_bytes_max;
    const file_bytes = @as(usize, options.files_max) * options.file_bytes_max;
    const group_bytes = @as(usize, config.buffer_count) * config.buffer_bytes;
    // The network holds as many datagrams as the receive queues: `udp_bytes` again.
    simulator.memory = try allocUnfilled(allocator, stream_bytes + 2 * udp_bytes + file_bytes + group_bytes);
    errdefer freeUnfilled(allocator, simulator.memory);
    var rest = simulator.memory;

    // Each table is freed if a later allocation fails, so a failed init
    // leaves nothing behind: `deinit` needs a whole simulator.
    const flights_max = @as(usize, options.udp_sockets_max) * options.datagrams_max;
    simulator.flight_pool = try allocator.alloc(Flight, flights_max);
    errdefer allocator.free(simulator.flight_pool);
    simulator.flight_slots = try allocator.alloc(*Flight, flights_max);
    errdefer allocator.free(simulator.flight_slots);
    simulator.flights = heap_module.Heap(Flight).init(simulator.flight_slots);
    for (simulator.flight_pool, 0..) |*flight, index| {
        flight.* = .{ .bytes = take(&rest, options.datagram_bytes_max), .next_free = @intCast(index + 1) };
    }

    simulator.streams = try allocator.alloc(Stream, options.sockets_max);
    errdefer allocator.free(simulator.streams);
    for (simulator.streams) |*stream| {
        stream.* = .{ .inbox = take(&rest, options.socket_buffer_bytes) };
    }
    simulator.listeners = try allocator.alloc(ListenerEntry, options.listeners_max);
    errdefer allocator.free(simulator.listeners);
    for (simulator.listeners) |*listener| listener.* = .{};
    simulator.unix_paths = try allocator.alloc([unix_path_bytes_max]u8, @as(usize, options.listeners_max) * 4);
    errdefer allocator.free(simulator.unix_paths);
    simulator.unix_path_lens = try allocator.alloc(u8, @as(usize, options.listeners_max) * 4);
    errdefer allocator.free(simulator.unix_path_lens);
    simulator.udp = try allocator.alloc(UdpEntry, options.udp_sockets_max);
    errdefer allocator.free(simulator.udp);
    try initUdpEntries(simulator.udp, allocator, &rest, options.datagrams_max, options.datagram_bytes_max);
    errdefer freeUdpEntries(simulator.udp, allocator);
    simulator.files = try allocator.alloc(FileEntry, options.files_max);
    errdefer allocator.free(simulator.files);
    for (simulator.files) |*file| file.* = .{ .bytes = take(&rest, options.file_bytes_max) };
    simulator.notifiers = try allocator.alloc(?*NotifierState, options.notifiers_max);
    errdefer allocator.free(simulator.notifiers);
    @memset(simulator.notifiers, null);
    simulator.buffer_slab = take(&rest, group_bytes);
    assert(rest.len == 0);
    simulator.buffer_free = try allocator.alloc(u16, config.buffer_count);
    // Popped from the end, so ids come out lowest first.
    for (simulator.buffer_free, 0..) |*slot, index| slot.* = @intCast(config.buffer_count - 1 - index);
}

/// Each datagram socket's queue: its slab from `rest`, and the lengths and
/// senders beside it. An entry that cannot get both returns what it got,
/// and so do the entries before it.
fn initUdpEntries(
    entries: []UdpEntry,
    allocator: std.mem.Allocator,
    rest: *[]u8,
    datagrams_max: u16,
    datagram_bytes_max: u16,
) error{OutOfMemory}!void {
    const slab_bytes = @as(usize, datagrams_max) * datagram_bytes_max;
    const rest_before = rest.len;
    assert(rest_before >= entries.len * slab_bytes);
    for (entries, 0..) |*entry, index| {
        errdefer freeUdpEntries(entries[0..index], allocator);
        const lengths = try allocator.alloc(u16, datagrams_max);
        errdefer allocator.free(lengths);
        const senders = try allocator.alloc(types.IpAddress, datagrams_max);
        entry.* = .{ .slab = take(rest, slab_bytes), .lengths = lengths, .senders = senders };
    }
    assert(rest_before - rest.len == entries.len * slab_bytes);
}

fn freeUdpEntries(entries: []UdpEntry, allocator: std.mem.Allocator) void {
    for (entries) |*entry| {
        assert(entry.lengths.len == entry.senders.len);
        allocator.free(entry.lengths);
        allocator.free(entry.senders);
    }
}

fn take(rest: *[]u8, bytes: usize) []u8 {
    assert(bytes <= rest.len);
    const slice = rest.*[0..bytes];
    rest.* = rest.*[bytes..];
    return slice;
}

pub fn deinit(simulator: *Simulator, allocator: std.mem.Allocator) void {
    assert(simulator.event_pool.len == simulator.event_slots.len);
    assert(simulator.deferred_head == null);
    assert(simulator.hung_head == null);
    allocator.free(simulator.buffer_free);
    allocator.free(simulator.notifiers);
    allocator.free(simulator.files);
    freeUdpEntries(simulator.udp, allocator);
    allocator.free(simulator.udp);
    allocator.free(simulator.unix_path_lens);
    allocator.free(simulator.unix_paths);
    allocator.free(simulator.listeners);
    allocator.free(simulator.streams);
    allocator.free(simulator.flight_slots);
    allocator.free(simulator.flight_pool);
    freeUnfilled(allocator, simulator.memory);
    allocator.free(simulator.event_slots);
    allocator.free(simulator.event_pool);
    simulator.* = undefined;
}

pub fn nowNs(simulator: *Simulator) u64 {
    assert(simulator.events.count <= simulator.events.capacity());
    assert(simulator.now_ns >= std.time.ns_per_s);
    return simulator.now_ns;
}

/// Time passing outside the loop: a caller that pauses before `run`, or
/// between the ticks it drives. Whatever comes due meanwhile is collected
/// by the next reap.
pub fn elapse(simulator: *Simulator, ns: u64) void {
    assert(ns <= std.time.ns_per_hour);
    assert(simulator.now_ns <= std.math.maxInt(u64) - ns);
    simulator.now_ns += ns;
}

pub fn errorClass(errno: u16) types.ErrorClass {
    assert(errno != 0);
    assert(errno < 4096);
    const code = std.enums.fromInt(Errno, errno) orelse return .other;
    return switch (code) {
        .canceled => .canceled,
        .reset => .reset,
        .broken_pipe => .broken_pipe,
        .refused => .refused,
        .no_buffers => .no_buffers,
        .out_of_memory => .out_of_memory,
        .not_found => .other,
        .fd_limit => .fd_limit,
        .unreachable_host => .unreachable_host,
        .io => .io,
        .no_space => .other,
        .address_in_use => .address_in_use,
        .name_too_long => .other,
        .address_unavailable => .address_unavailable,
        .invalid => .invalid,
    };
}

pub fn finishConnect(simulator: *Simulator, state: *OpState, result: i32) i32 {
    assert(result > -4096);
    _ = simulator;
    assert(state.status == .idle);
    return result;
}

pub fn datagramPeer(state: *const DatagramState) types.IpAddress {
    return state.peer;
}

// --- Submission and completion ---------------------------------------------

pub fn submit(simulator: *Simulator, user_data: u64, state: *OpState, operation: *const types.Operation) void {
    assert(user_data != types.cancel_user_data);
    assert(state.status == .idle);
    state.* = .{ .user_data = user_data, .operation = operation.*, .status = .pending };
    if (simulator.takeStrandNext(StrandKind.of(operation.*))) {
        // The backend took it and will never deliver it: nothing is
        // attached, but it counts against its socket as an armed op does.
        simulator.countArmed(state);
        state.status = .stranded;
        simulator.markStranded(state);
        return;
    }
    switch (operation.*) {
        .none => unreachable,
        .accept => |args| simulator.submitAccept(state, args.listener),
        .connect => |args| simulator.submitConnect(state, args.address),
        .recv, .recv_select => simulator.submitStream(state, streamSocketOf(operation), .recv),
        .send => |args| simulator.submitStream(state, args.socket, .send),
        .recv_from => |args| simulator.submitRecvFrom(state, args.socket),
        .send_to => |args| {
            // Counted at submit, so a cancel before the send runs balances.
            simulator.udp[udpIndex(args.socket)].armed += 1;
            simulator.defer_(state);
        },
        .write => simulator.defer_(state),
        .wait => |args| simulator.submitWait(state, @ptrCast(@alignCast(args.notifier))),
    }
}

fn defer_(simulator: *Simulator, state: *OpState) void {
    assert(state.status == .pending);
    assert(state.next == null);
    if (simulator.deferred_tail) |tail| {
        tail.next = state;
    } else {
        simulator.deferred_head = state;
    }
    simulator.deferred_tail = state;
}

/// Perform the writes and datagram sends deferred since the last reap.
fn runDeferred(simulator: *Simulator) void {
    assert(simulator.events.count <= simulator.events.capacity());
    assert((simulator.deferred_head == null) == (simulator.deferred_tail == null));
    var node = simulator.deferred_head;
    simulator.deferred_head = null;
    simulator.deferred_tail = null;
    // Bounded by the ops armed at once: each is deferred at most once.
    while (node) |state| { // lint:unbounded-ok — walks at most ops_max deferred ops.
        node = state.next;
        state.next = null;
        // Cancelled while deferred: already completed by the cancel.
        if (state.status != .pending) continue;
        switch (state.operation) {
            .send_to => simulator.submitSendTo(state),
            .write => |args| simulator.submitWrite(state, args.file, args.bytes),
            else => unreachable,
        }
    }
}

pub fn cancel(simulator: *Simulator, target_user_data: u64, state: *OpState) void {
    assert(target_user_data != types.cancel_user_data);
    assert(state.user_data == target_user_data);
    // A stranded cancel never lands, and never reaches its target either.
    if (simulator.takeStrandNext(.cancel)) return;
    var cancel_result: i32 = -errnoValue(.not_found);
    if (state.status == .pending) {
        simulator.detach(state);
        simulator.complete(state, -errnoValue(.canceled), 0);
        cancel_result = 0;
    }
    simulator.schedule(null, types.cancel_user_data, cancel_result, 0, 0);
}

/// Hand back the completions due by `wait_ns` from now — advancing the
/// virtual clock to the next event when nothing is due — or report a
/// deadlock when nothing could ever be due.
pub fn reap(simulator: *Simulator, completions: []types.Completion, wait_ns: ?u64) contract.ReapError!u32 {
    assert(simulator.events.count <= simulator.events.capacity());
    assert(completions.len >= 1);
    if (simulator.reap_fault) {
        // Before anything moves: no time passes and nothing is collected.
        simulator.reap_fault = false;
        return error.SystemResources;
    }
    if (simulator.options.faults.tick_ns_max != 0) {
        simulator.now_ns += simulator.prng.below(simulator.options.faults.tick_ns_max + 1);
    }
    simulator.deliverNotifications();
    simulator.runDeferred();
    simulator.landFlights();
    const next = simulator.nextDue();
    if (next == null or next.? > simulator.now_ns) {
        if (wait_ns) |wait| {
            const deadline = simulator.now_ns + wait;
            simulator.now_ns = if (next) |at| @min(at, deadline) else deadline;
        } else {
            simulator.now_ns = next orelse return error.Deadlock;
        }
        simulator.landFlights();
    }
    return simulator.collect(completions);
}

/// The earliest a completion or an arriving datagram is due.
fn nextDue(simulator: *const Simulator) ?u64 {
    assert(simulator.events.count <= simulator.events.capacity());
    assert(simulator.flights.count <= simulator.flights.capacity());
    const event: ?u64 = if (simulator.events.peek()) |due| due.key_ns else null;
    const flight: ?u64 = if (simulator.flights.peek()) |due| due.key_ns else null;
    if (event == null) return flight;
    if (flight == null) return event;
    return @min(event.?, flight.?);
}

fn collect(simulator: *Simulator, completions: []types.Completion) u32 {
    assert(completions.len >= 1);
    var count: u32 = 0;
    while (count < completions.len) : (count += 1) {
        const event = simulator.events.peek() orelse break;
        if (event.key_ns > simulator.now_ns) break;
        _ = simulator.events.pop();
        if (event.op) |state| {
            assert(state.status == .scheduled);
            simulator.release(state);
            state.status = .idle;
        }
        completions[count] = .{ .user_data = event.user_data, .result = event.result, .flags = event.flags };
        simulator.freeEvent(event);
    }
    return count;
}

/// An op leaving the simulator: its socket no longer counts it as armed.
fn release(simulator: *Simulator, state: *OpState) void {
    assert(state.status == .scheduled);
    simulator.unarm(state);
}

/// Its socket no longer counts the op: delivered, or stranded for good.
fn unarm(simulator: *Simulator, state: *OpState) void {
    assert(state.status == .scheduled or state.status == .pending);
    switch (state.operation) {
        .recv, .recv_select, .send => {
            const stream = &simulator.streams[streamIndex(streamSocketOf(&state.operation))];
            assert(stream.armed >= 1);
            stream.armed -= 1;
        },
        .recv_from => |args| simulator.udpRelease(args.socket),
        .send_to => |args| simulator.udpRelease(args.socket),
        else => {},
    }
}

fn udpRelease(simulator: *Simulator, socket: types.UdpSocket) void {
    assert(udpIndex(socket) < simulator.udp.len);
    const entry = &simulator.udp[udpIndex(socket)];
    assert(entry.armed >= 1);
    entry.armed -= 1;
}

/// Decide an op's result now and queue it for delivery after a delay.
fn complete(simulator: *Simulator, state: *OpState, result: i32, flags: u32) void {
    simulator.completeAfter(state, result, flags, 0);
}

/// `complete`, with the delivery a further `after_ns` away: a slow device.
fn completeAfter(simulator: *Simulator, state: *OpState, result: i32, flags: u32, after_ns: u64) void {
    assert(result > -4096);
    assert(state.status == .pending);
    state.status = .scheduled;
    simulator.schedule(state, state.user_data, result, flags, after_ns);
}

fn schedule(simulator: *Simulator, state: ?*OpState, user_data: u64, result: i32, flags: u32, after_ns: u64) void {
    assert(simulator.event_free < simulator.event_pool.len);
    assert(after_ns <= stall_ns_max);
    const event = &simulator.event_pool[simulator.event_free];
    simulator.event_free = event.next_free;
    const delay = if (simulator.options.faults.delay_ns_max == 0) 0 else simulator.prng.below(simulator.options.faults.delay_ns_max + 1);
    event.* = .{
        .key_ns = simulator.now_ns + after_ns + delay,
        .sequence = simulator.event_sequence,
        .user_data = user_data,
        .result = result,
        .flags = flags,
        .op = state,
    };
    simulator.event_sequence +%= 1;
    simulator.events.insert(event);
}

fn freeEvent(simulator: *Simulator, event: *Event) void {
    assert(event.heap_index == heap_module.index_none);
    assert(simulator.event_free <= simulator.event_pool.len);
    const index: u32 = @intCast(event - simulator.event_pool.ptr);
    event.* = .{ .next_free = simulator.event_free };
    simulator.event_free = index;
}

/// Remove a pending op from whatever it waits on.
fn detach(simulator: *Simulator, state: *OpState) void {
    assert(state.user_data != types.cancel_user_data);
    assert(state.status == .pending);
    switch (state.operation) {
        .accept => |args| {
            const listener = &simulator.listeners[listenerIndex(args.listener)];
            if (listener.accept_op == state) listener.accept_op = null;
        },
        .recv, .recv_select => {
            const stream = &simulator.streams[streamIndex(streamSocketOf(&state.operation))];
            if (stream.recv_op == state) stream.recv_op = null;
        },
        .send => |args| {
            const stream = &simulator.streams[streamIndex(args.socket)];
            if (stream.send_op == state) stream.send_op = null;
        },
        .recv_from => |args| simulator.udp[udpIndex(args.socket)].unlinkReceive(state),
        .wait => |args| {
            const notifier: *NotifierState = @ptrCast(@alignCast(args.notifier));
            if (notifier.waiter == state) notifier.waiter = null;
        },
        .connect => simulator.unhang(state),
        // A deferred op is skipped by `runDeferred` once it is no longer pending.
        .send_to, .write => {},
        .none => unreachable,
    }
}

fn chance(simulator: *Simulator, ppm: u32) bool {
    assert(ppm <= 1_000_000);
    if (ppm == 0) return false;
    return simulator.prng.below(1_000_000) < ppm;
}

fn errnoValue(code: Errno) i32 {
    assert(@backingInt(code) >= 1);
    return @backingInt(code);
}

// --- Streams ----------------------------------------------------------------

fn submitConnect(simulator: *Simulator, state: *OpState, address: *const types.Address) void {
    assert(state.status == .pending);
    assert(simulator.streams.len >= 2);
    const faults = simulator.options.faults;
    // A test's aim first, and no draw for it: a black hole, then a fault.
    if (simulator.blackHoled(address)) return simulator.hang(state);
    if (simulator.takeDialFault(address)) |code| return simulator.complete(state, -errnoValue(code), 0);
    const listener = simulator.routeListener(address) orelse {
        return simulator.complete(state, -errnoValue(.refused), 0);
    };
    if (simulator.chance(faults.refuse_ppm)) return simulator.complete(state, -errnoValue(.refused), 0);
    if (simulator.chance(faults.unreachable_ppm)) return simulator.complete(state, -errnoValue(.unreachable_host), 0);
    if (simulator.chance(faults.dial_pressure_ppm)) return simulator.complete(state, -errnoValue(faults.pressure_errno), 0);
    // A full backlog drops the handshake, as a kernel drops the SYN.
    if (simulator.chance(faults.black_hole_ppm) or listener.backlog_len == listener.backlog_max) return simulator.hang(state);
    const client = simulator.allocStream() orelse return simulator.complete(state, -errnoValue(.out_of_memory), 0);
    const server = simulator.allocStream() orelse {
        simulator.streams[client].open = false;
        return simulator.complete(state, -errnoValue(.out_of_memory), 0);
    };
    const client_address = dialerAddress(address, simulator.ephemeral().getPort());
    // An accepted socket's local address is where the client dialed — not
    // the listener's, which may be the unspecified address.
    const server_address = switch (address.*) {
        .ip => |ip| ip,
        .unix => unspecified,
    };
    simulator.streams[client].peer = server;
    simulator.streams[client].local = client_address;
    simulator.streams[client].remote = server_address;
    simulator.streams[server].peer = client;
    simulator.streams[server].local = server_address;
    simulator.streams[server].remote = client_address;
    listener.backlog[listener.backlog_len] = server;
    listener.backlog_len += 1;
    simulator.complete(state, client, 0);
    simulator.pumpListener(listener);
}

fn submitAccept(simulator: *Simulator, state: *OpState, handle: types.Listener) void {
    const listener = &simulator.listeners[listenerIndex(handle)];
    assert(listener.open);
    assert(listener.accept_op == null);
    listener.accept_op = state;
    simulator.pumpListener(listener);
}

fn pumpListener(simulator: *Simulator, listener: *ListenerEntry) void {
    assert(listener.open);
    assert(listener.backlog_len <= listener.backlog_max);
    const state = listener.accept_op orelse return;
    if (listener.backlog_len == 0) return;
    if (listener.accept_fault) |code| {
        // As under the fd limit, the connection stays queued.
        listener.accept_fault = null;
        listener.accept_op = null;
        return simulator.complete(state, -errnoValue(code), 0);
    }
    if (simulator.chance(simulator.options.faults.fd_limit_ppm)) {
        // The connection stays queued, as in the kernel's backlog.
        listener.accept_op = null;
        return simulator.complete(state, -errnoValue(.fd_limit), 0);
    }
    const server = listener.backlog[0];
    std.mem.copyForwards(u16, listener.backlog[0 .. listener.backlog_len - 1], listener.backlog[1..listener.backlog_len]);
    listener.backlog_len -= 1;
    listener.accept_op = null;
    simulator.complete(state, server, 0);
}

const Direction = enum { recv, send };

fn submitStream(simulator: *Simulator, state: *OpState, socket: types.Socket, direction: Direction) void {
    const index = streamIndex(socket);
    const stream = &simulator.streams[index];
    assert(stream.open);
    stream.armed += 1;
    switch (direction) {
        .recv => {
            assert(stream.recv_op == null);
            stream.recv_op = state;
        },
        .send => {
            assert(stream.send_op == null);
            stream.send_op = state;
        },
    }
    simulator.pumpStream(index);
}

/// Satisfy whatever a stream's pending ops wait for, and its peer's.
fn pumpStream(simulator: *Simulator, index: u16) void {
    assert(index < simulator.streams.len);
    assert(simulator.streams[index].open);
    simulator.pumpRecv(index);
    simulator.pumpSend(index);
    const peer = simulator.streams[index].peer;
    if (peer != index_none) {
        simulator.pumpRecv(peer);
        simulator.pumpSend(peer);
    }
}

fn pumpRecv(simulator: *Simulator, index: u16) void {
    assert(simulator.streams[index].open);
    assert(index < simulator.streams.len);
    const stream = &simulator.streams[index];
    const state = stream.recv_op orelse return;
    if (stream.reset) return simulator.finishRecv(stream, state, -errnoValue(.reset), 0);
    if (stream.fault) |code| {
        stream.fault = null;
        return simulator.finishRecv(stream, state, -errnoValue(code), 0);
    }
    if (stream.inbox_len == 0) {
        if (stream.peer_write_closed or stream.read_shut) simulator.finishRecv(stream, state, 0, 0);
        return;
    }
    if (simulator.chance(simulator.options.faults.reset_ppm)) {
        simulator.resetConnection(index);
        return;
    }
    if (simulator.chance(simulator.options.faults.pressure_ppm)) {
        return simulator.finishRecv(stream, state, -errnoValue(simulator.options.faults.pressure_errno), 0);
    }
    var flags: u32 = 0;
    const target: []u8 = switch (state.operation) {
        .recv => |args| args.buffer,
        .recv_select => select: {
            if (simulator.buffer_free_len == 0) return simulator.finishRecv(stream, state, -errnoValue(.no_buffers), 0);
            simulator.buffer_free_len -= 1;
            const id = simulator.buffer_free[simulator.buffer_free_len];
            flags = types.Completion.flag_buffer | (@as(u32, id) << types.Completion.buffer_shift);
            break :select simulator.bufferSlice(id);
        },
        else => unreachable,
    };
    const moved = simulator.transferLength(@min(stream.inbox_len, target.len));
    drainInbox(stream, target[0..moved]);
    simulator.finishRecv(stream, state, @intCast(moved), flags);
    // Room freed in this socket's receive buffer: the peer's send may fit.
    if (stream.peer != index_none) simulator.pumpSend(stream.peer);
}

fn finishRecv(simulator: *Simulator, stream: *Stream, state: *OpState, result: i32, flags: u32) void {
    assert(stream.recv_op == state);
    assert(stream.armed >= 1);
    stream.recv_op = null;
    simulator.complete(state, result, flags);
}

fn pumpSend(simulator: *Simulator, index: u16) void {
    assert(simulator.streams[index].open);
    assert(index < simulator.streams.len);
    const stream = &simulator.streams[index];
    const state = stream.send_op orelse return;
    if (stream.reset) return simulator.finishSend(stream, state, -errnoValue(.reset));
    if (stream.fault) |code| {
        stream.fault = null;
        return simulator.finishSend(stream, state, -errnoValue(code));
    }
    if (stream.write_shut) return simulator.finishSend(stream, state, -errnoValue(.broken_pipe));
    if (stream.peer == index_none) return simulator.finishSend(stream, state, -errnoValue(.broken_pipe));
    const peer = &simulator.streams[stream.peer];
    if (peer.read_shut) return simulator.finishSend(stream, state, -errnoValue(.reset));
    const free = @as(u32, @intCast(peer.inbox.len)) - peer.inbox_len;
    if (free == 0) return;
    if (simulator.chance(simulator.options.faults.reset_ppm)) {
        simulator.resetConnection(index);
        return;
    }
    if (simulator.chance(simulator.options.faults.pressure_ppm)) {
        return simulator.finishSend(stream, state, -errnoValue(simulator.options.faults.pressure_errno));
    }
    const bytes = state.operation.send.bytes;
    const moved = simulator.transferLength(@min(free, bytes.len));
    fillInbox(peer, bytes[0..moved]);
    simulator.finishSend(stream, state, @intCast(moved));
    simulator.pumpRecv(stream.peer);
}

fn finishSend(simulator: *Simulator, stream: *Stream, state: *OpState, result: i32) void {
    assert(stream.send_op == state);
    assert(stream.armed >= 1);
    stream.send_op = null;
    simulator.complete(state, result, 0);
}

/// How many of `available` bytes one transfer moves: all of them, or under
/// the partial fault a uniform draw from [1, available).
fn transferLength(simulator: *Simulator, available: usize) usize {
    return simulator.shortLength(available, simulator.options.faults.partial_ppm);
}

/// All of `available`, or under `ppm` odds a uniform draw from [1, it).
fn shortLength(simulator: *Simulator, available: usize, ppm: u32) usize {
    assert(ppm <= 1_000_000);
    assert(available >= 1);
    if (available == 1 or !simulator.chance(ppm)) return available;
    return 1 + simulator.prng.below(available - 1);
}

fn drainInbox(stream: *Stream, target: []u8) void {
    assert(stream.inbox.len >= 1);
    assert(target.len <= stream.inbox_len);
    for (target) |*byte| {
        byte.* = stream.inbox[stream.inbox_head];
        stream.inbox_head = @intCast((stream.inbox_head + 1) % stream.inbox.len);
    }
    stream.inbox_len -= @intCast(target.len);
}

fn fillInbox(stream: *Stream, source: []const u8) void {
    assert(stream.inbox.len >= 1);
    assert(stream.inbox_len + source.len <= stream.inbox.len);
    var tail = (stream.inbox_head + stream.inbox_len) % stream.inbox.len;
    for (source) |byte| {
        stream.inbox[tail] = byte;
        tail = (tail + 1) % stream.inbox.len;
    }
    stream.inbox_len += @intCast(source.len);
}

fn resetConnection(simulator: *Simulator, index: u16) void {
    assert(index < simulator.streams.len);
    assert(simulator.streams[index].open);
    const peer = simulator.streams[index].peer;
    simulator.resetOne(index);
    if (peer != index_none) simulator.resetOne(peer);
}

fn resetOne(simulator: *Simulator, index: u16) void {
    assert(index < simulator.streams.len);
    assert(simulator.streams[index].open);
    const stream = &simulator.streams[index];
    stream.reset = true;
    stream.inbox_len = 0;
    if (stream.recv_op) |state| simulator.finishRecv(stream, state, -errnoValue(.reset), 0);
    if (stream.send_op) |state| simulator.finishSend(stream, state, -errnoValue(.reset));
}

fn allocStream(simulator: *Simulator) ?u16 {
    assert(simulator.streams.len <= index_none);
    assert(simulator.streams.len >= 2);
    for (simulator.streams, 0..) |*stream, index| {
        if (stream.open) continue;
        const inbox = stream.inbox;
        stream.* = .{ .open = true, .inbox = inbox };
        return @intCast(index);
    }
    return null;
}

/// The next ephemeral port, as an IPv4 address whose port is all its
/// callers read: a dialer's address is `dialerAddress`'s to choose.
fn ephemeral(simulator: *Simulator) types.IpAddress {
    assert(simulator.port_next >= ephemeral_port_first);
    const port = simulator.port_next;
    simulator.port_next +%= 1;
    if (simulator.port_next < ephemeral_port_first) simulator.port_next = ephemeral_port_first;
    return .{ .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = port } };
}

/// Where a dial comes from: the loopback address of the family it dials,
/// as the kernel picks a source for a loopback destination, on an
/// ephemeral port. A unix dial has no address of its own; it keeps the
/// IPv4 one, which nothing reads.
fn dialerAddress(address: *const types.Address, port: u16) types.IpAddress {
    assert(port >= ephemeral_port_first);
    const ip6 = address.* == .ip and address.ip == .ip6;
    if (!ip6) return .{ .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = port } };
    var loopback6: [16]u8 = @splat(0);
    loopback6[15] = 1;
    return .{ .ip6 = .{ .bytes = loopback6, .port = port } };
}

fn findListener(simulator: *Simulator, address: *const types.Address) ?*ListenerEntry {
    assert(simulator.listeners.len == simulator.options.listeners_max);
    assert(address.* == .ip or address.unix.len >= 1);
    for (simulator.listeners) |*listener| {
        if (!listener.open) continue;
        if (addressEql(&listener.address, address)) return listener;
    }
    return null;
}

/// The listener a dial reaches: one bound to exactly its address, or else
/// one bound to the unspecified address on its port (`wildcardCovers`).
fn routeListener(simulator: *Simulator, address: *const types.Address) ?*ListenerEntry {
    if (simulator.findListener(address)) |exact| return exact;
    if (address.* != .ip) return null;
    const port = address.ip.getPort();
    assert(port != 0);
    for (simulator.listeners) |*listener| {
        if (!listener.open or listener.address != .ip) continue;
        const bound = listener.address.ip;
        if (bound.getPort() != port) continue;
        if (wildcardCovers(&bound, &address.ip)) return listener;
    }
    return null;
}

/// Whether a socket bound to `bound` answers to `to`'s host as the
/// unspecified address: `0.0.0.0` for IPv4, `::` for both families, as a
/// dual-stack kernel routes them. Ports are the caller's to compare.
fn wildcardCovers(bound: *const types.IpAddress, to: *const types.IpAddress) bool {
    return switch (bound.*) {
        .ip4 => |ip4| to.* == .ip4 and std.mem.allEqual(u8, &ip4.bytes, 0),
        .ip6 => |ip6| std.mem.allEqual(u8, &ip6.bytes, 0),
    };
}

fn addressEql(a: *const types.Address, b: *const types.Address) bool {
    return switch (a.*) {
        .ip => |lhs| switch (b.*) {
            .ip => |rhs| lhs.eql(&rhs),
            .unix => false,
        },
        .unix => |lhs| switch (b.*) {
            .ip => false,
            .unix => |rhs| std.mem.eql(u8, lhs, rhs),
        },
    };
}

fn streamSocketOf(operation: *const types.Operation) types.Socket {
    assert(@as(types.Kind, operation.*) == .recv or @as(types.Kind, operation.*) == .recv_select or @as(types.Kind, operation.*) == .send);
    return switch (operation.*) {
        .recv => |args| args.socket,
        .recv_select => |args| args.socket,
        .send => |args| args.socket,
        else => unreachable,
    };
}

fn streamIndex(socket: types.Socket) u16 {
    assert(@backingInt(socket) >= 0);
    return @intCast(@backingInt(socket));
}

fn listenerIndex(listener: types.Listener) u16 {
    assert(@backingInt(listener) >= 0);
    return @intCast(@backingInt(listener));
}

fn udpIndex(socket: types.UdpSocket) u16 {
    assert(@backingInt(socket) >= 0);
    return @intCast(@backingInt(socket));
}

// --- Datagrams, files, notifiers -------------------------------------------

fn submitRecvFrom(simulator: *Simulator, state: *OpState, socket: types.UdpSocket) void {
    const entry = &simulator.udp[udpIndex(socket)];
    assert(entry.open);
    assert(state.next == null);
    entry.armed += 1;
    if (entry.recv_tail) |tail| {
        tail.next = state;
    } else {
        entry.recv_head = state;
    }
    entry.recv_tail = state;
    simulator.pumpUdp(entry);
}

fn pumpUdp(simulator: *Simulator, entry: *UdpEntry) void {
    assert(entry.open);
    assert(entry.len <= simulator.options.datagrams_max);
    // One datagram per waiting receive, oldest receive first.
    while (entry.len != 0) {
        const state = entry.recv_head orelse return;
        entry.unlinkReceive(state);
        simulator.deliverTo(entry, state);
    }
}

fn deliverTo(simulator: *Simulator, entry: *UdpEntry, state: *OpState) void {
    assert(entry.len >= 1);
    assert(state.status == .pending);
    const slot_bytes = simulator.options.datagram_bytes_max;
    const slot = entry.head;
    const length = entry.lengths[slot];
    const args = state.operation.recv_from;
    const moved = @min(length, args.buffer.len);
    const source = entry.slab[@as(usize, slot) * slot_bytes ..][0..moved];
    @memcpy(args.buffer[0..moved], source);
    const datagram: *DatagramState = @ptrCast(@alignCast(args.datagram));
    datagram.peer = entry.senders[slot];
    entry.head = (entry.head + 1) % simulator.options.datagrams_max;
    entry.len -= 1;
    simulator.complete(state, @intCast(moved), 0);
}

fn submitSendTo(simulator: *Simulator, state: *OpState) void {
    assert(state.status == .pending);
    const args = state.operation.send_to;
    const source = &simulator.udp[udpIndex(args.socket)];
    assert(source.open);
    if (args.segment_bytes != 0 and simulator.chance(simulator.options.faults.gso_refused_ppm)) {
        // Linux's two refusals (`udp_send_skb`): EIO when the device cannot
        // checksum a segment, EINVAL when the path's MTU cannot carry one.
        const refusal: Errno = if (simulator.prng.below(2) == 0) .io else .invalid;
        return simulator.complete(state, -errnoValue(refusal), 0);
    }
    if (simulator.chance(simulator.options.faults.rebind_ppm)) {
        // A NAT rebind: the same socket, a new port as peers see it.
        source.external.setPort(simulator.freeUdpPort());
        assert(!source.external.eql(&source.address));
    }
    const from = datagramSource(source, &args.peer);
    const segment: usize = if (args.segment_bytes == 0) args.bytes.len else args.segment_bytes;
    var offset: usize = 0;
    // One datagram for an empty send; otherwise one per segment.
    while (true) : (offset += segment) { // lint:unbounded-ok — `offset` grows by `segment` ≥ 1 to `bytes.len`.
        const end = @min(offset + segment, args.bytes.len);
        simulator.deliverDatagram(from, args.peer, args.bytes[offset..end]);
        if (end >= args.bytes.len) break;
    }
    simulator.complete(state, @intCast(args.bytes.len), 0);
}

/// The address a datagram from `source` carries: its external one, or, for
/// a socket bound to the unspecified address, the loopback address of the
/// destination's family at its external port — the source a kernel's route
/// picks for a loopback destination, as `dialerAddress` is for a dial. A
/// reply then comes from the address its request went to.
fn datagramSource(source: *const UdpEntry, to: *const types.IpAddress) types.IpAddress {
    assert(source.open);
    assert(source.external.getPort() != 0);
    if (!wildcardCovers(&source.external, to)) return source.external;
    const port = source.external.getPort();
    return switch (to.*) {
        .ip4 => .{ .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = port } },
        .ip6 => .{ .ip6 = .{ .bytes = .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 }, .port = port } },
    };
}

fn deliverDatagram(simulator: *Simulator, from: types.IpAddress, to: types.IpAddress, bytes: []const u8) void {
    assert(to.getPort() != 0);
    const faults = simulator.options.faults;
    if (simulator.chance(faults.drop_ppm)) return;
    if (bytes.len > simulator.options.datagram_bytes_max) return;
    // Decided once, before any copy: a duplicate is the same bytes the wire
    // carried, so both copies carry the same corruption, and the draws do
    // not depend on how full the receiver's queue is.
    var corruption: ?Corruption = null;
    if (bytes.len >= 1 and simulator.chance(faults.corrupt_ppm)) {
        corruption = .{
            .index = @intCast(simulator.prng.below(bytes.len)),
            // A non-zero XOR: the corrupt octet always differs.
            .mask = @intCast(1 + simulator.prng.below(255)),
        };
    }
    // Decided once too: both copies come from the same claimed source.
    var sender = from;
    if (simulator.chance(faults.zero_source_ppm)) sender.setPort(0);
    assert(sender.getPort() == 0 or sender.eql(&from));
    const copies: u8 = if (simulator.chance(faults.duplicate_ppm)) 2 else 1;
    assert(copies >= 1 and copies <= 2);
    // Each copy its own way across the network.
    for (0..copies) |_| {
        if (faults.datagram_delay_ns_max == 0) {
            simulator.landDatagram(sender, to, bytes, corruption);
        } else {
            const delay = simulator.prng.below(faults.datagram_delay_ns_max + 1);
            simulator.launchDatagram(sender, to, bytes, corruption, delay);
        }
    }
}

/// A datagram reaching its address: queued on the socket that answers to
/// it, or lost where none does, as the kernel drops it.
fn landDatagram(simulator: *Simulator, from: types.IpAddress, to: types.IpAddress, bytes: []const u8, corruption: ?Corruption) void {
    assert(to.getPort() != 0);
    assert(bytes.len <= simulator.options.datagram_bytes_max);
    const entry = simulator.routeDatagram(&to) orelse return;
    simulator.storeDatagram(entry, from, bytes, corruption);
    simulator.pumpUdp(entry);
}

/// The socket a datagram reaches, as a dial reaches a listener: one bound
/// or rebound to exactly its address, or else one bound to the
/// unspecified address (`wildcardCovers`) on either of its ports.
fn routeDatagram(simulator: *Simulator, to: *const types.IpAddress) ?*UdpEntry {
    assert(to.getPort() != 0);
    assert(simulator.udp.len == simulator.options.udp_sockets_max);
    for (simulator.udp) |*entry| {
        if (!entry.open) continue;
        if (entry.address.eql(to) or entry.external.eql(to)) return entry;
    }
    for (simulator.udp) |*entry| {
        if (!entry.open) continue;
        if (entry.address.getPort() != to.getPort() and entry.external.getPort() != to.getPort()) continue;
        if (wildcardCovers(&entry.address, to)) return entry;
    }
    return null;
}

/// A datagram onto the network, to land `delay_ns` from now: lost if the
/// network already holds all it can.
fn launchDatagram(
    simulator: *Simulator,
    from: types.IpAddress,
    to: types.IpAddress,
    bytes: []const u8,
    corruption: ?Corruption,
    delay_ns: u64,
) void {
    assert(bytes.len <= simulator.options.datagram_bytes_max);
    assert(simulator.flight_free <= simulator.flight_pool.len);
    if (simulator.flight_free == simulator.flight_pool.len) return;
    const flight = &simulator.flight_pool[simulator.flight_free];
    simulator.flight_free = flight.next_free;
    @memcpy(flight.bytes[0..bytes.len], bytes);
    flight.key_ns = simulator.now_ns + delay_ns;
    flight.sequence = simulator.flight_sequence;
    flight.from = from;
    flight.to = to;
    flight.len = @intCast(bytes.len);
    flight.corruption = corruption;
    simulator.flight_sequence +%= 1;
    simulator.flights.insert(flight);
}

/// Land every datagram due by now, earliest first. Landing only completes
/// receives, never sends, so nothing launches meanwhile.
fn landFlights(simulator: *Simulator) void {
    const in_flight = simulator.flights.count;
    var landed: u32 = 0;
    while (simulator.flights.peek()) |flight| : (landed += 1) {
        assert(landed < in_flight);
        if (flight.key_ns > simulator.now_ns) return;
        _ = simulator.flights.pop();
        simulator.landDatagram(flight.from, flight.to, flight.bytes[0..flight.len], flight.corruption);
        const index: u32 = @intCast(flight - simulator.flight_pool.ptr);
        flight.next_free = simulator.flight_free;
        simulator.flight_free = index;
    }
}

/// One changed octet of a datagram.
const Corruption = struct { index: u16, mask: u8 };

/// Queue one copy of a datagram, if there is room: a full queue drops it,
/// as a full socket buffer does.
fn storeDatagram(simulator: *Simulator, entry: *UdpEntry, from: types.IpAddress, bytes: []const u8, corruption: ?Corruption) void {
    assert(entry.open);
    assert(bytes.len <= simulator.options.datagram_bytes_max);
    if (entry.len == simulator.options.datagrams_max) return;
    const slot = (entry.head + entry.len) % simulator.options.datagrams_max;
    const target = entry.slab[@as(usize, slot) * simulator.options.datagram_bytes_max ..][0..bytes.len];
    @memcpy(target, bytes);
    if (corruption) |change| {
        assert(change.index < bytes.len);
        assert(change.mask != 0);
        target[change.index] ^= change.mask;
    }
    entry.lengths[slot] = @intCast(bytes.len);
    entry.senders[slot] = from;
    entry.len += 1;
    assert(entry.len <= simulator.options.datagrams_max);
}

/// A port for a NAT rebind that no open datagram socket holds, bound or
/// external: the ephemeral counter is shared with dials and wraps, so a
/// port it hands out may be one a socket still has.
fn freeUdpPort(simulator: *Simulator) u16 {
    // Each open socket holds at most two ports, so this many draws find one.
    const attempts_max = 2 * @as(u32, simulator.options.udp_sockets_max) + 1;
    for (0..attempts_max) |_| {
        const port = simulator.ephemeral().getPort();
        if (!simulator.udpPortHeld(port)) return port;
    }
    @panic("zev simulator: no datagram port free within the bound the open sockets set");
}

fn udpPortHeld(simulator: *const Simulator, port: u16) bool {
    assert(port != 0);
    for (simulator.udp) |*entry| {
        if (!entry.open) continue;
        if (entry.address.getPort() == port or entry.external.getPort() == port) return true;
    }
    return false;
}

fn submitWrite(simulator: *Simulator, state: *OpState, handle: types.File, bytes: []const u8) void {
    assert(state.status == .pending);
    const file = &simulator.files[@intCast(@backingInt(handle))];
    assert(file.open);
    if (file.fault) |code| {
        file.fault = null;
        return simulator.completeAfter(state, -errnoValue(code), 0, file.stall_ns);
    }
    const room = file.bytes.len - file.len;
    // A full disk is an error, not a zero-byte write a caller would retry.
    if (room == 0) return simulator.completeAfter(state, -errnoValue(.no_space), 0, file.stall_ns);
    const moved = simulator.shortLength(@min(room, bytes.len), file.short_ppm);
    @memcpy(file.bytes[file.len..][0..moved], bytes[0..moved]);
    file.len += @intCast(moved);
    simulator.completeAfter(state, @intCast(moved), 0, file.stall_ns);
}

fn submitWait(simulator: *Simulator, state: *OpState, notifier: *NotifierState) void {
    assert(notifier.index != notifier_none);
    assert(notifier.waiter == null);
    notifier.waiter = state;
    simulator.deliverNotifications();
}

fn deliverNotifications(simulator: *Simulator) void {
    assert(simulator.events.count <= simulator.events.capacity());
    assert(simulator.notifiers.len == simulator.options.notifiers_max);
    for (simulator.notifiers) |slot| {
        const notifier = slot orelse continue;
        if (!notifier.notified) continue;
        const state = notifier.waiter orelse continue;
        notifier.notified = false;
        notifier.waiter = null;
        simulator.complete(state, 0, 0);
    }
}

pub fn notifierInit(simulator: *Simulator, state: *NotifierState) contract.NotifierError!void {
    assert(state.waiter == null);
    assert(state.index == notifier_none);
    for (simulator.notifiers, 0..) |*slot, index| {
        if (slot.* != null) continue;
        state.* = .{ .index = @intCast(index) };
        slot.* = state;
        return;
    }
    return error.SystemResources;
}

pub fn notifierDeinit(simulator: *Simulator, state: *NotifierState) void {
    assert(state.index != notifier_none);
    assert(state.waiter == null);
    simulator.notifiers[state.index] = null;
    state.* = .{};
}

/// Single-threaded in the simulator: the harness calls it between ticks.
pub fn notify(state: *NotifierState) void {
    assert(state.index < notifier_none);
    state.notified = true;
}

pub fn bufferSlice(simulator: *Simulator, buffer_id: u16) []u8 {
    assert(buffer_id < simulator.buffer_free.len);
    assert(simulator.buffer_bytes >= 1);
    return simulator.buffer_slab[@as(usize, buffer_id) * simulator.buffer_bytes ..][0..simulator.buffer_bytes];
}

pub fn bufferReturn(simulator: *Simulator, buffer_id: u16) void {
    assert(buffer_id < simulator.buffer_free.len);
    assert(simulator.buffer_free_len < simulator.buffer_free.len);
    simulator.buffer_free[simulator.buffer_free_len] = buffer_id;
    simulator.buffer_free_len += 1;
}

// --- Synchronous socket calls ----------------------------------------------

pub fn listen(simulator: *Simulator, address: *const types.Address, options: types.ListenOptions) types.ListenError!types.Listener {
    assert(options.backlog >= 1);
    assert(address.* == .ip or address.unix.len >= 1);
    var bound = address.*;
    if (bound == .ip and bound.ip.getPort() == 0) {
        bound.ip.setPort(simulator.ephemeral().getPort());
    }
    if (simulator.findListener(&bound) != null) return simulator.fail(.address_in_use, error.AddressInUse);
    if (bound == .unix) {
        if (bound.unix.len > unix_path_bytes_max) return simulator.fail(.name_too_long, error.NameTooLong);
        if (simulator.unixPathIndex(bound.unix) != null) return simulator.fail(.address_in_use, error.AddressInUse);
    }
    // The slot first: a refusal past here reserves nothing.
    const index = for (simulator.listeners, 0..) |listener, index| {
        if (!listener.open) break index;
    } else return simulator.fail(.out_of_memory, error.SystemResources);
    if (bound == .unix) {
        if (simulator.unix_paths_len == simulator.unix_paths.len) return simulator.fail(.out_of_memory, error.SystemResources);
        const slot = simulator.unix_paths_len;
        @memcpy(simulator.unix_paths[slot][0..bound.unix.len], bound.unix);
        simulator.unix_path_lens[slot] = @intCast(bound.unix.len);
        simulator.unix_paths_len += 1;
    }
    const listener = &simulator.listeners[index];
    listener.* = .{ .open = true, .backlog_max = @intCast(@min(options.backlog, backlog_max)) };
    listener.address = switch (bound) {
        .ip => bound,
        .unix => |path| copy: {
            @memcpy(listener.unix_path[0..path.len], path);
            break :copy .{ .unix = listener.unix_path[0..path.len] };
        },
    };
    return @fromBackingInt(@as(i32, @intCast(index)));
}

fn unixPathIndex(simulator: *const Simulator, path: []const u8) ?u32 {
    assert(simulator.unix_paths_len <= simulator.unix_paths.len);
    assert(path.len >= 1);
    for (simulator.unix_paths[0..simulator.unix_paths_len], simulator.unix_path_lens[0..simulator.unix_paths_len], 0..) |*existing, length, index| {
        if (std.mem.eql(u8, existing[0..length], path)) return @intCast(index);
    }
    return null;
}

/// Remove a unix socket file, as a caller's startup cleanup does.
pub fn testUnlink(simulator: *Simulator, path: [*:0]const u8) void {
    assert(simulator.unix_paths_len <= simulator.unix_paths.len);
    assert(std.mem.span(path).len >= 1);
    const index = simulator.unixPathIndex(std.mem.span(path)) orelse return;
    simulator.unix_paths_len -= 1;
    simulator.unix_paths[index] = simulator.unix_paths[simulator.unix_paths_len];
    simulator.unix_path_lens[index] = simulator.unix_path_lens[simulator.unix_paths_len];
}

/// The errno of the last failed synchronous call, in the simulator's own
/// numbering.
pub fn lastErrno(simulator: *const Simulator) u16 {
    if (simulator.sync_errno != 0) assert(std.enums.fromInt(Errno, simulator.sync_errno) != null);
    return simulator.sync_errno;
}

fn fail(simulator: *Simulator, code: Errno, err: types.ListenError) types.ListenError {
    simulator.sync_errno = @backingInt(code);
    return err;
}

pub fn listenerAddress(simulator: *Simulator, handle: types.Listener) types.IpAddress {
    assert(listenerIndex(handle) < simulator.listeners.len);
    const listener = &simulator.listeners[listenerIndex(handle)];
    assert(listener.open);
    return switch (listener.address) {
        .ip => |ip| ip,
        .unix => unspecified,
    };
}

pub fn closeListener(simulator: *Simulator, handle: types.Listener) void {
    const listener = &simulator.listeners[listenerIndex(handle)];
    assert(listener.open);
    assert(listener.accept_op == null);
    _ = simulator.resetBacklog(listener);
    listener.* = .{};
}

/// Reset the connections never accepted, as a kernel resets them when
/// their listener closes. Returns how many.
fn resetBacklog(simulator: *Simulator, listener: *ListenerEntry) u8 {
    assert(listener.open);
    assert(listener.backlog_len <= listener.backlog_max);
    const reset = listener.backlog_len;
    for (listener.backlog[0..listener.backlog_len]) |server| {
        simulator.resetConnection(server);
        simulator.freeStream(server);
    }
    listener.backlog_len = 0;
    return reset;
}

pub fn udpBind(simulator: *Simulator, address: *const types.IpAddress) types.ListenError!types.UdpSocket {
    assert(simulator.udp.len == simulator.options.udp_sockets_max);
    var bound = address.*;
    if (bound.getPort() == 0) bound.setPort(simulator.ephemeral().getPort());
    for (simulator.udp) |*entry| {
        if (!entry.open) continue;
        // A port a rebind took as some socket's external one is in use too.
        if (entry.address.eql(&bound) or entry.external.eql(&bound)) return simulator.fail(.address_in_use, error.AddressInUse);
    }
    for (simulator.udp, 0..) |*entry, index| {
        if (entry.open) continue;
        entry.open = true;
        entry.address = bound;
        entry.external = bound;
        entry.head = 0;
        entry.len = 0;
        return @fromBackingInt(@as(i32, @intCast(index)));
    }
    return simulator.fail(.out_of_memory, error.SystemResources);
}

pub fn udpAddress(simulator: *Simulator, socket: types.UdpSocket) types.IpAddress {
    assert(udpIndex(socket) < simulator.udp.len);
    const entry = &simulator.udp[udpIndex(socket)];
    assert(entry.open);
    return entry.address;
}

pub fn udpSegmentsMax(simulator: *Simulator, socket: types.UdpSocket) u16 {
    assert(udpIndex(socket) < simulator.udp.len);
    assert(simulator.udp[udpIndex(socket)].open);
    return types.udp_segments_max;
}

pub fn closeUdp(simulator: *Simulator, socket: types.UdpSocket) void {
    const entry = &simulator.udp[udpIndex(socket)];
    assert(entry.open);
    assert(entry.armed == 0);
    assert(entry.recv_head == null);
    entry.open = false;
    entry.len = 0;
}

pub fn close(simulator: *Simulator, socket: types.Socket) void {
    const index = streamIndex(socket);
    const stream = &simulator.streams[index];
    assert(stream.open);
    // An op armed on a socket being closed would complete against whatever
    // reuses it: the caller's bug, caught here rather than in production.
    assert(stream.armed == 0);
    const peer = stream.peer;
    if (peer != index_none) {
        const unread = stream.inbox_len != 0;
        if (stream.linger_rst or unread) {
            simulator.resetOne(peer);
        } else {
            simulator.streams[peer].peer_write_closed = true;
        }
        simulator.streams[peer].peer = index_none;
        simulator.pumpRecv(peer);
        simulator.pumpSend(peer);
    }
    simulator.freeStream(index);
}

/// Free a stream slot, cutting its peer's link to it: a link left behind
/// would point at whatever reuses the slot.
fn freeStream(simulator: *Simulator, index: u16) void {
    assert(simulator.streams[index].armed == 0);
    assert(index < simulator.streams.len);
    const peer = simulator.streams[index].peer;
    if (peer != index_none) {
        if (simulator.streams[peer].peer == index) simulator.streams[peer].peer = index_none;
    }
    const inbox = simulator.streams[index].inbox;
    simulator.streams[index] = .{ .inbox = inbox };
}

pub fn shutdown(simulator: *Simulator, socket: types.Socket, how: types.ShutdownHow) void {
    assert(streamIndex(socket) < simulator.streams.len);
    const index = streamIndex(socket);
    const stream = &simulator.streams[index];
    assert(stream.open);
    if (how != .write) stream.read_shut = true;
    if (how != .read) {
        stream.write_shut = true;
        if (stream.peer != index_none) simulator.streams[stream.peer].peer_write_closed = true;
    }
    simulator.pumpStream(index);
}

pub fn setNodelay(simulator: *Simulator, socket: types.Socket) types.SetOptionError!void {
    assert(streamIndex(socket) < simulator.streams.len);
    assert(simulator.streams[streamIndex(socket)].open);
    try simulator.takeSetOptionFault();
}

pub fn setLingerRst(simulator: *Simulator, socket: types.Socket) types.SetOptionError!void {
    assert(streamIndex(socket) < simulator.streams.len);
    const stream = &simulator.streams[streamIndex(socket)];
    assert(stream.open);
    try simulator.takeSetOptionFault();
    stream.linger_rst = true;
}

pub fn peerAddress(simulator: *Simulator, socket: types.Socket) types.IpAddress {
    assert(streamIndex(socket) < simulator.streams.len);
    assert(simulator.streams[streamIndex(socket)].open);
    return simulator.streams[streamIndex(socket)].remote;
}

pub fn localAddress(simulator: *Simulator, socket: types.Socket) types.IpAddress {
    assert(streamIndex(socket) < simulator.streams.len);
    assert(simulator.streams[streamIndex(socket)].open);
    return simulator.streams[streamIndex(socket)].local;
}

// --- Harness hooks ---------------------------------------------------------

/// A virtual append-only file, for tests of `write`.
pub fn fileCreate(simulator: *Simulator) error{SystemResources}!types.File {
    assert(simulator.options.file_bytes_max >= 1 or simulator.files.len == 0);
    assert(simulator.files.len == simulator.options.files_max);
    for (simulator.files, 0..) |*file, index| {
        if (file.open) continue;
        file.open = true;
        file.len = 0;
        // A reused slot keeps nothing a test aimed at its last file.
        file.stall_ns = 0;
        file.fault = null;
        file.short_ppm = 0;
        return @fromBackingInt(@as(i32, @intCast(index)));
    }
    return error.SystemResources;
}

/// The longest a completion is held back on purpose (a write stall): a
/// device slower than this is a dead one, and a test says so with a fault.
pub const stall_ns_max: u64 = std.time.ns_per_hour;

/// Every write to the file from now on completes `stall_ns` later than it
/// would: a slow disk. Its bytes land when the write is performed, its
/// completion after the stall, so the file shows a write before its caller
/// hears of it; a cancel after the write is performed finds nothing, as
/// io_uring's does a write already running (EALREADY). A failure stalls
/// too. Writes stall side by side, not in turn. Zero ends the stall.
pub fn stallWrites(simulator: *Simulator, handle: types.File, stall_ns: u64) void {
    assert(stall_ns <= stall_ns_max);
    const file = &simulator.files[@intCast(@backingInt(handle))];
    assert(file.open);
    file.stall_ns = stall_ns;
}

/// Under `ppm` odds, each write to the file from now on moves a uniform
/// share of what it asked, at least a byte: the file is a pipe, as a log
/// sink on stdout is, or a device that takes what it can. A regular file
/// rarely does this, so it is the test's to ask for; zero ends it.
pub fn shortWrites(simulator: *Simulator, handle: types.File, ppm: u32) void {
    assert(ppm <= 1_000_000);
    const file = &simulator.files[@intCast(@backingInt(handle))];
    assert(file.open);
    file.short_ppm = ppm;
}

/// The next write to the file fails with `code` (`.io` for EIO, `.no_space`
/// for ENOSPC), writing nothing. One at a time per file.
pub fn failNextWrite(simulator: *Simulator, handle: types.File, code: Errno) void {
    assert(code != .canceled);
    const file = &simulator.files[@intCast(@backingInt(handle))];
    assert(file.open);
    assert(file.fault == null);
    file.fault = code;
}

/// Everything written to a virtual file so far.
pub fn fileBytes(simulator: *Simulator, handle: types.File) []const u8 {
    assert(@backingInt(handle) >= 0);
    const file = &simulator.files[@intCast(@backingInt(handle))];
    assert(file.open);
    return file.bytes[0..file.len];
}

/// The conformance suite's file hooks, shaped like the real backends'. The
/// path is ignored: the file is virtual.
pub fn testFileCreate(simulator: *Simulator, path: [*:0]const u8) error{SystemResources}!types.File {
    _ = path;
    return simulator.fileCreate();
}

pub fn testFileRead(simulator: *Simulator, file: types.File, buffer: []u8) []const u8 {
    const bytes = simulator.fileBytes(file);
    const length = @min(bytes.len, buffer.len);
    @memcpy(buffer[0..length], bytes[0..length]);
    return buffer[0..length];
}

pub fn testFileClose(simulator: *Simulator, file: types.File, path: [*:0]const u8) void {
    _ = path;
    simulator.files[@intCast(@backingInt(file))].open = false;
}

/// Open stream sockets: what a harness checks for leaks at the end.
pub fn openSockets(simulator: *const Simulator) u32 {
    assert(simulator.streams.len >= 2);
    assert(simulator.streams.len == simulator.options.sockets_max);
    var count: u32 = 0;
    for (simulator.streams) |stream| count += @intFromBool(stream.open);
    return count;
}

/// The socket at the other end of a stream connection, while there is one:
/// how a test reaches the side of a connection it did not open, to aim a
/// fault at it (`failNextTransfer`).
pub fn peerSocket(simulator: *const Simulator, socket: types.Socket) ?types.Socket {
    assert(streamIndex(socket) < simulator.streams.len);
    const stream = &simulator.streams[streamIndex(socket)];
    assert(stream.open);
    if (stream.peer == index_none) return null;
    assert(simulator.streams[stream.peer].open);
    return @fromBackingInt(@as(i32, stream.peer));
}

/// Open datagram sockets, the same check for those.
pub fn openUdpSockets(simulator: *const Simulator) u32 {
    assert(simulator.udp.len == simulator.options.udp_sockets_max);
    var count: u32 = 0;
    for (simulator.udp) |entry| count += @intFromBool(entry.open);
    assert(count <= simulator.udp.len);
    return count;
}

// --- Aimed faults ----------------------------------------------------------
//
// A test aims one of these at the next operation of a kind, where the odds
// in `Faults` cannot say "this one". Each carries the errno the operation
// fails with, so the caller's `errorClass` mapping is what gets exercised,
// and none draws from the PRNG: injecting one moves no other fate.

/// The most aimed faults of each table pending at once.
pub const aimed_faults_max: u8 = 8;

comptime {
    // `Destination.path_len` holds a unix path's length.
    assert(unix_path_bytes_max <= std.math.maxInt(u8));
}

/// A destination as a test names it: copied, so the caller's bytes need
/// not outlive the call.
const Destination = struct {
    ip: types.IpAddress = unspecified,
    path: [unix_path_bytes_max]u8 = undefined,
    path_len: u8 = 0,
    unix: bool = false,

    fn of(address: *const types.Address) Destination {
        switch (address.*) {
            .ip => |ip| return .{ .ip = ip },
            .unix => |path| {
                assert(path.len >= 1 and path.len <= unix_path_bytes_max);
                var destination: Destination = .{ .unix = true, .path_len = @intCast(path.len) };
                @memcpy(destination.path[0..path.len], path);
                return destination;
            },
        }
    }

    fn matches(destination: *const Destination, address: *const types.Address) bool {
        assert(destination.unix or destination.path_len == 0);
        return switch (address.*) {
            .ip => |ip| !destination.unix and destination.ip.eql(&ip),
            .unix => |path| destination.unix and std.mem.eql(u8, destination.path[0..destination.path_len], path),
        };
    }
};

const DialFault = struct { destination: Destination, code: Errno };

/// The next accept on `handle` that finds a connection fails with `code`;
/// the connection stays queued for the accept after it. One at a time per
/// listener: a test aims the next only once this one has fired.
pub fn failNextAccept(simulator: *Simulator, handle: types.Listener, code: Errno) void {
    const listener = &simulator.listeners[listenerIndex(handle)];
    assert(listener.open);
    assert(listener.accept_fault == null);
    assert(code != .canceled);
    listener.accept_fault = code;
}

/// The next dial to `address` fails with `code`, before any listener is
/// consulted. One-shot: the dial after it goes through, unless another is
/// injected (each consumed in turn).
pub fn failNextDial(simulator: *Simulator, address: *const types.Address, code: Errno) void {
    assert(simulator.dial_faults_len < aimed_faults_max);
    assert(code != .canceled);
    simulator.dial_faults[simulator.dial_faults_len] = .{ .destination = .of(address), .code = code };
    simulator.dial_faults_len += 1;
}

/// Every dial to `address` from now on hangs until cancelled, whether or
/// not anything listens there. The address as dialled, exactly: a black
/// hole on a wildcard address catches no dial to a concrete one. A black
/// hole wins over a `failNextDial` for the same address, which then waits.
pub fn blackHole(simulator: *Simulator, address: *const types.Address) void {
    assert(simulator.black_holes_len < aimed_faults_max);
    assert(!simulator.blackHoled(address));
    simulator.black_holes[simulator.black_holes_len] = .of(address);
    simulator.black_holes_len += 1;
}

/// The next reap fails with `SystemResources`, as io_uring's enter does
/// under kernel pressure (EAGAIN, ENOMEM): nothing is submitted or
/// collected, no time passes, and the reap after it goes on as before.
pub fn failNextReap(simulator: *Simulator) void {
    assert(!simulator.reap_fault);
    assert(simulator.events.count <= simulator.events.capacity());
    simulator.reap_fault = true;
}

/// The next socket-option call (`setNodelay`, `setLingerRst`) fails with
/// `code`, on whichever socket makes it; several queue in order.
pub fn failNextSetOption(simulator: *Simulator, code: Errno) void {
    assert(simulator.set_option_faults_len < aimed_faults_max);
    assert(code != .canceled);
    simulator.set_option_faults[simulator.set_option_faults_len] = code;
    simulator.set_option_faults_len += 1;
}

/// The next receive or send on `socket` fails with `code` as soon as it is
/// armed, data or not; the connection is untouched. Closing the socket
/// discards an unconsumed fault with it. One at a time per socket.
pub fn failNextTransfer(simulator: *Simulator, socket: types.Socket, code: Errno) void {
    const index = streamIndex(socket);
    assert(simulator.streams[index].open);
    assert(simulator.streams[index].fault == null);
    assert(code != .canceled);
    simulator.streams[index].fault = code;
    simulator.pumpStream(index);
}

fn blackHoled(simulator: *const Simulator, address: *const types.Address) bool {
    assert(simulator.black_holes_len <= aimed_faults_max);
    for (simulator.black_holes[0..simulator.black_holes_len]) |*destination| {
        if (destination.matches(address)) return true;
    }
    return false;
}

fn takeDialFault(simulator: *Simulator, address: *const types.Address) ?Errno {
    assert(simulator.dial_faults_len <= aimed_faults_max);
    const faults = simulator.dial_faults[0..simulator.dial_faults_len];
    for (faults, 0..) |*fault, index| {
        if (!fault.destination.matches(address)) continue;
        const code = fault.code;
        // Shift the rest down: the next for this destination is the next injected.
        std.mem.copyForwards(DialFault, faults[index .. faults.len - 1], faults[index + 1 ..]);
        simulator.dial_faults_len -= 1;
        return code;
    }
    return null;
}

fn takeSetOptionFault(simulator: *Simulator) types.SetOptionError!void {
    assert(simulator.set_option_faults_len <= aimed_faults_max);
    if (simulator.set_option_faults_len == 0) return;
    const faults = simulator.set_option_faults[0..simulator.set_option_faults_len];
    const code = faults[0];
    std.mem.copyForwards(Errno, faults[0 .. faults.len - 1], faults[1..]);
    simulator.set_option_faults_len -= 1;
    simulator.sync_errno = @backingInt(code);
    return error.Unexpected;
}

// --- Strands ---------------------------------------------------------------
//
// Ops the backend took and will never deliver: the class of kernel bug a
// caller's watchdog and drain backstop exist for, and the one thing nothing
// else here produces, since everything else completes. A stranded op stays
// armed in the generic layer forever, so its owner never drains, and a
// cancel of it lands having found nothing, as io_uring's does for an op it
// lost. It still counts against its socket, as the kernel's would still
// hold the file: closing the socket under it is the caller's bug, the one
// a backstop exists to keep from turning into a slot reused under a live
// op, and the close check catches it. A harness tidying its own peers lets
// them go (`abandon`). A stranded accept or
// dial whose completion was already queued holds a connection no one will
// ever close, as a lost one would; it counts against `sockets_max` for the
// rest of the run. A buffer-select receive's likewise keeps its provided
// buffer. Like an aimed fault, a strand draws nothing.

/// What a strand takes: an op of one of zev's kinds, or a cancel.
pub const StrandKind = enum(u8) {
    accept,
    connect,
    recv,
    recv_select,
    send,
    recv_from,
    send_to,
    write,
    wait,
    cancel,

    pub fn of(operation: types.Operation) StrandKind {
        const kind: types.Kind = operation;
        assert(kind != .none);
        return @fromBackingInt(@intCast(@backingInt(kind) - 1));
    }
};

comptime {
    // `types.Kind`'s tags after `none`, in its order, and then `cancel`.
    const kinds = @typeInfo(types.Kind).@"enum".field_names;
    const strands = @typeInfo(StrandKind).@"enum".field_names;
    assert(strands.len == kinds.len);
    for (kinds[1..], strands[0 .. strands.len - 1]) |kind, strand| assert(std.mem.eql(u8, kind, strand));
}

/// Strand every op of `kind` the backend holds now, waiting or with its
/// completion already queued: none of them will ever deliver. Returns how
/// many it took.
pub fn strandPending(simulator: *Simulator, kind: StrandKind) u32 {
    assert(simulator.events.count <= simulator.events.capacity());
    const stranded = simulator.sweepWaiting(kind, true) + simulator.strandQueued(kind);
    assert(!simulator.hasPending(kind));
    return stranded;
}

/// Strand the next op submitted of any kind in `kinds`, and only that one:
/// an arming that has not happened yet, such as the cancel a teardown
/// submits once it is under way. `strandedNext` says what it took.
/// Arming it again forgets what the last one took.
pub fn strandNext(simulator: *Simulator, kinds: std.EnumSet(StrandKind)) void {
    assert(kinds.count() >= 1);
    assert(simulator.strand_next.count() == 0);
    simulator.strand_next = kinds;
    simulator.stranded_next = null;
}

pub fn strandedNext(simulator: *const Simulator) ?StrandKind {
    assert(simulator.stranded_next == null or simulator.strand_next.count() == 0);
    return simulator.stranded_next;
}

/// Whether the backend holds an op of `kind` that may still deliver. Not
/// `*const`: it shares its walk with `strandPending`, which changes nothing
/// here.
pub fn hasPending(simulator: *Simulator, kind: StrandKind) bool {
    assert(simulator.events.count <= simulator.events.capacity());
    for (simulator.events.nodes[0..simulator.events.count]) |event| {
        if (eventKind(event) == kind) return true;
    }
    return simulator.sweepWaiting(kind, false) != 0;
}

/// Close a socket a harness is done with whatever it has armed: each op on
/// it is stranded (it never delivers), then the socket closes. A test's
/// own peers at teardown, whose ops nobody will wait for; never what is
/// under test, whose closes the usual check holds to nothing armed. On the
/// kernel, closing the fd would not end such an op: io_uring takes its own
/// reference to the file when it issues the op (`io_file_get_normal`, read
/// in the kernel's source, not documented), so the op would complete later,
/// against a socket its caller believes gone — the bug the close check
/// catches. A buffer-select receive whose completion was queued keeps the
/// provided buffer it took, as a lost completion would. Returns how many
/// ops it stranded.
pub fn abandon(simulator: *Simulator, socket: types.Socket) u32 {
    const index = streamIndex(socket);
    assert(index < simulator.streams.len);
    const stream = &simulator.streams[index];
    assert(stream.open);
    var stranded: u32 = 0;
    if (stream.recv_op) |state| stranded += simulator.sweepOne(state, true);
    if (stream.send_op) |state| stranded += simulator.sweepOne(state, true);
    stranded += simulator.strandQueuedOn(index);
    // Every op left on it is stranded now, this call's and earlier ones':
    // they go with the socket.
    assert(stream.stranded == stream.armed);
    stream.armed = 0;
    stream.stranded = 0;
    simulator.close(socket);
    return stranded;
}

/// Abandon every socket still owed when the loop stopped, the harness's
/// teardown. A dial's socket exists from its submit (the kernel's is the
/// caller's before it dials), and an accepted one from the accept, so one
/// its owner never heard of is still open: a dial or accept whose
/// completion is queued with its socket (the completion is stranded and
/// the socket abandoned), and one whose completion a strand already took.
/// A connection still waiting in an open listener's backlog is owed an
/// accept nobody will make, and is reset as a closing listener resets it.
/// Teardown only: a reset finishes whatever its dialer still has armed, so
/// the loop must not tick again. Returns how many.
pub fn abandonQueuedSockets(simulator: *Simulator) u32 {
    assert(simulator.events.count <= simulator.event_pool.len);
    var abandoned: u32 = 0;
    var position: u32 = 0;
    // As `strandQueued`: each removal re-sifts, so the scan starts again.
    while (position < simulator.events.count) {
        const event = simulator.events.nodes[position];
        const state = event.op orelse {
            position += 1;
            continue;
        };
        const opens = state.operation == .connect or state.operation == .accept;
        if (!opens or event.result < 0) {
            position += 1;
            continue;
        }
        const socket: types.Socket = @fromBackingInt(event.result);
        simulator.events.remove(event);
        simulator.release(state);
        state.status = .stranded;
        simulator.freeEvent(event);
        // Its owner never learned the socket, so it armed nothing on it.
        assert(simulator.abandon(socket) == 0);
        assert(simulator.events.count < simulator.event_pool.len);
        abandoned += 1;
        position = 0;
    }
    assert(abandoned <= simulator.event_pool.len);
    for (simulator.streams, 0..) |*stream, index| {
        if (!stream.open or !stream.orphaned) continue;
        // Its owner never learned the socket either, so it armed nothing.
        assert(simulator.abandon(@fromBackingInt(@as(i32, @intCast(index)))) == 0);
        abandoned += 1;
    }
    for (simulator.listeners) |*listener| {
        if (listener.open) abandoned += simulator.resetBacklog(listener);
    }
    assert(simulator.openSockets() <= simulator.streams.len);
    return abandoned;
}

/// Strand the queued completions of ops on stream `index`.
fn strandQueuedOn(simulator: *Simulator, index: u16) u32 {
    assert(index < simulator.streams.len);
    var stranded: u32 = 0;
    var position: u32 = 0;
    // A removal re-sifts the heap, as in `strandQueued`, so each one sends
    // the scan back to the start: bounded by the heap's size, squared.
    while (position < simulator.events.count) {
        const event = simulator.events.nodes[position];
        if (eventStream(event) != index) {
            position += 1;
            continue;
        }
        simulator.events.remove(event);
        event.op.?.status = .stranded;
        simulator.markStranded(event.op.?);
        simulator.freeEvent(event);
        stranded += 1;
        position = 0;
    }
    assert(stranded <= simulator.event_pool.len);
    return stranded;
}

/// The stream a queued completion's op is on, if it is a stream transfer.
fn eventStream(event: *const Event) ?u16 {
    const state = event.op orelse return null;
    assert(state.status == .scheduled);
    return switch (state.operation) {
        .recv, .recv_select, .send => streamIndex(streamSocketOf(&state.operation)),
        else => null,
    };
}

fn takeStrandNext(simulator: *Simulator, kind: StrandKind) bool {
    if (!simulator.strand_next.contains(kind)) return false;
    assert(simulator.stranded_next == null);
    simulator.strand_next = .empty;
    simulator.stranded_next = kind;
    return true;
}

fn eventKind(event: *const Event) StrandKind {
    const state = event.op orelse {
        assert(event.user_data == types.cancel_user_data);
        return .cancel;
    };
    assert(state.status == .scheduled);
    return StrandKind.of(state.operation);
}

/// Strand the completions of `kind` already queued: out of the event heap,
/// never delivered.
fn strandQueued(simulator: *Simulator, kind: StrandKind) u32 {
    assert(simulator.events.count <= simulator.event_pool.len);
    var stranded: u32 = 0;
    var index: u32 = 0;
    // Bounded by the heap: each pass removes a node or moves on, and the
    // scan restarts at most once per node removed.
    while (index < simulator.events.count) {
        const event = simulator.events.nodes[index];
        if (eventKind(event) != kind) {
            index += 1;
            continue;
        }
        // Removal sifts the last node into `index`, up or down, possibly
        // past where the scan has been: start it again.
        simulator.events.remove(event);
        assert(event.heap_index == heap_module.index_none);
        index = 0;
        if (event.op) |state| {
            state.status = .stranded;
            simulator.markStranded(state);
            simulator.orphanOpened(state, event.result);
        }
        simulator.freeEvent(event);
        stranded += 1;
    }
    assert(stranded <= simulator.event_pool.len);
    return stranded;
}

/// The ops of `kind` still waiting on their resource, stranding each when
/// `strand`. Each table is walked where its ops wait; a list is read ahead
/// of each node, since stranding one unlinks it.
fn sweepWaiting(simulator: *Simulator, kind: StrandKind, comptime strand: bool) u32 {
    assert(simulator.streams.len == simulator.options.sockets_max);
    assert(simulator.listeners.len == simulator.options.listeners_max);
    var found: u32 = 0;
    switch (kind) {
        .cancel => {},
        .accept => for (simulator.listeners) |*listener| {
            if (listener.accept_op) |state| found += simulator.sweepOne(state, strand);
        },
        .recv, .recv_select => for (simulator.streams) |*stream| {
            const state = stream.recv_op orelse continue;
            if (StrandKind.of(state.operation) == kind) found += simulator.sweepOne(state, strand);
        },
        .send => for (simulator.streams) |*stream| {
            if (stream.send_op) |state| found += simulator.sweepOne(state, strand);
        },
        .wait => for (simulator.notifiers) |slot| {
            const notifier = slot orelse continue;
            if (notifier.waiter) |state| found += simulator.sweepOne(state, strand);
        },
        .recv_from => for (simulator.udp) |*entry| {
            found += simulator.sweepList(entry.recv_head, kind, strand);
        },
        .connect => found += simulator.sweepList(simulator.hung_head, kind, strand),
        .send_to, .write => found += simulator.sweepList(simulator.deferred_head, kind, strand),
    }
    return found;
}

fn sweepList(simulator: *Simulator, head: ?*OpState, kind: StrandKind, comptime strand: bool) u32 {
    assert(kind != .cancel);
    var found: u32 = 0;
    var node = head;
    while (node) |state| { // lint:unbounded-ok — a list of armed ops, at most ops_max long.
        // Linked means submitted: never idle, whatever became of it since.
        assert(state.status != .idle);
        node = state.next;
        // A deferred op already cancelled stays linked until the next reap.
        if (state.status != .pending or StrandKind.of(state.operation) != kind) continue;
        found += simulator.sweepOne(state, strand);
    }
    return found;
}

fn sweepOne(simulator: *Simulator, state: *OpState, comptime strand: bool) u32 {
    assert(state.status == .pending);
    if (!strand) return 1;
    simulator.detach(state);
    state.status = .stranded;
    simulator.markStranded(state);
    return 1;
}

/// A stranded op's socket counts it among its stranded ones: still armed.
fn markStranded(simulator: *Simulator, state: *OpState) void {
    assert(state.status == .stranded);
    switch (state.operation) {
        .recv, .recv_select, .send => {
            const stream = &simulator.streams[streamIndex(streamSocketOf(&state.operation))];
            stream.stranded += 1;
            assert(stream.stranded <= stream.armed);
        },
        .recv_from => |args| simulator.udpStranded(args.socket),
        .send_to => |args| simulator.udpStranded(args.socket),
        else => {},
    }
}

fn udpStranded(simulator: *Simulator, socket: types.UdpSocket) void {
    const entry = &simulator.udp[udpIndex(socket)];
    entry.stranded += 1;
    assert(entry.stranded <= entry.armed);
}

/// What `submit` would have counted against the op's socket.
fn countArmed(simulator: *Simulator, state: *OpState) void {
    switch (state.operation) {
        .recv, .recv_select, .send => simulator.streams[streamIndex(streamSocketOf(&state.operation))].armed += 1,
        .recv_from => |args| simulator.udp[udpIndex(args.socket)].armed += 1,
        .send_to => |args| simulator.udp[udpIndex(args.socket)].armed += 1,
        else => {},
    }
}

/// A dial or accept a strand took with its completion decided: the socket
/// it made stays open, and only teardown lets it go (`Stream.orphaned`).
fn orphanOpened(simulator: *Simulator, state: *const OpState, result: i32) void {
    assert(state.status == .stranded);
    const opens = state.operation == .connect or state.operation == .accept;
    if (!opens or result < 0) return;
    const stream = &simulator.streams[streamIndex(@fromBackingInt(result))];
    assert(stream.open);
    assert(!stream.orphaned);
    stream.orphaned = true;
}

/// A dial that waits on nothing: on the hung list, where a cancel or a
/// strand finds it.
fn hang(simulator: *Simulator, state: *OpState) void {
    assert(state.status == .pending);
    assert(state.next == null);
    state.next = simulator.hung_head;
    simulator.hung_head = state;
}

fn unhang(simulator: *Simulator, state: *OpState) void {
    assert(state.status == .pending);
    assert(simulator.hung_head != null);
    var link = &simulator.hung_head;
    while (link.*) |node| : (link = &node.next) { // lint:unbounded-ok — hung dials, at most ops_max.
        if (node != state) continue;
        link.* = node.next;
        node.next = null;
        return;
    }
    @panic("zev simulator: a pending dial is not on the hung list");
}

/// xoshiro256**, seeded through SplitMix64: written out here rather than
/// taken from std so a seed replays the same across Zig versions.
pub const Prng = struct {
    state: [4]u64,

    pub fn init(seed: u64) Prng {
        var mix = seed;
        var prng: Prng = .{ .state = undefined };
        for (&prng.state) |*word| word.* = splitMix(&mix);
        return prng;
    }

    fn splitMix(state: *u64) u64 {
        state.* +%= 0x9e3779b97f4a7c15;
        var z = state.*;
        z = (z ^ (z >> 30)) *% 0xbf58476d1ce4e5b9;
        z = (z ^ (z >> 27)) *% 0x94d049bb133111eb;
        return z ^ (z >> 31);
    }

    pub fn next(prng: *Prng) u64 {
        assert(prng.state[0] | prng.state[1] | prng.state[2] | prng.state[3] != 0);
        const s = &prng.state;
        const result = std.math.rotl(u64, s[1] *% 5, 7) *% 9;
        const t = s[1] << 17;
        s[2] ^= s[0];
        s[3] ^= s[1];
        s[1] ^= s[2];
        s[0] ^= s[3];
        s[2] ^= t;
        s[3] = std.math.rotl(u64, s[3], 45);
        return result;
    }

    /// A uniform draw from [0, bound). Modulo bias is irrelevant to an
    /// adversary and keeps the draw count fixed per call.
    pub fn below(prng: *Prng, bound: u64) u64 {
        assert(bound >= 1);
        return prng.next() % bound;
    }
};
