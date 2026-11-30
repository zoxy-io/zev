//! The kqueue backend: readiness emulating completion, for development on
//! macOS (DESIGN.md §9). It conforms to the API that io_uring and the
//! simulator define and has no vote in it: what kqueue cannot do is
//! emulated (buffer selection at readiness) or reported (no UDP GSO), and
//! its performance is not a goal.
//!
//! Each op is attempted when the backend next reaps — io_uring also tries
//! an op non-blocking at submission. One that would block is registered
//! `EV_ONESHOT` on its filter and attempted again on readiness. Results go
//! to a FIFO in io_uring's encoding, sized to the completion budget, so it
//! cannot overflow.

const builtin = @import("builtin");
const std = @import("std");

const contract = @import("../contract.zig");
const sockaddr = @import("sockaddr.zig");
const types = @import("../types.zig");

const assert = std.debug.assert;
const c = std.c;
const Addresses = sockaddr.Addresses(c);

comptime {
    assert(builtin.os.tag.isDarwin());
}

const Kqueue = @This();

pub const name = "kqueue";
pub const authority: contract.Authority = .conforming;
/// Darwin's `sockaddr_un` holds 103 bytes: this backend's limit, not the
/// API's (DESIGN.md §2).
pub const unix_path_bytes_max: u32 = Addresses.unix_path_bytes_max;

pub const Options = struct {};

pub const InitError = error{ OutOfMemory, SystemResources, Unexpected };

pub const OpState = struct {
    user_data: u64 = 0,
    operation: types.Operation = .none,
    status: Status = .idle,
    /// The kevent filter a registered op waits on.
    filter: i16 = 0,
    /// A dial's socket, from creation until its completion hands it over.
    fd: i32 = -1,
    next: ?*OpState = null,
    /// The next op waiting on the same descriptor and filter (`Waiters`).
    next_waiter: ?*OpState = null,

    pub const Status = enum(u8) { idle, queued, canceled, registered };
};

pub const DatagramState = struct {
    peer: types.IpAddress = sockaddr.unspecified,
};

pub const NotifierState = struct {
    read_fd: i32 = -1,
    write_fd: i32 = -1,
};

const events_max: u32 = 256;
const wait_drain_reads_max: u32 = 64;

kqueue_fd: i32,
waiters: Waiters,
queued_head: ?*OpState,
queued_tail: ?*OpState,
ready: []types.Completion,
ready_head: u32,
ready_len: u32,
events: [events_max]c.Kevent,
buffer_slab: []u8,
buffer_bytes: u32,
buffer_free: []u16,
buffer_free_len: u16,
/// The errno behind the last synchronous call that failed (`lastErrno`).
sync_errno: u16,

pub fn init(backend: *Kqueue, allocator: std.mem.Allocator, config: contract.Config(Options)) InitError!void {
    assert(config.completion_entries >= 1);
    assert(config.buffer_count == 0 or config.buffer_bytes >= 1);
    const kqueue_fd = c.kqueue();
    if (kqueue_fd < 0) return error.SystemResources;
    errdefer _ = c.close(kqueue_fd);
    const ready = try allocator.alloc(types.Completion, config.completion_entries);
    errdefer allocator.free(ready);
    const buffer_slab = try allocator.alloc(u8, @as(usize, config.buffer_count) * config.buffer_bytes);
    errdefer allocator.free(buffer_slab);
    const buffer_free = try allocator.alloc(u16, config.buffer_count);
    errdefer allocator.free(buffer_free);
    for (buffer_free, 0..) |*slot, index| slot.* = @intCast(config.buffer_count - 1 - index);
    const waiters = try Waiters.init(allocator, config.completion_entries);
    backend.* = .{
        .kqueue_fd = kqueue_fd,
        .waiters = waiters,
        .queued_head = null,
        .queued_tail = null,
        .ready = ready,
        .ready_head = 0,
        .ready_len = 0,
        .events = undefined,
        .buffer_slab = buffer_slab,
        .buffer_bytes = config.buffer_bytes,
        .buffer_free = buffer_free,
        .buffer_free_len = config.buffer_count,
        .sync_errno = 0,
    };
}

pub fn deinit(backend: *Kqueue, allocator: std.mem.Allocator) void {
    assert(backend.kqueue_fd >= 0);
    assert(backend.queued_head == null);
    _ = c.close(backend.kqueue_fd);
    backend.waiters.deinit(allocator);
    allocator.free(backend.buffer_free);
    allocator.free(backend.buffer_slab);
    allocator.free(backend.ready);
    backend.* = undefined;
}

pub fn nowNs(backend: *Kqueue) u64 {
    assert(backend.kqueue_fd >= 0);
    var spec: c.timespec = undefined;
    const rc = c.clock_gettime(c.CLOCK.MONOTONIC, &spec);
    assert(rc == 0);
    return @as(u64, @intCast(spec.sec)) * std.time.ns_per_s + @as(u64, @intCast(spec.nsec));
}

