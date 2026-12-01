//! The production backend: one io_uring per loop (DESIGN.md §8). It
//! defines the API together with the simulator.
//!
//! Setup is `SINGLE_ISSUER | DEFER_TASKRUN | COOP_TASKRUN | SUBMIT_ALL`
//! with an explicit `CQSIZE`; a kernel older than 6.1 refuses those flags
//! and init reports `KernelTooOld` (6.1 is the baseline, CLAUDE.md). Every
//! wait is one `io_uring_enter` with `IORING_ENTER_EXT_ARG`, so timers —
//! which live in the generic layer — never cost an SQE. Sockets stay
//! blocking: the kernel tries every network op non-blocking first and arms
//! internal poll itself (observed in io_uring/net.c and poll.c, 7.4-rc4).

const builtin = @import("builtin");
const std = @import("std");

const contract = @import("../contract.zig");
const sockaddr = @import("sockaddr.zig");
const types = @import("../types.zig");

const assert = std.debug.assert;
const linux = std.os.linux;
const Ring = linux.IoUring;
const Addresses = sockaddr.Addresses(linux);

comptime {
    assert(builtin.os.tag == .linux);
    // Completions are copied straight out of the CQ ring.
    assert(@sizeOf(types.Completion) == @sizeOf(linux.io_uring_cqe));
    assert(@offsetOf(types.Completion, "user_data") == @offsetOf(linux.io_uring_cqe, "user_data"));
    assert(@offsetOf(types.Completion, "result") == @offsetOf(linux.io_uring_cqe, "res"));
    assert(@offsetOf(types.Completion, "flags") == @offsetOf(linux.io_uring_cqe, "flags"));
    assert(types.Completion.flag_buffer == linux.IORING_CQE_F_BUFFER);
    assert(types.Completion.buffer_shift == linux.IORING_CQE_BUFFER_SHIFT);
}

const IoUring = @This();

pub const name = "io_uring";
pub const authority: contract.Authority = .defining;
pub const unix_path_bytes_max: u32 = Addresses.unix_path_bytes_max;

pub const Options = struct {};

pub const InitError = error{
    OutOfMemory,
    /// The ring was refused: a seccomp profile (Docker, containerd and so
    /// Kubernetes RuntimeDefault block io_uring) or
    /// `kernel.io_uring_disabled`.
    PermissionDenied,
    /// No io_uring syscall at all: an old kernel or a sandbox like gVisor.
    Unsupported,
    /// The kernel refused the memory: often `RLIMIT_MEMLOCK`, which kernels
    /// 6.14 through 7.2 charged ring and buffer-ring memory to (documented:
    /// the 7.3 fix's commit message, marked for stable).
    SystemResources,
    /// The setup flags, a required feature or a required opcode is missing:
    /// a kernel older than 6.1.
    KernelTooOld,
    /// The budget needs a completion queue larger than the kernel's cap.
    BudgetExceedsRing,
    Unexpected,
};

/// A dial's socket, created at submit, until its completion hands it over;
/// below -1 it carries the errno of a socket that could not be created.
pub const OpState = struct {
    fd: i32 = -1,
};

pub const DatagramState = struct {
    header: Header = undefined,
    iov: Iov = undefined,
    address: Addresses.Storage = undefined,
    control: SegmentControl = undefined,

    const Header = extern union { recv: linux.msghdr, send: linux.msghdr_const };
    const Iov = extern union { recv: std.posix.iovec, send: std.posix.iovec_const };
};

pub const NotifierState = struct {
    fd: i32 = -1,
    /// Where the eventfd read lands.
    value: u64 = 0,
};

/// UDP GSO's control message, laid out as the kernel reads it on a 64-bit
/// target: `cmsghdr` then the `u16` segment size, padded to `CMSG_SPACE`.
const SegmentControl = extern struct {
    len: usize,
    level: i32,
    kind: i32,
    segment: u16,
    padding: [6]u8 = @splat(0),

    const length: usize = @offsetOf(SegmentControl, "segment") + @sizeOf(u16);
};

comptime {
    assert(@sizeOf(usize) == 8);
    assert(@sizeOf(SegmentControl) == 24);
    assert(SegmentControl.length == 18);
}

/// The kernel's largest completion queue (`IORING_MAX_CQ_ENTRIES`).
/// (documented: io_uring_setup(2), IORING_MAX_CQ_ENTRIES)
const completion_entries_cap: u32 = 65536;
const buffer_group_id: u16 = 0;
const flags_modern: u32 = linux.IORING_SETUP_SINGLE_ISSUER | linux.IORING_SETUP_DEFER_TASKRUN |
    linux.IORING_SETUP_COOP_TASKRUN | linux.IORING_SETUP_SUBMIT_ALL;

const required_ops = [_]linux.IORING_OP{
    .NOP,     .ACCEPT, .CONNECT, .RECV,         .SEND, .RECVMSG,
    .SENDMSG, .READ,   .WRITE,   .ASYNC_CANCEL,
};

ring: Ring,
/// One address slot per SQE: a dial's `sockaddr` lives in its SQE's slot
/// until the kernel consumes the SQE, which copies it.
connect_addresses: []Addresses.Storage,
buffer_ring: ?*align(std.heap.page_size_min) linux.io_uring_buf_ring,
buffer_slab: []u8,
buffer_bytes: u32,
buffer_count: u16,
buffer_mask: u16,
/// The errno behind the last synchronous call that failed (`lastErrno`).
sync_errno: u16,
/// Tests only: the most SQEs the next enter hands the kernel, and without
/// waiting — what a kernel that cannot allocate a request partway does
/// (`reap`). Null hands it all of them.
submit_limit: if (builtin.is_test) ?u32 else void,

pub fn init(backend: *IoUring, allocator: std.mem.Allocator, config: contract.Config(Options)) InitError!void {
    assert(config.submission_entries >= 1);
    assert(std.math.isPowerOfTwo(config.submission_entries));
    // Checked before rounding, which asserts on a count past 2^31.
    if (config.completion_entries > completion_entries_cap) return error.BudgetExceedsRing;
    const cq_entries = @max(std.math.ceilPowerOfTwoAssert(u32, @max(config.completion_entries, 1)), config.submission_entries);
    if (cq_entries > completion_entries_cap) return error.BudgetExceedsRing;
    backend.* = .{
        .ring = try setupRing(config.submission_entries, cq_entries),
        .connect_addresses = &.{},
        .buffer_ring = null,
        .buffer_slab = &.{},
        .buffer_bytes = config.buffer_bytes,
        .buffer_count = config.buffer_count,
        .buffer_mask = 0,
        .sync_errno = 0,
        .submit_limit = if (builtin.is_test) null else {},
    };
    errdefer backend.ring.deinit();
    try backend.checkKernel();
    backend.connect_addresses = try allocator.alloc(Addresses.Storage, backend.ring.sq.sqes.len);
    errdefer allocator.free(backend.connect_addresses);
    if (config.buffer_count != 0) try backend.initBufferGroup(allocator);
}

/// No fallback to a plain ring: without `DEFER_TASKRUN` completions are
/// posted by signalled task work, a different ring from the one every gate
/// measured (DESIGN.md §11).
fn setupRing(entries: u16, cq_entries: u32) InitError!Ring {
    assert(entries >= 1);
    assert(cq_entries >= entries);
    var params = std.mem.zeroInit(linux.io_uring_params, .{
        .flags = flags_modern | linux.IORING_SETUP_CQSIZE,
        .cq_entries = cq_entries,
    });
    return Ring.init_params(entries, &params) catch |err| switch (err) {
        // Documented: io_uring_setup(2) answers EINVAL for an unknown flag.
        error.ArgumentsInvalid => error.KernelTooOld,
        error.PermissionDenied => error.PermissionDenied,
        error.SystemOutdated => error.Unsupported,
        error.SystemResources => error.SystemResources,
        error.ProcessFdQuotaExceeded, error.SystemFdQuotaExceeded => error.SystemResources,
        else => error.Unexpected,
    };
}

/// Features and opcodes are probed, never inferred from the kernel version:
/// distribution kernels backport selectively.
fn checkKernel(backend: *IoUring) InitError!void {
    assert(backend.ring.fd >= 0);
    assert(backend.ring.sq.sqes.len >= 1);
    const features = backend.ring.features;
    if (features & linux.IORING_FEAT_EXT_ARG == 0) return error.KernelTooOld;
    if (features & linux.IORING_FEAT_NODROP == 0) return error.KernelTooOld;
    const probe = backend.ring.get_probe() catch return error.KernelTooOld;
    for (required_ops) |op| {
        if (!probe.is_supported(op)) return error.KernelTooOld;
    }
}

fn initBufferGroup(backend: *IoUring, allocator: std.mem.Allocator) InitError!void {
    assert(backend.buffer_bytes >= 1);
    const count = backend.buffer_count;
    assert(count >= 1);
    backend.buffer_slab = try allocator.alloc(u8, @as(usize, count) * backend.buffer_bytes);
    errdefer allocator.free(backend.buffer_slab);
    const entries = ringEntries(count);
    const ring = Ring.setup_buf_ring(backend.ring.fd, entries, buffer_group_id, .{ .inc = false }) catch |err| switch (err) {
        // Documented: io_uring_register(2) answers EINVAL for an unknown
        // opcode; ring-mapped provided buffers arrived in 5.19.
        error.ArgumentsInvalid => return error.KernelTooOld,
        // Pinning the ring's pages, against RLIMIT_MEMLOCK on 6.14–7.2.
        else => return error.SystemResources,
    };
    backend.buffer_ring = ring;
    backend.buffer_mask = Ring.buf_ring_mask(entries);
    for (0..count) |index| {
        const id: u16 = @intCast(index);
        Ring.buf_ring_add(ring, backend.bufferSlice(id), id, backend.buffer_mask, id);
    }
    Ring.buf_ring_advance(ring, count);
}