pub fn errorClass(errno: u16) types.ErrorClass {
    assert(errno != 0);
    assert(errno < 4096);
    const code = std.enums.fromInt(c.E, errno) orelse return .other;
    return switch (code) {
        .CANCELED => .canceled,
        .CONNRESET => .reset,
        .PIPE => .broken_pipe,
        .CONNREFUSED => .refused,
        .HOSTUNREACH, .NETUNREACH => .unreachable_host,
        .TIMEDOUT => .timed_out,
        .NOBUFS => .no_buffers,
        .NOMEM => .out_of_memory,
        .MFILE, .NFILE => .fd_limit,
        .ADDRNOTAVAIL => .address_unavailable,
        .ADDRINUSE => .address_in_use,
        .ACCES, .PERM => .access_denied,
        .OPNOTSUPP => .unsupported,
        .INVAL => .invalid,
        .IO => .io,
        else => .other,
    };
}

pub fn finishConnect(backend: *Kqueue, state: *OpState, result: i32) i32 {
    assert(result > -4096);
    _ = backend;
    // The dial's socket became the result, or was closed on failure.
    assert(state.fd == -1);
    return result;
}

pub fn datagramPeer(state: *const DatagramState) types.IpAddress {
    return state.peer;
}

// --- Submission and completion ---------------------------------------------

pub fn submit(backend: *Kqueue, user_data: u64, state: *OpState, operation: *const types.Operation) void {
    assert(state.status == .idle);
    assert(state.fd == -1);
    state.* = .{ .user_data = user_data, .operation = operation.* };
    backend.enqueue(state);
}

fn enqueue(backend: *Kqueue, state: *OpState) void {
    assert(state.status != .registered);
    assert(state.next == null);
    state.status = .queued;
    if (backend.queued_tail) |tail| {
        tail.next = state;
    } else {
        backend.queued_head = state;
    }
    backend.queued_tail = state;
}

pub fn cancel(backend: *Kqueue, target_user_data: u64, state: *OpState) void {
    assert(target_user_data != types.cancel_user_data);
    assert(state.user_data == target_user_data);
    var result: i32 = -errnoValue(.NOENT);
    switch (state.status) {
        // Still in the queue: the next attempt pass skips it.
        .queued => {
            state.status = .canceled;
            result = 0;
        },
        .registered => {
            backend.deregister(state);
            state.status = .idle;
            backend.finish(state, -errnoValue(.CANCELED), 0);
            result = 0;
        },
        .idle, .canceled => {},
    }
    backend.push(.{ .user_data = types.cancel_user_data, .result = result, .flags = 0 });
}

pub fn reap(backend: *Kqueue, completions: []types.Completion, wait_ns: ?u64) contract.ReapError!u32 {
    assert(backend.kqueue_fd >= 0);
    assert(completions.len >= 1);
    backend.attemptQueued();
    var spec: c.timespec = undefined;
    var timeout: ?*const c.timespec = null;
    if (backend.ready_len != 0 or wait_ns != null) {
        const ns = if (backend.ready_len != 0) 0 else wait_ns.?;
        spec = .{ .sec = @intCast(ns / std.time.ns_per_s), .nsec = @intCast(ns % std.time.ns_per_s) };
        timeout = &spec;
    }
    const count = c.kevent(backend.kqueue_fd, &backend.events, 0, &backend.events, events_max, timeout);
    if (count < 0) {
        if (c.errno(count) != .INTR) return error.Unexpected;
    } else {
        for (backend.events[0..@intCast(count)]) |*event| backend.onEvent(event);
    }
    return backend.collect(completions);
}

fn collect(backend: *Kqueue, completions: []types.Completion) u32 {
    assert(backend.ready_len <= backend.ready.len);
    assert(backend.ready_head < backend.ready.len);
    const count: u32 = @intCast(@min(completions.len, backend.ready_len));
    for (completions[0..count]) |*completion| {
        completion.* = backend.ready[backend.ready_head];
        backend.ready_head = @intCast((backend.ready_head + 1) % backend.ready.len);
    }
    backend.ready_len -= count;
    return count;
}

fn attemptQueued(backend: *Kqueue) void {
    assert(backend.kqueue_fd >= 0);
    var node = backend.queued_head;
    backend.queued_head = null;
    backend.queued_tail = null;
    // Bounded by the ops armed at once: each is queued at most once.
    while (node) |state| { // lint:unbounded-ok — walks a list of at most ops_max armed ops.
        node = state.next;
        state.next = null;
        if (state.status == .canceled) {
            backend.closeDial(state);
            state.status = .idle;
            backend.finish(state, -errnoValue(.CANCELED), 0);
            continue;
        }
        assert(state.status == .queued);
        backend.attempt(state);
    }
}

/// Readiness on one descriptor and filter: every op waiting there tries
/// again. One that would still block registers again, which re-creates the
/// registration for the rest of the chain.
fn onEvent(backend: *Kqueue, event: *const c.Kevent) void {
    const index = backend.waiters.find(event.udata).?;
    var node = backend.waiters.heads[index];
    backend.waiters.remove(index);
    assert(node != null);
    // Bounded by the ops armed at once: each waits in one chain.
    while (node) |state| { // lint:unbounded-ok — walks one chain of at most ops_max waiters.
        node = state.next_waiter;
        state.next_waiter = null;
        assert(state.status == .registered);
        if (event.flags & c.EV.ERROR != 0) {
            backend.closeDial(state);
            state.status = .idle;
            backend.finish(state, -@as(i32, @intCast(event.data)), 0);
            continue;
        }
        backend.attempt(state);
    }
}

/// Try the op's syscall once. It completes, or it waits on readiness.
fn attempt(backend: *Kqueue, state: *OpState) void {
    assert(state.status == .queued or state.status == .registered);
    assert(@as(types.Kind, state.operation) != .none);
    const outcome: Attempt = switch (state.operation) {
        .none => unreachable,
        .accept => |args| attemptAccept(args.listener),
        .connect => |args| attemptConnect(state, args.address),
        .recv => |args| attemptRecv(args.socket, args.buffer),
        .recv_select => |args| backend.attemptRecvSelect(args.socket),
        .send => |args| attemptSend(args.socket, args.bytes),
        .recv_from => |args| attemptRecvFrom(args.socket, args.buffer, @ptrCast(@alignCast(args.datagram))),
        .send_to => |*args| attemptSendTo(args.socket, args.bytes, &args.peer),
        .write => |args| attemptWrite(args.file, args.bytes),
        .wait => |args| attemptWait(@ptrCast(@alignCast(args.notifier))),
    };
    switch (outcome) {
        .done => |done| {
            state.status = .idle;
            backend.finish(state, done.result, done.flags);
        },
        .wait => |wait| backend.register(state, wait.fd, wait.filter),
    }
}

const Attempt = union(enum) {
    done: struct { result: i32, flags: u32 = 0 },
    wait: struct { fd: i32, filter: i16 },

    fn of(rc: isize) Attempt {
        if (rc >= 0) return .{ .done = .{ .result = @intCast(rc) } };
        return .{ .done = .{ .result = -errnoValue(c.errno(rc)) } };
    }
};

/// Wait for readiness. kqueue holds one registration per descriptor and
/// filter, so an op joining a descriptor others already wait on joins
/// their chain instead — many datagram receives on one socket, as io_uring
/// allows (the API is io_uring's, DESIGN.md §2).
fn register(backend: *Kqueue, state: *OpState, fd: i32, filter: i16) void {
    assert(fd >= 0);
    assert(filter == c.EVFILT.READ or filter == c.EVFILT.WRITE);
    assert(state.next_waiter == null);
    state.filter = filter;
    state.status = .registered;
    const key = waiterKey(fd, filter);
    if (backend.waiters.find(key)) |index| {
        var tail = backend.waiters.heads[index].?;
        var length: u32 = 0;
        while (tail.next_waiter) |next| : (length += 1) {
            assert(length < backend.ready.len);
            tail = next;
        }
        tail.next_waiter = state;
        return;
    }
    backend.waiters.insert(key, state);
    const change: c.Kevent = .{
        .ident = @intCast(fd),
        .filter = filter,
        .flags = c.EV.ADD | c.EV.ONESHOT,
        .fflags = 0,
        .data = 0,
        .udata = key,
    };
    const rc = c.kevent(backend.kqueue_fd, (&change)[0..1], 1, &backend.events, 0, null);
    if (rc < 0) {
        backend.waiters.remove(backend.waiters.find(key).?);
        backend.closeDial(state);
        state.status = .idle;
        backend.finish(state, -errnoValue(c.errno(rc)), 0);
    }
}

fn waiterKey(fd: i32, filter: i16) u64 {
    assert(fd >= 0);
    assert(filter == c.EVFILT.READ or filter == c.EVFILT.WRITE);
    return (@as(u64, @intCast(fd)) << 1) | @intFromBool(filter == c.EVFILT.WRITE);
}

/// Leave a chain. The registration goes only with its last waiter.
fn deregister(backend: *Kqueue, state: *OpState) void {
    assert(state.status == .registered);
    const fd = registeredFd(state);
    const index = backend.waiters.find(waiterKey(fd, state.filter)).?;
    const head = backend.waiters.heads[index].?;
    if (head != state) {
        unlinkWaiter(head, state);
    } else if (state.next_waiter) |next| {
        // The registration stays: its key names the chain, not the op.
        backend.waiters.heads[index] = next;
    } else {
        backend.waiters.remove(index);
        const change: c.Kevent = .{
            .ident = @intCast(fd),
            .filter = state.filter,
            .flags = c.EV.DELETE,
            .fflags = 0,
            .data = 0,
            .udata = 0,
        };
        // A chain in the table always has a live registration: events are
        // taken only in `reap`, which re-registers or finishes each waiter.
        // A failure means the fd was closed with an op armed on it — the
        // caller's bug, which the simulator also refuses.
        const rc = c.kevent(backend.kqueue_fd, (&change)[0..1], 1, &backend.events, 0, null);
        assert(rc == 0);
    }
    state.next_waiter = null;
    backend.closeDial(state);
}