/// A buffer ring's size is a power of two; it holds `count` buffers.
fn ringEntries(count: u16) u16 {
    assert(count >= 1);
    assert(count <= types.buffer_count_max);
    return std.math.ceilPowerOfTwoAssert(u16, count);
}

pub fn deinit(backend: *IoUring, allocator: std.mem.Allocator) void {
    assert(backend.ring.fd >= 0);
    assert(backend.connect_addresses.len == backend.ring.sq.sqes.len);
    if (backend.buffer_ring) |ring| {
        Ring.free_buf_ring(backend.ring.fd, ring, ringEntries(backend.buffer_count), buffer_group_id);
        allocator.free(backend.buffer_slab);
    }
    allocator.free(backend.connect_addresses);
    backend.ring.deinit();
    backend.* = undefined;
}

pub fn nowNs(backend: *IoUring) u64 {
    assert(backend.ring.fd >= 0);
    var spec: linux.timespec = undefined;
    const rc = linux.clock_gettime(.MONOTONIC, &spec);
    assert(linux.errno(rc) == .SUCCESS);
    return @as(u64, @intCast(spec.sec)) * std.time.ns_per_s + @as(u64, @intCast(spec.nsec));
}

pub fn errorClass(errno: u16) types.ErrorClass {
    assert(errno != 0);
    assert(errno < 4096);
    const code = std.enums.fromInt(linux.E, errno) orelse return .other;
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
        .IO => .io,
        .INVAL => .invalid,
        else => .other,
    };
}

/// A connect's CQE carries 0 on success: the socket is the one created at
/// submit. A failed dial closes it.
pub fn finishConnect(backend: *IoUring, state: *OpState, result: i32) i32 {
    assert(result > -4096);
    _ = backend;
    const fd = state.fd;
    state.fd = -1;
    if (fd < -1) return fd + 1;
    assert(fd >= 0);
    if (result < 0) {
        closeFd(fd);
        return result;
    }
    return fd;
}

pub fn datagramPeer(state: *const DatagramState) types.IpAddress {
    assert(state.header.recv.namelen <= @sizeOf(Addresses.Storage));
    assert(state.header.recv.iovlen == 1);
    return Addresses.toIp(&state.address);
}

// --- Submission and completion ---------------------------------------------

pub fn submit(backend: *IoUring, user_data: u64, state: *OpState, operation: *const types.Operation) void {
    assert(user_data != types.cancel_user_data);
    assert(@as(types.Kind, operation.*) != .none);
    const sqe = backend.getSqe();
    switch (operation.*) {
        .none => unreachable,
        .accept => |args| sqe.prep_accept(@backingInt(args.listener), null, null, linux.SOCK.CLOEXEC),
        .connect => |args| backend.prepConnect(sqe, state, args.address),
        .recv => |args| sqe.prep_recv(@backingInt(args.socket), args.buffer, 0),
        .recv_select => |args| {
            assert(backend.buffer_ring != null);
            sqe.prep_rw(.RECV, @backingInt(args.socket), 0, backend.buffer_bytes, 0);
            sqe.flags |= linux.IOSQE_BUFFER_SELECT;
            sqe.buf_index = buffer_group_id;
        },
        .send => |args| sqe.prep_send(@backingInt(args.socket), args.bytes, linux.MSG.NOSIGNAL),
        .recv_from => |*args| prepRecvFrom(sqe, args.socket, args.buffer, @ptrCast(@alignCast(args.datagram))),
        .send_to => |*args| prepSendTo(sqe, args, @ptrCast(@alignCast(args.datagram))),
        // Offset -1: the file position, which `O_APPEND` keeps at the end.
        .write => |args| sqe.prep_write(@backingInt(args.file), args.bytes, std.math.maxInt(u64)),
        .wait => |args| {
            const notifier: *NotifierState = @ptrCast(@alignCast(args.notifier));
            sqe.prep_read(notifier.fd, std.mem.asBytes(&notifier.value), std.math.maxInt(u64));
        },
    }
    sqe.user_data = user_data;
}

pub fn cancel(backend: *IoUring, target_user_data: u64, state: *OpState) void {
    assert(target_user_data != types.cancel_user_data);
    assert(target_user_data != 0);
    _ = state;
    const sqe = backend.getSqe();
    sqe.prep_cancel(target_user_data, 0);
    sqe.user_data = types.cancel_user_data;
}