fn unlinkWaiter(head: *OpState, state: *OpState) void {
    assert(head != state);
    var previous = head;
    var steps: u32 = 0;
    while (previous.next_waiter != state) : (steps += 1) {
        assert(steps < std.math.maxInt(u32));
        previous = previous.next_waiter.?;
    }
    previous.next_waiter = state.next_waiter;
}

/// Chains of ops waiting on one descriptor and filter, keyed by both:
/// open addressing over arrays sized at init to twice the completion
/// budget, so it never fills and never allocates (DESIGN.md §7).
const Waiters = struct {
    keys: []u64,
    heads: []?*OpState,
    mask: u64,

    const empty: u64 = std.math.maxInt(u64);

    fn init(allocator: std.mem.Allocator, entries: u32) error{OutOfMemory}!Waiters {
        assert(entries >= 1);
        const capacity = std.math.ceilPowerOfTwoAssert(u64, @as(u64, entries) * 2);
        const keys = try allocator.alloc(u64, capacity);
        errdefer allocator.free(keys);
        const heads = try allocator.alloc(?*OpState, capacity);
        @memset(keys, empty);
        @memset(heads, null);
        return .{ .keys = keys, .heads = heads, .mask = capacity - 1 };
    }

    fn deinit(waiters: *Waiters, allocator: std.mem.Allocator) void {
        allocator.free(waiters.heads);
        allocator.free(waiters.keys);
    }

    fn slotOf(waiters: *const Waiters, key: u64) u64 {
        assert(key != empty);
        return ((key *% 0x9e3779b97f4a7c15) >> 32) & waiters.mask;
    }

    fn find(waiters: *const Waiters, key: u64) ?usize {
        var slot = waiters.slotOf(key);
        for (0..waiters.keys.len) |_| {
            if (waiters.keys[slot] == empty) return null;
            if (waiters.keys[slot] == key) return slot;
            slot = (slot + 1) & waiters.mask;
        }
        return null;
    }

    fn insert(waiters: *Waiters, key: u64, head: *OpState) void {
        assert(waiters.find(key) == null);
        var slot = waiters.slotOf(key);
        for (0..waiters.keys.len) |_| {
            if (waiters.keys[slot] == empty) {
                waiters.keys[slot] = key;
                waiters.heads[slot] = head;
                return;
            }
            slot = (slot + 1) & waiters.mask;
        }
        unreachable; // Twice the completion budget: never full.
    }

    /// Backward-shift deletion: no tombstones, so `find` stays exact.
    fn remove(waiters: *Waiters, index: usize) void {
        assert(waiters.keys[index] != empty);
        var hole: u64 = index;
        var probe = (hole + 1) & waiters.mask;
        for (0..waiters.keys.len) |_| {
            if (waiters.keys[probe] == empty) break;
            const home = waiters.slotOf(waiters.keys[probe]);
            // Move the entry back unless its home lies cyclically in (hole, probe].
            if (((probe -% home) & waiters.mask) >= ((probe -% hole) & waiters.mask)) {
                waiters.keys[hole] = waiters.keys[probe];
                waiters.heads[hole] = waiters.heads[probe];
                hole = probe;
            }
            probe = (probe + 1) & waiters.mask;
        }
        waiters.keys[hole] = empty;
        waiters.heads[hole] = null;
    }
};

fn registeredFd(state: *const OpState) i32 {
    assert(state.status == .registered);
    assert(@as(types.Kind, state.operation) != .write);
    return switch (state.operation) {
        .none, .write => unreachable,
        .accept => |args| @backingInt(args.listener),
        .connect => state.fd,
        .recv => |args| @backingInt(args.socket),
        .recv_select => |args| @backingInt(args.socket),
        .send => |args| @backingInt(args.socket),
        .recv_from => |args| @backingInt(args.socket),
        .send_to => |args| @backingInt(args.socket),
        .wait => |args| @as(*NotifierState, @ptrCast(@alignCast(args.notifier))).read_fd,
    };
}

/// A dial that ends without handing its socket over closes it.
fn closeDial(backend: *Kqueue, state: *OpState) void {
    assert(state.fd >= -1);
    _ = backend;
    if (state.fd == -1) return;
    _ = c.close(state.fd);
    state.fd = -1;
}

fn finish(backend: *Kqueue, state: *OpState, result: i32, flags: u32) void {
    assert(result > -4096);
    assert(state.status == .idle);
    backend.push(.{ .user_data = state.user_data, .result = result, .flags = flags });
}

fn push(backend: *Kqueue, completion: types.Completion) void {
    assert(completion.result > -4096);
    assert(backend.ready_len < backend.ready.len);
    const tail = (backend.ready_head + backend.ready_len) % backend.ready.len;
    backend.ready[tail] = completion;
    backend.ready_len += 1;
}

fn errnoValue(code: c.E) i32 {
    assert(code != .SUCCESS);
    return @backingInt(code);
}

fn wouldBlock(rc: isize) bool {
    if (rc >= 0) return false;
    const code = c.errno(rc);
    return code == .AGAIN or code == .INTR;
}

// --- Attempts ---------------------------------------------------------------

fn attemptAccept(listener: types.Listener) Attempt {
    assert(@backingInt(listener) >= 0);
    const fd = @backingInt(listener);
    const rc = c.accept(fd, null, null);
    if (rc < 0) {
        const code = c.errno(rc);
        // A connection reset before it was accepted is no event to report.
        if (code == .AGAIN or code == .INTR or code == .CONNABORTED) {
            return .{ .wait = .{ .fd = fd, .filter = c.EVFILT.READ } };
        }
        return .{ .done = .{ .result = -errnoValue(code) } };
    }
    prepareSocket(rc) catch {
        _ = c.close(rc);
        return .{ .done = .{ .result = -errnoValue(.NOMEM) } };
    };
    return .{ .done = .{ .result = rc } };
}

fn attemptConnect(state: *OpState, address: *const types.Address) Attempt {
    assert(address.* == .unix or address.ip.getPort() != 0);
    assert(state.fd >= -1);
    if (state.fd != -1) return connectResult(state);
    var storage: Addresses.Storage = undefined;
    const length = Addresses.fromAddress(address, &storage) catch {
        return .{ .done = .{ .result = -errnoValue(.NAMETOOLONG) } };
    };
    const fd = c.socket(Addresses.familyOf(address), c.SOCK.STREAM, 0);
    if (fd < 0) return .{ .done = .{ .result = -errnoValue(c.errno(fd)) } };
    prepareSocket(fd) catch {
        _ = c.close(fd);
        return .{ .done = .{ .result = -errnoValue(.NOMEM) } };
    };
    const rc = c.connect(fd, &storage.any, length);
    if (rc == 0) return .{ .done = .{ .result = fd } };
    const code = c.errno(rc);
    if (code == .INPROGRESS or code == .INTR) {
        state.fd = fd;
        return .{ .wait = .{ .fd = fd, .filter = c.EVFILT.WRITE } };
    }
    _ = c.close(fd);
    return .{ .done = .{ .result = -errnoValue(code) } };
}

fn connectResult(state: *OpState) Attempt {
    assert(state.fd >= 0);
    const fd = state.fd;
    var code: i32 = 0;
    var length: c.socklen_t = @sizeOf(i32);
    const rc = c.getsockopt(fd, c.SOL.SOCKET, c.SO.ERROR, &code, &length);
    if (rc != 0) code = @backingInt(c.errno(rc));
    if (code != 0) {
        _ = c.close(fd);
        state.fd = -1;
        return .{ .done = .{ .result = -code } };
    }
    state.fd = -1;
    return .{ .done = .{ .result = fd } };
}

fn attemptRecv(socket: types.Socket, buffer: []u8) Attempt {
    assert(buffer.len >= 1);
    assert(@backingInt(socket) >= 0);
    const fd = @backingInt(socket);
    const rc = c.recv(fd, buffer.ptr, buffer.len, 0);
    if (wouldBlock(rc)) return .{ .wait = .{ .fd = fd, .filter = c.EVFILT.READ } };
    return Attempt.of(rc);
}

/// io_uring binds a provided buffer only when data arrives, and reports an
/// empty group then. A peek finds out whether data is there before a buffer
/// is taken, so the emulation does the same.
fn attemptRecvSelect(backend: *Kqueue, socket: types.Socket) Attempt {
    assert(@backingInt(socket) >= 0);
    assert(backend.buffer_free.len >= 1);
    const fd = @backingInt(socket);
    var probe: [1]u8 = undefined;
    const peeked = c.recv(fd, &probe, 1, c.MSG.PEEK);
    if (wouldBlock(peeked)) return .{ .wait = .{ .fd = fd, .filter = c.EVFILT.READ } };
    if (peeked <= 0) return Attempt.of(peeked);
    if (backend.buffer_free_len == 0) return .{ .done = .{ .result = -errnoValue(.NOBUFS) } };
    backend.buffer_free_len -= 1;
    const id = backend.buffer_free[backend.buffer_free_len];
    const buffer = backend.bufferSlice(id);
    const rc = c.recv(fd, buffer.ptr, buffer.len, 0);
    if (rc <= 0) {
        // No bytes, no consumption: the buffer goes back first.
        backend.bufferReturn(id);
        if (wouldBlock(rc)) return .{ .wait = .{ .fd = fd, .filter = c.EVFILT.READ } };
        return Attempt.of(rc);
    }
    const flags = types.Completion.flag_buffer | (@as(u32, id) << types.Completion.buffer_shift);
    return .{ .done = .{ .result = @intCast(rc), .flags = flags } };
}