/// The next SQE, flushing the queue inline when it is full: a submit-only
/// enter runs no callbacks, so it is safe from inside one.
fn getSqe(backend: *IoUring) *linux.io_uring_sqe {
    assert(backend.ring.fd >= 0);
    assert(backend.ring.sq.sqes.len >= 1);
    if (backend.ring.get_sqe()) |sqe| return sqe else |_| {}
    var attempt: u32 = 0;
    while (attempt < 8) : (attempt += 1) {
        _ = backend.ring.submit() catch |err| switch (err) {
            error.SignalInterrupt => continue,
            else => @panic("zev io_uring: a full submission queue could not be flushed"),
        };
        if (backend.ring.get_sqe()) |sqe| return sqe else |_| {}
    }
    @panic("zev io_uring: the submission queue stayed full after a flush");
}

fn prepConnect(backend: *IoUring, sqe: *linux.io_uring_sqe, state: *OpState, address: *const types.Address) void {
    assert(state.fd == -1);
    const slot = @divExact(@intFromPtr(sqe) - @intFromPtr(backend.ring.sq.sqes.ptr), @sizeOf(linux.io_uring_sqe));
    assert(slot < backend.connect_addresses.len);
    const storage = &backend.connect_addresses[slot];
    const length = Addresses.fromAddress(address, storage) catch {
        state.fd = -1 - @as(i32, @backingInt(linux.E.NAMETOOLONG));
        return sqe.prep_nop();
    };
    const rc = linux.socket(Addresses.familyOf(address), linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);
    const code = linux.errno(rc);
    if (code != .SUCCESS) {
        // Delivered through the NOP's completion, never inline (§3).
        state.fd = -1 - @as(i32, @backingInt(code));
        return sqe.prep_nop();
    }
    state.fd = @intCast(rc);
    sqe.prep_connect(state.fd, &storage.any, length);
}

fn prepRecvFrom(sqe: *linux.io_uring_sqe, socket: types.UdpSocket, buffer: []u8, state: *DatagramState) void {
    assert(buffer.len >= 1);
    assert(@backingInt(socket) >= 0);
    state.iov = .{ .recv = .{ .base = buffer.ptr, .len = buffer.len } };
    state.header = .{ .recv = .{
        .name = &state.address.any,
        .namelen = @sizeOf(Addresses.Storage),
        .iov = @ptrCast(&state.iov.recv),
        .iovlen = 1,
        .control = null,
        .controllen = 0,
        .flags = 0,
    } };
    sqe.prep_recvmsg(@backingInt(socket), &state.header.recv, 0);
}

fn prepSendTo(sqe: *linux.io_uring_sqe, args: *const @FieldType(types.Operation, "send_to"), state: *DatagramState) void {
    assert(@backingInt(args.socket) >= 0);
    assert(args.segment_bytes == 0 or args.bytes.len >= 1);
    const length = Addresses.fromIp(&args.peer, &state.address);
    state.iov = .{ .send = .{ .base = args.bytes.ptr, .len = args.bytes.len } };
    var control: ?*const anyopaque = null;
    var control_len: usize = 0;
    if (args.segment_bytes != 0) {
        state.control = .{
            .len = SegmentControl.length,
            .level = linux.IPPROTO.UDP,
            .kind = linux.UDP.SEGMENT,
            .segment = args.segment_bytes,
        };
        control = &state.control;
        control_len = @sizeOf(SegmentControl);
    }
    state.header = .{ .send = .{
        .name = &state.address.any,
        .namelen = length,
        .iov = @ptrCast(&state.iov.send),
        .iovlen = 1,
        .control = control,
        .controllen = control_len,
        .flags = 0,
    } };
    sqe.prep_sendmsg(@backingInt(args.socket), &state.header.send, linux.MSG.NOSIGNAL);
}