fn attemptSend(socket: types.Socket, bytes: []const u8) Attempt {
    assert(bytes.len >= 1);
    assert(@backingInt(socket) >= 0);
    const fd = @backingInt(socket);
    const rc = c.send(fd, bytes.ptr, bytes.len, 0);
    if (wouldBlock(rc)) return .{ .wait = .{ .fd = fd, .filter = c.EVFILT.WRITE } };
    return Attempt.of(rc);
}

fn attemptRecvFrom(socket: types.UdpSocket, buffer: []u8, datagram: *DatagramState) Attempt {
    assert(buffer.len >= 1);
    assert(@backingInt(socket) >= 0);
    const fd = @backingInt(socket);
    var storage: Addresses.Storage = undefined;
    var length: c.socklen_t = @sizeOf(Addresses.Storage);
    const rc = c.recvfrom(fd, buffer.ptr, buffer.len, 0, &storage.any, &length);
    if (wouldBlock(rc)) return .{ .wait = .{ .fd = fd, .filter = c.EVFILT.READ } };
    if (rc >= 0) datagram.peer = Addresses.toIp(&storage);
    return Attempt.of(rc);
}

fn attemptSendTo(socket: types.UdpSocket, bytes: []const u8, peer: *const types.IpAddress) Attempt {
    assert(@backingInt(socket) >= 0);
    assert(peer.getPort() != 0);
    const fd = @backingInt(socket);
    var storage: Addresses.Storage = undefined;
    const length = Addresses.fromIp(peer, &storage);
    const rc = c.sendto(fd, bytes.ptr, bytes.len, 0, &storage.any, length);
    if (wouldBlock(rc)) return .{ .wait = .{ .fd = fd, .filter = c.EVFILT.WRITE } };
    return Attempt.of(rc);
}

/// A blocking write: acceptable on a development backend (DESIGN.md §9).
fn attemptWrite(file: types.File, bytes: []const u8) Attempt {
    assert(bytes.len >= 1);
    assert(@backingInt(file) >= 0);
    return Attempt.of(c.write(@backingInt(file), bytes.ptr, bytes.len));
}

fn attemptWait(notifier: *NotifierState) Attempt {
    assert(notifier.read_fd >= 0);
    assert(notifier.write_fd >= 0);
    var drained: u32 = 0;
    var buffer: [64]u8 = undefined;
    while (drained < wait_drain_reads_max) : (drained += 1) {
        const rc = c.read(notifier.read_fd, &buffer, buffer.len);
        if (rc > 0) continue;
        if (wouldBlock(rc) and drained == 0) {
            return .{ .wait = .{ .fd = notifier.read_fd, .filter = c.EVFILT.READ } };
        }
        break;
    }
    return .{ .done = .{ .result = 0 } };
}

// --- Buffer group and notifiers --------------------------------------------

pub fn bufferSlice(backend: *Kqueue, buffer_id: u16) []u8 {
    assert(backend.buffer_bytes >= 1);
    assert(buffer_id < backend.buffer_free.len);
    return backend.buffer_slab[@as(usize, buffer_id) * backend.buffer_bytes ..][0..backend.buffer_bytes];
}

pub fn bufferReturn(backend: *Kqueue, buffer_id: u16) void {
    assert(buffer_id < backend.buffer_free.len);
    assert(backend.buffer_free_len < backend.buffer_free.len);
    backend.buffer_free[backend.buffer_free_len] = buffer_id;
    backend.buffer_free_len += 1;
}

pub fn notifierInit(backend: *Kqueue, state: *NotifierState) contract.NotifierError!void {
    assert(backend.kqueue_fd >= 0);
    assert(state.read_fd == -1);
    var fds: [2]c.fd_t = undefined;
    if (c.pipe(&fds) != 0) {
        backend.recordErrno();
        return error.SystemResources;
    }
    for (fds) |fd| {
        setNonblocking(fd) catch {
            backend.recordErrno();
            _ = c.close(fds[0]);
            _ = c.close(fds[1]);
            return error.Unexpected;
        };
    }
    state.* = .{ .read_fd = fds[0], .write_fd = fds[1] };
}

pub fn notifierDeinit(backend: *Kqueue, state: *NotifierState) void {
    assert(backend.kqueue_fd >= 0);
    assert(state.read_fd >= 0);
    closeFd(state.read_fd);
    closeFd(state.write_fd);
    state.* = .{};
}

/// `write(2)` is async-signal-safe; a full pipe already holds a wakeup.
/// Called from signal handlers, so it asserts nothing (see IoUring.zig).
pub fn notify(state: *NotifierState) void {
    const byte: [1]u8 = .{1};
    _ = c.write(state.write_fd, &byte, 1);
}

// --- Synchronous socket calls ----------------------------------------------

fn setNonblocking(fd: i32) error{Unexpected}!void {
    assert(fd >= 0);
    const flags = c.fcntl(fd, c.F.GETFL);
    if (flags < 0) return error.Unexpected;
    const nonblock: u32 = @bitCast(c.O{ .NONBLOCK = true });
    if (c.fcntl(fd, c.F.SETFL, flags | @as(c_int, @bitCast(nonblock))) < 0) return error.Unexpected;
    if (c.fcntl(fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC)) < 0) return error.Unexpected;
}

/// Non-blocking, close-on-exec, and no SIGPIPE: Darwin has no
/// `MSG_NOSIGNAL`, so the socket carries it.
fn prepareSocket(fd: i32) error{Unexpected}!void {
    assert(fd >= 0);
    try setNonblocking(fd);
    try setFlag(fd, c.SOL.SOCKET, c.SO.NOSIGPIPE);
}

fn setFlag(fd: i32, level: i32, option: u32) error{Unexpected}!void {
    assert(fd >= 0);
    assert(level >= 0);
    const one: i32 = 1;
    if (c.setsockopt(fd, level, option, &one, @sizeOf(i32)) != 0) return error.Unexpected;
}

pub fn listen(backend: *Kqueue, address: *const types.Address, options: types.ListenOptions) types.ListenError!types.Listener {
    assert(backend.kqueue_fd >= 0);
    assert(options.backlog >= 1);
    var storage: Addresses.Storage = undefined;
    const length = try Addresses.fromAddress(address, &storage);
    const fd = try backend.openSocket(Addresses.familyOf(address), c.SOCK.STREAM);
    errdefer closeFd(fd);
    prepareSocket(fd) catch return backend.unexpected();
    if (address.* == .ip) {
        setFlag(fd, c.SOL.SOCKET, c.SO.REUSEADDR) catch return backend.unexpected();
        if (options.reuse_port) setFlag(fd, c.SOL.SOCKET, c.SO.REUSEPORT) catch return backend.unexpected();
    }
    if (c.bind(fd, &storage.any, length) != 0) return backend.bindError(c.errno(-1));
    if (c.listen(fd, options.backlog) != 0) return backend.bindError(c.errno(-1));
    return @fromBackingInt(fd);
}

/// The errno of the last failed synchronous call: what the named error
/// left out (docs/TIGER_STYLE.md, All errors handled).
pub fn lastErrno(backend: *const Kqueue) u16 {
    assert(backend.kqueue_fd >= 0);
    return backend.sync_errno;
}

/// Record libc's errno, read right after the call that failed.
fn recordErrno(backend: *Kqueue) void {
    const code = c.errno(-1);
    assert(code != .SUCCESS);
    backend.sync_errno = @backingInt(code);
}

fn unexpected(backend: *Kqueue) error{Unexpected} {
    backend.recordErrno();
    return error.Unexpected;
}

fn bindError(backend: *Kqueue, code: c.E) types.ListenError {
    backend.sync_errno = @backingInt(code);
    assert(code != .SUCCESS);
    return switch (code) {
        .ADDRINUSE => error.AddressInUse,
        .ADDRNOTAVAIL => error.AddressUnavailable,
        .ACCES, .PERM => error.AccessDenied,
        // A unix path whose directory does not exist.
        .NOENT, .NOTDIR => error.AddressUnavailable,
        .AFNOSUPPORT => error.AddressFamilyUnsupported,
        .NOMEM, .NOBUFS, .MFILE, .NFILE => error.SystemResources,
        else => error.Unexpected,
    };
}

fn openSocket(backend: *Kqueue, family: u32, kind: u32) types.ListenError!i32 {
    assert(family == c.AF.INET or family == c.AF.INET6 or family == c.AF.UNIX);
    assert(kind == c.SOCK.STREAM or kind == c.SOCK.DGRAM);
    const fd = c.socket(family, kind, 0);
    if (fd < 0) return backend.bindError(c.errno(fd));
    return fd;
}

/// EBADF would be a double close: a reused descriptor closed under someone
/// else.
fn closeFd(fd: i32) void {
    assert(fd >= 0);
    const code = c.errno(c.close(fd));
    assert(code != .BADF);
}

pub fn listenerAddress(backend: *Kqueue, listener: types.Listener) types.IpAddress {
    assert(backend.kqueue_fd >= 0);
    assert(@backingInt(listener) >= 0);
    return socketName(@backingInt(listener), .local);
}

pub fn closeListener(backend: *Kqueue, listener: types.Listener) void {
    assert(backend.kqueue_fd >= 0);
    assert(@backingInt(listener) >= 0);
    closeFd(@backingInt(listener));
}

pub fn udpBind(backend: *Kqueue, address: *const types.IpAddress) types.ListenError!types.UdpSocket {
    assert(backend.kqueue_fd >= 0);
    assert(Addresses.familyOfIp(address) != c.AF.UNIX);
    var storage: Addresses.Storage = undefined;
    const length = Addresses.fromIp(address, &storage);
    const fd = try backend.openSocket(Addresses.familyOfIp(address), c.SOCK.DGRAM);
    errdefer closeFd(fd);
    setNonblocking(fd) catch return backend.unexpected();
    if (c.bind(fd, &storage.any, length) != 0) return backend.bindError(c.errno(-1));
    return @fromBackingInt(fd);
}