/// Submit what is queued and wait once — for at least one completion, or
/// until `wait_ns` passes — then copy what is ready. One `io_uring_enter`.
pub fn reap(backend: *IoUring, completions: []types.Completion, wait_ns: ?u64) contract.ReapError!u32 {
    assert(completions.len >= 1);
    const to_submit = backend.ring.flush_sq();
    var spec: linux.kernel_timespec = undefined;
    var arg: linux.io_uring_getevents_arg = .{ .sigmask = 0, .sigmask_sz = 0, .pad = 0, .ts = 0 };
    if (wait_ns) |ns| {
        spec = .{ .sec = @intCast(ns / std.time.ns_per_s), .nsec = @intCast(ns % std.time.ns_per_s) };
        arg.ts = @intFromPtr(&spec);
    }
    const min_complete: u32 = if (wait_ns == 0) 0 else 1;
    var handed = to_submit;
    var flags: u32 = linux.IORING_ENTER_GETEVENTS | linux.IORING_ENTER_EXT_ARG;
    if (builtin.is_test) {
        // A short submission on demand: the kernel is handed fewer and not
        // asked to wait, as it returns early without waiting when it runs
        // short.
        if (backend.submit_limit) |limit| {
            assert(limit >= 1);
            backend.submit_limit = null;
            if (limit < to_submit) {
                handed = limit;
                flags = 0;
            }
        }
    }
    const rc = linux.syscall6(
        .io_uring_enter,
        @as(u32, @bitCast(backend.ring.fd)),
        handed,
        min_complete,
        flags,
        @intFromPtr(&arg),
        @sizeOf(linux.io_uring_getevents_arg),
    );
    switch (linux.errno(rc)) {
        // SUBMIT_ALL goes on past an SQE that fails, not past a request
        // the kernel cannot allocate: then it consumes fewer, returns
        // their count, and neither runs task work nor waits. With nothing
        // consumed it answers EAGAIN instead, so a short count is progress
        // (observed: `io_submit_sqes` and `io_uring_enter`, Linux 6.1 and
        // 6.12). The rest stay queued in the SQ, and the next enter submits
        // them first; what is ready already is collected now.
        .SUCCESS => {
            assert(rc <= handed);
            if (handed != 0) assert(rc >= 1);
        },
        // A wait that timed out, or a signal: either way, collect what is
        // there (documented: io_uring_enter(2), ETIME with EXT_ARG).
        .TIME, .INTR => {},
        .AGAIN, .NOMEM => return error.SystemResources,
        // The completion queue is full: the budget the loop asserts was broken.
        .BUSY => @panic("zev io_uring: completion queue overcommitted (DESIGN.md §7)"),
        else => return error.Unexpected,
    }
    const cqes: []linux.io_uring_cqe = @ptrCast(completions);
    return backend.ring.copy_cqes(cqes, 0) catch return error.Unexpected;
}

// --- Buffer group and notifiers --------------------------------------------

pub fn bufferSlice(backend: *IoUring, buffer_id: u16) []u8 {
    assert(backend.buffer_bytes >= 1);
    assert(buffer_id < backend.buffer_count);
    return backend.buffer_slab[@as(usize, buffer_id) * backend.buffer_bytes ..][0..backend.buffer_bytes];
}

/// Two stores and an atomic tail bump: no syscall.
pub fn bufferReturn(backend: *IoUring, buffer_id: u16) void {
    assert(buffer_id < backend.buffer_count);
    assert(backend.buffer_ring != null);
    const ring = backend.buffer_ring.?;
    Ring.buf_ring_add(ring, backend.bufferSlice(buffer_id), buffer_id, backend.buffer_mask, 0);
    Ring.buf_ring_advance(ring, 1);
}

pub fn notifierInit(backend: *IoUring, state: *NotifierState) contract.NotifierError!void {
    assert(backend.ring.fd >= 0);
    assert(state.fd == -1);
    // Blocking, so the ring arms poll on the read rather than returning
    // EAGAIN to it.
    const rc = linux.eventfd(0, linux.EFD.CLOEXEC);
    const code = linux.errno(rc);
    if (code != .SUCCESS) {
        backend.record(code);
        return error.SystemResources;
    }
    state.* = .{ .fd = @intCast(rc) };
}

pub fn notifierDeinit(backend: *IoUring, state: *NotifierState) void {
    assert(backend.ring.fd >= 0);
    assert(state.fd >= 0);
    closeFd(state.fd);
    state.* = .{};
}

/// `write(2)` on an eventfd: async-signal-safe and thread-safe. Its only
/// failure on a valid eventfd is a counter at its maximum, which already
/// holds a wakeup the waiter has not consumed (documented: eventfd(2)).
/// Called from signal handlers, so it asserts nothing: an assertion's
/// failure path is a panic, which is not async-signal-safe.
pub fn notify(state: *NotifierState) void {
    const one: u64 = 1;
    _ = linux.write(state.fd, std.mem.asBytes(&one), @sizeOf(u64));
}

// --- Synchronous socket calls ----------------------------------------------

/// The errno of the last failed synchronous call: what the named error
/// left out (docs/TIGER_STYLE.md, All errors handled).
pub fn lastErrno(backend: *const IoUring) u16 {
    assert(backend.ring.fd >= 0);
    return backend.sync_errno;
}

fn record(backend: *IoUring, code: linux.E) void {
    assert(code != .SUCCESS);
    backend.sync_errno = @backingInt(code);
}

fn setFlag(backend: *IoUring, fd: i32, level: i32, option: u32) error{Unexpected}!void {
    assert(fd >= 0);
    assert(level >= 0);
    const one: i32 = 1;
    const rc = linux.setsockopt(fd, level, option, std.mem.asBytes(&one), @sizeOf(i32));
    const code = linux.errno(rc);
    if (code != .SUCCESS) {
        backend.record(code);
        return error.Unexpected;
    }
}

fn bindError(backend: *IoUring, code: linux.E) types.ListenError {
    backend.record(code);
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

fn openSocket(backend: *IoUring, family: u32, kind: u32) types.ListenError!i32 {
    assert(family == linux.AF.INET or family == linux.AF.INET6 or family == linux.AF.UNIX);
    assert(kind == linux.SOCK.STREAM or kind == linux.SOCK.DGRAM);
    const rc = linux.socket(family, kind | linux.SOCK.CLOEXEC, 0);
    const code = linux.errno(rc);
    if (code != .SUCCESS) return backend.bindError(code);
    return @intCast(rc);
}

/// Close a descriptor the caller no longer arms anything on. EBADF would
/// be a double close — a reused descriptor closed under someone else.
fn closeFd(fd: i32) void {
    assert(fd >= 0);
    const code = linux.errno(linux.close(fd));
    assert(code != .BADF);
}

pub fn listen(backend: *IoUring, address: *const types.Address, options: types.ListenOptions) types.ListenError!types.Listener {
    assert(options.backlog >= 1);
    if (address.* == .unix) assert(address.unix.len >= 1);
    var storage: Addresses.Storage = undefined;
    const length = try Addresses.fromAddress(address, &storage);
    const fd = try backend.openSocket(Addresses.familyOf(address), linux.SOCK.STREAM);
    errdefer closeFd(fd);
    if (address.* == .ip) {
        backend.setFlag(fd, linux.SOL.SOCKET, linux.SO.REUSEADDR) catch return error.Unexpected;
        if (options.reuse_port) backend.setFlag(fd, linux.SOL.SOCKET, linux.SO.REUSEPORT) catch return error.Unexpected;
    }
    const bound = linux.errno(linux.bind(fd, &storage.any, length));
    if (bound != .SUCCESS) return backend.bindError(bound);
    const listened = linux.errno(linux.listen(fd, options.backlog));
    if (listened != .SUCCESS) return backend.bindError(listened);
    return @fromBackingInt(fd);
}

pub fn listenerAddress(backend: *IoUring, listener: types.Listener) types.IpAddress {
    assert(backend.ring.fd >= 0);
    assert(@backingInt(listener) >= 0);
    return socketName(@backingInt(listener), .local);
}

pub fn closeListener(backend: *IoUring, listener: types.Listener) void {
    assert(backend.ring.fd >= 0);
    assert(@backingInt(listener) >= 0);
    closeFd(@backingInt(listener));
}

pub fn udpBind(backend: *IoUring, address: *const types.IpAddress) types.ListenError!types.UdpSocket {
    assert(backend.ring.fd >= 0);
    assert(Addresses.familyOfIp(address) != linux.AF.UNIX);
    var storage: Addresses.Storage = undefined;
    const length = Addresses.fromIp(address, &storage);
    const fd = try backend.openSocket(Addresses.familyOfIp(address), linux.SOCK.DGRAM);
    errdefer closeFd(fd);
    const bound = linux.errno(linux.bind(fd, &storage.any, length));
    if (bound != .SUCCESS) return backend.bindError(bound);
    return @fromBackingInt(fd);
}

pub fn udpAddress(backend: *IoUring, socket: types.UdpSocket) types.IpAddress {
    assert(backend.ring.fd >= 0);
    assert(@backingInt(socket) >= 0);
    return socketName(@backingInt(socket), .local);
}

/// `UDP_MAX_SEGMENTS`. A segmented send the kernel will not cut is refused
/// (net/ipv4/udp.c, `udp_send_skb`, read at Linux 6.1 and 7.2): EIO when
/// the device cannot checksum it, EINVAL when a segment and its headers
/// exceed the path's MTU, as on a 1460-byte cloud link or after a "packet
/// too big" from a narrower path. Both deliver `Unsupported`; the caller
/// then stops segmenting. The test below observes the EINVAL on the host's
/// kernel (Linux 7.2.15 when written).
pub fn udpSegmentsMax(backend: *IoUring, socket: types.UdpSocket) u16 {
    assert(backend.ring.fd >= 0);
    assert(@backingInt(socket) >= 0);
    return types.udp_segments_max;
}

pub fn closeUdp(backend: *IoUring, socket: types.UdpSocket) void {
    assert(backend.ring.fd >= 0);
    assert(@backingInt(socket) >= 0);
    closeFd(@backingInt(socket));
}

pub fn close(backend: *IoUring, socket: types.Socket) void {
    assert(backend.ring.fd >= 0);
    assert(@backingInt(socket) >= 0);
    closeFd(@backingInt(socket));
}

/// The plain syscall, never `IORING_OP_SHUTDOWN`, which the kernel always
/// hands to an io-wq worker (observed: io_uring/net.c forces it async at
/// prep, 7.4-rc4; DESIGN.md §8).
pub fn shutdown(backend: *IoUring, socket: types.Socket, how: types.ShutdownHow) void {
    assert(@backingInt(socket) >= 0);
    _ = backend;
    const mode: i32 = switch (how) {
        .read => linux.SHUT.RD,
        .write => linux.SHUT.WR,
        .both => linux.SHUT.RDWR,
    };
    // ENOTCONN is benign: a peer that already left needs no shutdown.
    // Anything else (EBADF, ENOTSOCK) is a handle the caller got wrong.
    const code = linux.errno(linux.shutdown(@backingInt(socket), mode));
    assert(code == .SUCCESS or code == .NOTCONN);
}

pub fn setNodelay(backend: *IoUring, socket: types.Socket) types.SetOptionError!void {
    assert(backend.ring.fd >= 0);
    assert(@backingInt(socket) >= 0);
    backend.setFlag(@backingInt(socket), linux.IPPROTO.TCP, linux.TCP.NODELAY) catch return error.Unexpected;
}

pub fn setLingerRst(backend: *IoUring, socket: types.Socket) types.SetOptionError!void {
    assert(backend.ring.fd >= 0);
    assert(@backingInt(socket) >= 0);
    const linger: linux.linger = .{ .onoff = 1, .linger = 0 };
    const rc = linux.setsockopt(@backingInt(socket), linux.SOL.SOCKET, linux.SO.LINGER, std.mem.asBytes(&linger), @sizeOf(linux.linger));
    const code = linux.errno(rc);
    if (code != .SUCCESS) {
        backend.record(code);
        return error.Unexpected;
    }
}

pub fn peerAddress(backend: *IoUring, socket: types.Socket) types.IpAddress {
    assert(backend.ring.fd >= 0);
    assert(@backingInt(socket) >= 0);
    return socketName(@backingInt(socket), .peer);
}

pub fn localAddress(backend: *IoUring, socket: types.Socket) types.IpAddress {
    assert(backend.ring.fd >= 0);
    assert(@backingInt(socket) >= 0);
    return socketName(@backingInt(socket), .local);
}

fn socketName(fd: i32, comptime side: enum { local, peer }) types.IpAddress {
    assert(fd >= 0);
    var storage: Addresses.Storage = undefined;
    var length: linux.socklen_t = @sizeOf(Addresses.Storage);
    const rc = switch (side) {
        .local => linux.getsockname(fd, &storage.any, &length),
        .peer => linux.getpeername(fd, &storage.any, &length),
    };
    const code = linux.errno(rc);
    // A peer that left (ENOTCONN) has no address; a bad handle is a bug.
    assert(code != .BADF and code != .NOTSOCK);
    if (code != .SUCCESS) return sockaddr.unspecified;
    return Addresses.toIp(&storage);
}

// --- Test hooks -------------------------------------------------------------

pub fn testFileCreate(backend: *IoUring, path: [*:0]const u8) error{SystemResources}!types.File {
    _ = backend;
    const rc = linux.open(path, .{ .ACCMODE = .RDWR, .CREAT = true, .TRUNC = true, .APPEND = true, .CLOEXEC = true }, 0o600);
    if (linux.errno(rc) != .SUCCESS) return error.SystemResources;
    return @fromBackingInt(@as(i32, @intCast(rc)));
}

pub fn testFileRead(backend: *IoUring, file: types.File, buffer: []u8) []const u8 {
    _ = backend;
    const rc = linux.pread(@backingInt(file), buffer.ptr, buffer.len, 0);
    if (linux.errno(rc) != .SUCCESS) return &.{};
    return buffer[0..rc];
}

/// Remove a unix socket file, as a caller's startup cleanup does.
pub fn testUnlink(backend: *IoUring, path: [*:0]const u8) void {
    _ = backend;
    _ = linux.unlink(path);
}

pub fn testFileClose(backend: *IoUring, file: types.File, path: [*:0]const u8) void {
    _ = backend;
    _ = linux.close(@backingInt(file));
    _ = linux.unlink(path);
}

// Tests that need an answer only the real kernel gives, through an OS call
// the generic layer may not make, live here rather than in loop_test.zig.

test "io_uring: a segmented send the kernel refuses with EINVAL is Unsupported" {
    const Io = @import("../loop.zig").Loop(IoUring);
    const Sender = struct {
        owner: Io.Owner = .{},
        transmit: Io.DatagramOp = .{},
        sent: ?types.SendTo = null,

        fn onTransmit(sender: *@This(), outcome: types.SendTo) void {
            sender.sent = outcome;
        }
    };
    var loop: Io = undefined;
    try loop.init(std.testing.allocator, .{
        .ops_max = 4,
        .cancels_max = 1,
        .timers_max = 1,
        .submission_entries = 8,
        .buffer_count = 0,
        .buffer_bytes = 0,
        .backend = .{},
    });
    defer loop.deinit(std.testing.allocator);
    const loopback: types.IpAddress = .{ .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = 0 } };
    const socket = try loop.udpBind(&loopback);
    defer loop.closeUdp(socket);
    // A socket that sends without checksums gets EINVAL for any segmented
    // send (`udp_send_skb`), the answer a segment wider than the path's MTU
    // gets: loopback's 64 KiB MTU cannot be made to show that one.
    try loop.backend.setFlag(@backingInt(socket), linux.SOL.SOCKET, linux.SO.NO_CHECK);
    const peer = loop.udpAddress(socket);
    var sender: Sender = .{};

    loop.sendTo(Sender, .transmit, &sender, socket, "aaaabbbb", 4, &peer, Sender.onTransmit);
    try loop.run();
    try std.testing.expectError(error.Unsupported, sender.sent.?.value);
    try std.testing.expectEqual(types.ErrorClass.invalid, errorClass(sender.sent.?.errno));
    // Unsegmented, the kernel has no segment to refuse.
    loop.sendTo(Sender, .transmit, &sender, socket, "aaaa", 0, &peer, Sender.onTransmit);
    try loop.run();
    try std.testing.expectEqual(@as(u32, 4), try sender.sent.?.value);
}