pub fn udpAddress(backend: *Kqueue, socket: types.UdpSocket) types.IpAddress {
    assert(backend.kqueue_fd >= 0);
    assert(@backingInt(socket) >= 0);
    return socketName(@backingInt(socket), .local);
}

/// Darwin has no UDP GSO: one datagram per send (DESIGN.md §9).
pub fn udpSegmentsMax(backend: *Kqueue, socket: types.UdpSocket) u16 {
    assert(backend.kqueue_fd >= 0);
    assert(@backingInt(socket) >= 0);
    return 1;
}

pub fn closeUdp(backend: *Kqueue, socket: types.UdpSocket) void {
    assert(backend.kqueue_fd >= 0);
    assert(@backingInt(socket) >= 0);
    closeFd(@backingInt(socket));
}

pub fn close(backend: *Kqueue, socket: types.Socket) void {
    assert(backend.kqueue_fd >= 0);
    assert(@backingInt(socket) >= 0);
    closeFd(@backingInt(socket));
}

pub fn shutdown(backend: *Kqueue, socket: types.Socket, how: types.ShutdownHow) void {
    assert(@backingInt(socket) >= 0);
    _ = backend;
    const mode: c_int = switch (how) {
        .read => c.SHUT.RD,
        .write => c.SHUT.WR,
        .both => c.SHUT.RDWR,
    };
    // ENOTCONN is benign: a peer that already left needs no shutdown.
    // Darwin also answers EINVAL once the peer has reset the connection.
    // Anything else (EBADF, ENOTSOCK) is a handle the caller got wrong.
    const code = c.errno(c.shutdown(@backingInt(socket), mode));
    assert(code == .SUCCESS or code == .NOTCONN or code == .INVAL);
}

pub fn setNodelay(backend: *Kqueue, socket: types.Socket) types.SetOptionError!void {
    assert(backend.kqueue_fd >= 0);
    assert(@backingInt(socket) >= 0);
    setFlag(@backingInt(socket), c.IPPROTO.TCP, c.TCP.NODELAY) catch return backend.unexpected();
}

pub fn setLingerRst(backend: *Kqueue, socket: types.Socket) types.SetOptionError!void {
    assert(backend.kqueue_fd >= 0);
    assert(@backingInt(socket) >= 0);
    const linger: c.linger = .{ .onoff = 1, .linger = 0 };
    const rc = c.setsockopt(@backingInt(socket), c.SOL.SOCKET, c.SO.LINGER, &linger, @sizeOf(c.linger));
    if (rc != 0) return backend.unexpected();
}

pub fn peerAddress(backend: *Kqueue, socket: types.Socket) types.IpAddress {
    assert(backend.kqueue_fd >= 0);
    assert(@backingInt(socket) >= 0);
    return socketName(@backingInt(socket), .peer);
}

pub fn localAddress(backend: *Kqueue, socket: types.Socket) types.IpAddress {
    assert(backend.kqueue_fd >= 0);
    assert(@backingInt(socket) >= 0);
    return socketName(@backingInt(socket), .local);
}

fn socketName(fd: i32, comptime side: enum { local, peer }) types.IpAddress {
    assert(fd >= 0);
    var storage: Addresses.Storage = undefined;
    var length: c.socklen_t = @sizeOf(Addresses.Storage);
    const rc = switch (side) {
        .local => c.getsockname(fd, &storage.any, &length),
        .peer => c.getpeername(fd, &storage.any, &length),
    };
    if (rc != 0) {
        // A peer that left (ENOTCONN) has no address; a bad handle is a bug.
        const code = c.errno(rc);
        assert(code != .BADF and code != .NOTSOCK);
        return sockaddr.unspecified;
    }
    return Addresses.toIp(&storage);
}

// --- Test hooks -------------------------------------------------------------

/// A real temporary file opened for appending, for conformance tests.
pub fn testFileCreate(backend: *Kqueue, path: [*:0]const u8) error{SystemResources}!types.File {
    _ = backend;
    const fd = c.open(path, .{ .ACCMODE = .RDWR, .CREAT = true, .TRUNC = true, .APPEND = true }, @as(c.mode_t, 0o600));
    if (fd < 0) return error.SystemResources;
    return @fromBackingInt(fd);
}

pub fn testFileRead(backend: *Kqueue, file: types.File, buffer: []u8) []const u8 {
    _ = backend;
    const rc = c.pread(@backingInt(file), buffer.ptr, buffer.len, 0);
    if (rc < 0) return &.{};
    return buffer[0..@intCast(rc)];
}

/// Remove a unix socket file, as a caller's startup cleanup does.
pub fn testUnlink(backend: *Kqueue, path: [*:0]const u8) void {
    _ = backend;
    _ = c.unlink(path);
}

pub fn testFileClose(backend: *Kqueue, file: types.File, path: [*:0]const u8) void {
    _ = backend;
    _ = c.close(@backingInt(file));
    _ = c.unlink(path);
}