test "io_uring: a short submission delivers every op once, the rest submitted by a later enter" {
    const Io = @import("../loop.zig").Loop(IoUring);
    const Peer = struct {
        owner: Io.Owner = .{},
        first: Io.DatagramOp = .{},
        second: Io.DatagramOp = .{},
        transmit: Io.DatagramOp = .{},
        buffers: [2][16]u8 = undefined,
        received: [2]?types.RecvFrom = .{ null, null },
        sent: ?types.SendTo = null,

        fn onFirst(peer: *@This(), outcome: types.RecvFrom) void {
            assert(peer.received[0] == null);
            peer.received[0] = outcome;
        }

        fn onSecond(peer: *@This(), outcome: types.RecvFrom) void {
            assert(peer.received[1] == null);
            peer.received[1] = outcome;
        }

        fn onTransmit(peer: *@This(), outcome: types.SendTo) void {
            assert(peer.sent == null);
            peer.sent = outcome;
        }
    };
    var loop: Io = undefined;
    try loop.init(std.testing.allocator, .{
        .ops_max = 4,
        .cancels_max = 1,
        .timers_max = 1,
        .submission_entries = 8,
        .buffer_count = 0,
        .buffer_bytes = 0,
        .backend = .{},
    });
    defer loop.deinit(std.testing.allocator);
    const loopback: types.IpAddress = .{ .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = 0 } };
    const socket = try loop.udpBind(&loopback);
    defer loop.closeUdp(socket);
    const address = loop.udpAddress(socket);
    var peer: Peer = .{};

    // Four SQEs: two receives, a cancel of the second, and a send to self.
    loop.recvFrom(Peer, .first, &peer, socket, &peer.buffers[0], Peer.onFirst);
    loop.recvFrom(Peer, .second, &peer, socket, &peer.buffers[1], Peer.onSecond);
    loop.cancel(Peer, .second, &peer);
    loop.sendTo(Peer, .transmit, &peer, socket, "short", 0, &address, Peer.onTransmit);
    // The kernel takes one and stops, as when it cannot allocate a request
    // for the next: the other three stay queued for a later enter.
    loop.backend.submit_limit = 1;
    try loop.tick(.nowait);
    try std.testing.expectEqual(@as(u32, 3), loop.backend.ring.sq_ready());
    try std.testing.expectEqual(@as(?types.SendTo, null), peer.sent);

    try loop.run();
    try std.testing.expectEqual(@as(u32, 5), try peer.sent.?.value);
    const datagram = try peer.received[0].?.value;
    try std.testing.expectEqualStrings("short", peer.buffers[0][0..datagram.len]);
    try std.testing.expectError(error.Canceled, peer.received[1].?.value);
    try std.testing.expectEqual(@as(u32, 0), loop.ops_in_flight);
    try std.testing.expectEqual(@as(u32, 0), loop.cancels_in_flight);
    try std.testing.expectEqual(@as(u64, 1), loop.counters.cancel_completions);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.ring.sq_ready());
}
