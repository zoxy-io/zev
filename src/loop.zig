//! The generic layer (DESIGN.md §3): one loop over one backend, owning
//! everything a caller relies on for order and lifetime — op cells and their
//! generations, cancels, userspace timers, next-tick posts, owner drain, the
//! per-tick bound and the frozen clock. Backends only perform operations and
//! report completions (src/contract.zig), so these guarantees hold on every
//! backend by construction:
//!
//!   - a callback never runs inside the call that armed or cancelled its op,
//!     inside another callback, or while completions are being reaped;
//!   - every armed op reaches exactly one terminal delivery;
//!   - nothing is allocated after `init`;
//!   - the completion queue cannot overflow: armed ops plus cancels in
//!     flight never exceed `ops_max + cancels_max`, the most it can ever
//!     hold, and that sum is asserted on every submit.

const std = @import("std");

const contract = @import("contract.zig");
const heap_module = @import("heap.zig");
const types = @import("types.zig");

const assert = std.debug.assert;

const Completion = types.Completion;
const Kind = types.Kind;

/// Completions one tick delivers at most; the rest wait for the next tick.
pub const completions_per_tick_max: u32 = 256;
/// Timers one tick fires at most.
pub const timers_per_tick_max: u32 = 256;
pub const buffer_count_max = types.buffer_count_max;

comptime {
    // A tick's two timer bounds are one budget split in two halves.
    assert(timer_requeues_per_tick_max == timers_per_tick_max);
    assert(completions_per_tick_max >= timers_per_tick_max);
    // An expiring timer's slot in the batch fits its `batch_index`.
    assert(timers_per_tick_max - 1 <= std.math.maxInt(u16));
}
/// Timers one tick re-queues at most: a batch of deadlines moved later in
/// one tick shares one key, so it comes due — and moves on — together.
pub const timer_requeues_per_tick_max: u32 = 256;

/// Op cells are tagged by address in the low 48 bits of `user_data` and by
/// generation in the high 16. User-space addresses on every supported
/// target fit in 48 bits; `encode` asserts it.
const pointer_bits: u6 = 48;
const pointer_mask: u64 = (1 << pointer_bits) - 1;

pub fn Loop(comptime Backend: type) type {
    comptime contract.assertBackend(Backend);

    return struct {
        const Self = @This();

        backend: Backend,
        /// The monotonic clock, read once per tick after the wait returns,
        /// and before a timer's wait in a tick a caller may have paused
        /// before (DESIGN.md §5).
        now_ns: u64,
        ops_in_flight: u32,
        ops_max: u32,
        cancels_in_flight: u32,
        cancels_max: u32,
        timers: heap_module.Heap(Timer),
        timer_slots: []*Timer,
        timer_sequence: u64,
        /// This tick's expiry batch. An entry is cleared when its timer is
        /// stopped or set again before it fires, so the batch never reads
        /// a timer whose owner may have drained meanwhile.
        expiring: [timers_per_tick_max]?*Timer,
        posts: Fifo(Post),
        drains: Fifo(Owner),
        buffer_checked_out: []bool,
        /// The last reap or expiry phase stopped at its bound with work
        /// left, so the next tick must not block.
        backlog: bool,
        stopped: bool,
        /// Set for the length of a tick: a callback that ticks again would
        /// reap over the batch the outer tick is still delivering.
        in_tick: bool,
        counters: Counters,
        batch: [completions_per_tick_max]Completion,

        pub const backend_name = Backend.name;
        pub const authority = Backend.authority;
        /// The longest unix socket path this backend addresses.
        pub const unix_path_bytes_max: u32 = Backend.unix_path_bytes_max;

        /// What a caller states at `init`. No count has a default: each one
        /// sizes memory or a budget (docs/TIGER_STYLE.md, Control flow).
        pub const Options = struct {
            /// Ops armed at once, across every owner. Each delivers exactly
            /// one completion; size it as Σ opCount(T) × slots of T.
            ///
            /// `ops_max + cancels_max` sizes the completion queue, and it is
            /// that sum the loop asserts — every armed op and every cancel in
            /// flight holds one entry. A caller whose own closed form bounds
            /// ops and cancels together, as zoxy's does, need not split the
            /// sum exactly as its traffic will.
            ops_max: u32,
            /// Cancels in flight at once. Each produces one completion of
            /// its own besides its target's.
            cancels_max: u32,
            /// Timers armed at once.
            timers_max: u32,
            /// Submission queue depth: operations one tick stages before
            /// the backend flushes. A power of two.
            submission_entries: u16,
            /// Provided buffers for buffer-select receives; zero for none.
            /// Any count up to `buffer_count_max`: io_uring's ring rounds
            /// itself up to a power of two, and holds exactly these.
            buffer_count: u16,
            buffer_bytes: u32,
            backend: Backend.Options,
        };

        /// Event counts the cost table is built from (`zig build costs`).
        /// Plain integers: the loop is single-threaded.
        pub const Counters = struct {
            submissions: u64 = 0,
            cancel_submissions: u64 = 0,
            completions: u64 = 0,
            cancel_completions: u64 = 0,
            reaps: u64 = 0,
            clock_reads: u64 = 0,
            timer_fires: u64 = 0,
            timer_requeues: u64 = 0,
            posts_run: u64 = 0,
            drains_run: u64 = 0,
        };

        /// One operation cell, embedded in the owner that arms it. Holds the
        /// callback's trampoline and its state; the operation's arguments go
        /// straight to the backend at submit.
        pub const Op = struct {
            thunk: ?*const fn (*Self, *Op, *const Completion) void = null,
            sequence: u16 = 0,
            kind: Kind = .none,
            flags: Flags = .{},
            backend: Backend.OpState = .{},

            pub const Flags = packed struct(u8) {
                armed: bool = false,
                cancel_requested: bool = false,
                /// A `sendTo` carrying several datagrams (UDP GSO): what
                /// lets an EIO mean "the device refused to segment".
                segmented: bool = false,
                _: u5 = 0,
            };

            /// Whether this op is armed: its terminal delivery is owed.
            pub fn armed(op: *const Op) bool {
                // Armed exactly while a trampoline is owed its delivery.
                assert(op.flags.armed == (op.thunk != null));
                if (!op.flags.armed) assert(!op.flags.cancel_requested);
                return op.flags.armed;
            }
        };

        /// A datagram op: its cell, and the message header the backend
        /// builds for it, which must live as long as the op does.
        pub const DatagramOp = struct {
            op: Op = .{},
            state: Backend.DatagramState = .{},

            pub fn armed(datagram: *const DatagramOp) bool {
                assert(datagram.op.flags.armed == (datagram.op.thunk != null));
                if (datagram.op.flags.armed) assert(datagram.op.kind == .recv_from or datagram.op.kind == .send_to);
                return datagram.op.flags.armed;
            }
        };

        /// A userspace timer, embedded in its owner. Setting, resetting and
        /// stopping it are synchronous and need no completion; it rides the
        /// backend's wait deadline (DESIGN.md §5).
        pub const Timer = struct {
            thunk: ?*const fn (*Self, *Timer) void = null,
            /// Where the timer sits in the heap: at or before its deadline.
            key_ns: u64 = 0,
            /// When it is due. A later deadline only stores this; the heap
            /// re-queues the timer when its earlier key comes due.
            deadline_ns: u64 = 0,
            /// Insertion order among equal keys. 64 bits: it never wraps.
            sequence: u64 = 0,
            heap_index: u32 = heap_module.index_none,
            /// Its entry in the tick's expiry batch, while expiring.
            batch_index: u16 = 0,
            state: State = .idle,

            pub const State = enum(u8) { idle, armed, expiring };

            pub fn armed(timer: *const Timer) bool {
                // In the heap exactly while armed; holding a callback unless idle.
                assert((timer.state == .armed) == (timer.heap_index != heap_module.index_none));
                assert((timer.state == .idle) == (timer.thunk == null));
                return timer.state != .idle;
            }
        };

        /// A deferred call to the next tick, with no kernel involvement.
        pub const Post = struct {
            thunk: ?*const fn (*Self, *Post) void = null,
            next: ?*Post = null,

            pub fn queued(post_cell: *const Post) bool {
                // Linked only while queued.
                if (post_cell.thunk == null) assert(post_cell.next == null);
                return post_cell.thunk != null;
            }
        };

        /// Every type that arms ops, timers or posts embeds exactly one
        /// `Owner`. It counts what the loop still references and runs the
        /// owner's drain notification once that reaches zero after `close`.
        pub const Owner = struct {
            drained: ?*const fn (*Self, *Owner) void = null,
            next: ?*Owner = null,
            in_flight: u16 = 0,
            state: State = .open,

            pub const State = enum(u8) { open, closing, drain_queued, drained };

            /// True from `close` on. Callbacks still run for a closing
            /// owner, because they carry sockets and buffers that must be
            /// returned.
            pub fn closing(owner: *const Owner) bool {
                if (owner.state == .drained) assert(owner.in_flight == 0);
                if (owner.state != .open) assert(owner.drained != null);
                return owner.state != .open;
            }

            /// Ops, timers and posts of this owner the loop still holds.
            pub fn inFlight(owner: *const Owner) u16 {
                if (owner.state == .drained) assert(owner.in_flight == 0);
                return owner.in_flight;
            }
        };

        /// A wakeup another thread or a signal handler can trigger.
        pub const Notifier = struct {
            state: Backend.NotifierState = .{},

            /// Wake the loop's armed `wait` on this notifier. Safe from any
            /// thread and from a signal handler.
            pub fn notify(notifier: *Notifier) void {
                Backend.notify(&notifier.state);
            }
        };

        pub fn init(loop: *Self, allocator: std.mem.Allocator, options: Options) (std.mem.Allocator.Error || Backend.InitError)!void {
            assert(options.ops_max >= 1);
            assert(options.cancels_max <= options.ops_max);
            assert(std.math.isPowerOfTwo(options.submission_entries));
            if (options.buffer_count != 0) {
                assert(options.buffer_count <= buffer_count_max);
                assert(options.buffer_bytes >= 1);
            }
            const timer_slots = try allocator.alloc(*Timer, options.timers_max);
            errdefer allocator.free(timer_slots);

            const buffer_checked_out = try allocator.alloc(bool, options.buffer_count);
            errdefer allocator.free(buffer_checked_out);
            @memset(buffer_checked_out, false);

            loop.* = .{
                .backend = undefined,
                .now_ns = 0,
                .ops_in_flight = 0,
                .ops_max = options.ops_max,
                .cancels_in_flight = 0,
                .cancels_max = options.cancels_max,
                .timers = heap_module.Heap(Timer).init(timer_slots),
                .timer_slots = timer_slots,
                .timer_sequence = 0,
                .expiring = undefined,
                .posts = .{},
                .drains = .{},
                .buffer_checked_out = buffer_checked_out,
                .backlog = false,
                .stopped = false,
                .in_tick = false,
                .counters = .{},
                .batch = undefined,
            };
            try loop.backend.init(allocator, .{
                .completion_entries = completionEntries(options.ops_max, options.cancels_max),
                .submission_entries = options.submission_entries,
                .buffer_count = options.buffer_count,
                .buffer_bytes = options.buffer_bytes,
                .backend = options.backend,
            });
            loop.now_ns = loop.backend.nowNs();
            loop.counters.clock_reads += 1;
        }

        /// Only with nothing armed: an op still in flight references memory
        /// the caller is about to reuse.
        pub fn deinit(loop: *Self, allocator: std.mem.Allocator) void {
            assert(!loop.in_tick);
            assert(loop.ops_in_flight == 0);
            assert(loop.cancels_in_flight == 0);
            loop.backend.deinit(allocator);
            allocator.free(loop.buffer_checked_out);
            allocator.free(loop.timer_slots);
            loop.* = undefined;
        }

        /// The completion entries a budget of `ops_max` armed ops and
        /// `cancels_max` cancels needs: what a caller proves against the
        /// kernel's cap with a `comptime assert`.
        pub fn completionEntries(ops_max: u32, cancels_max: u32) u32 {
            assert(ops_max >= 1);
            assert(cancels_max <= ops_max);
            return ops_max + cancels_max;
        }

        /// The op cells `T` embeds, counted by reflection: the per-owner
        /// term of a caller's `ops_max`.
        pub fn opCount(comptime T: type) u32 {
            return comptime countFields(T, Op) + countFields(T, DatagramOp);
        }

        pub fn timerCount(comptime T: type) u32 {
            return comptime countFields(T, Timer);
        }

        /// The monotonic clock. Inside a tick it is the tick's one reading,
        /// frozen across the batch (docs/TIGER_STYLE.md, Performance).
        /// Outside one — setup before `run`, or between the ticks a caller
        /// drives — it is read afresh, so a deadline set during setup is
        /// measured from when it was set, not from the last tick.
        pub fn now(loop: *Self) u64 {
            if (!loop.in_tick) loop.readClock();
            // Read at init, so never the zero a forgotten read would leave.
            assert(loop.now_ns != 0);
            return loop.now_ns;
        }

        /// The clock read afresh. Monotonic, so never earlier than the
        /// reading it replaces.
        fn readClock(loop: *Self) void {
            const previous = loop.now_ns;
            loop.now_ns = @max(loop.now_ns, loop.backend.nowNs());
            loop.counters.clock_reads += 1;
            assert(loop.now_ns >= previous);
        }

        pub fn stop(loop: *Self) void {
            assert(loop.completionsInFlight() <= loop.completionsMax());
            loop.stopped = true;
        }

        /// Completion-queue entries the loop holds right now: one per armed
        /// op and per cancel in flight.
        fn completionsInFlight(loop: *const Self) u32 {
            return loop.ops_in_flight + loop.cancels_in_flight;
        }

        fn completionsMax(loop: *const Self) u32 {
            return loop.ops_max + loop.cancels_max;
        }

        /// Tick until `stop` is called or nothing is left that could ever
        /// deliver.
        pub fn run(loop: *Self) contract.ReapError!void {
            assert(!loop.in_tick);
            loop.stopped = false;
            // The caller may have paused before calling; after the first
            // tick, each follows straight on from the last one's reading.
            var since: Since = .caller;
            // lint:unbounded-ok — runs until stop() or no work remains; each pass is one bounded tick.
            while (!loop.stopped) {
                if (!loop.hasWork()) return;
                try loop.tickSince(.wait, since);
                since = .tick;
            }
        }

        /// Whether anything is armed, queued or due.
        pub fn hasWork(loop: *const Self) bool {
            assert(loop.completionsInFlight() <= loop.completionsMax());
            assert(loop.backlog or loop.timers.count <= loop.timers.capacity());
            if (loop.ops_in_flight != 0) return true;
            if (loop.cancels_in_flight != 0) return true;
            if (loop.timers.count != 0) return true;
            if (!loop.posts.empty()) return true;
            if (!loop.drains.empty()) return true;
            return loop.backlog;
        }

        pub const TickMode = enum { nowait, wait };

        /// What has happened since the clock was last read, as a tick
        /// begins: only the tick before it (`run`), or whatever the caller
        /// did, a pause included (a tick the caller drives, `run`'s first).
        const Since = enum { tick, caller };

        /// One tick: flush and wait once, then deliver completions, fire due
        /// timers, run the posts queued before this tick and the drain
        /// notifications owed, each phase bounded.
        pub fn tick(loop: *Self, mode: TickMode) contract.ReapError!void {
            assert(!loop.in_tick);
            return loop.tickSince(mode, .caller);
        }

        fn tickSince(loop: *Self, mode: TickMode, since: Since) contract.ReapError!void {
            assert(!loop.in_tick);
            loop.in_tick = true;
            defer loop.in_tick = false;
            const queued = !loop.posts.empty() or !loop.drains.empty();
            const wait_ns = loop.waitFor(mode, queued, since);
            // A failed reap delivers nothing and leaves both queues where
            // they are, for the next tick. The reap runs no callback, so
            // the queues it leaves are the ones the wait was computed from;
            // what this tick's callbacks queue waits for the next one.
            const reaped = try loop.backend.reap(&loop.batch, wait_ns);
            var posts = loop.posts;
            loop.posts = .{};
            var drains = loop.drains;
            loop.drains = .{};
            assert(queued == (!posts.empty() or !drains.empty()));
            assert(reaped <= loop.batch.len);
            loop.counters.reaps += 1;
            loop.now_ns = loop.backend.nowNs();
            loop.counters.clock_reads += 1;
            loop.backlog = reaped == loop.batch.len;

            for (loop.batch[0..reaped]) |*completion| loop.dispatch(completion);
            loop.expireTimers();
            loop.runPosts(&posts);
            loop.runDrains(&drains);
        }

        /// How long the backend may block: not at all with work already in
        /// hand, until the earliest timer key otherwise, and indefinitely
        /// only when nothing but armed ops remain.
        fn waitFor(loop: *Self, mode: TickMode, queued: bool, since: Since) ?u64 {
            assert(loop.in_tick);
            assert(loop.timers.count <= loop.timers.capacity());
            if (mode == .nowait) return 0;
            if (queued) return 0;
            if (loop.backlog) return 0;
            if (loop.timers.peek()) |timer| {
                // Due by the reading in hand: the clock only moves on.
                if (timer.key_ns <= loop.now_ns) return 0;
                // A caller's pause since that reading may have made it due:
                // read again, or the tick waits out the time already gone.
                if (since == .caller) loop.readClock();
                return timer.key_ns -| loop.now_ns;
            }
            // Nothing could ever deliver: do not block.
            if (loop.ops_in_flight == 0) {
                if (loop.cancels_in_flight == 0) return 0;
            }
            return null;
        }

        fn dispatch(loop: *Self, completion: *const Completion) void {
            if (completion.user_data == types.cancel_user_data) {
                assert(loop.cancels_in_flight >= 1);
                loop.cancels_in_flight -= 1;
                loop.counters.cancel_completions += 1;
                return;
            }
            const op: *Op = @ptrFromInt(completion.user_data & pointer_mask);
            const sequence: u16 = @intCast(completion.user_data >> pointer_bits);
            // A completion for an op that is not armed, or for an earlier
            // arming of this cell, is a broken exactly-once guarantee.
            assert(op.flags.armed);
            assert(op.sequence == sequence);
            assert(loop.ops_in_flight >= 1);
            const thunk = op.thunk.?;
            op.thunk = null;
            // Disarmed before the callback, so it may arm this cell again.
            // `segmented` stays: the decode reads it.
            op.flags.armed = false;
            op.flags.cancel_requested = false;
            loop.ops_in_flight -= 1;
            loop.counters.completions += 1;
            thunk(loop, op, completion);
        }

        fn expireTimers(loop: *Self) void {
            var expired: u32 = 0;
            var requeued: u32 = 0;
            while (expired < timers_per_tick_max) {
                if (requeued == timer_requeues_per_tick_max) break;
                const timer = loop.timers.peek() orelse break;
                if (timer.key_ns > loop.now_ns) break;
                _ = loop.timers.pop();
                if (timer.deadline_ns > loop.now_ns) {
                    // The deadline moved later since the timer was queued:
                    // queue it again at the true deadline, now in the future.
                    loop.queueTimer(timer, timer.deadline_ns);
                    loop.counters.timer_requeues += 1;
                    requeued += 1;
                    continue;
                }
                timer.state = .expiring;
                timer.batch_index = @intCast(expired);
                loop.expiring[expired] = timer;
                expired += 1;
            }
            assert(expired <= timers_per_tick_max);
            assert(requeued <= timer_requeues_per_tick_max);
            // Stopped at a bound with due timers left: the next tick goes on.
            if (expired == timers_per_tick_max) loop.backlog = true;
            if (requeued == timer_requeues_per_tick_max) loop.backlog = true;
            for (loop.expiring[0..expired], 0..) |entry, index| {
                // Stopped or set again by an earlier callback in this batch:
                // retired, and its owner, which may have drained since, is
                // not read.
                const timer = entry orelse continue;
                assert(timer.state == .expiring);
                assert(timer.batch_index == index);
                loop.expiring[index] = null;
                timer.state = .idle;
                const thunk = timer.thunk.?;
                timer.thunk = null;
                loop.counters.timer_fires += 1;
                thunk(loop, timer);
            }
        }

        fn runPosts(loop: *Self, posts: *Fifo(Post)) void {
            assert(loop.in_tick);
            const count = posts.count;
            for (0..count) |_| {
                const post_cell = posts.pop().?;
                const thunk = post_cell.thunk.?;
                post_cell.thunk = null;
                loop.counters.posts_run += 1;
                thunk(loop, post_cell);
            }
            assert(posts.empty());
        }

        fn runDrains(loop: *Self, drains: *Fifo(Owner)) void {
            const count = drains.count;
            for (0..count) |_| {
                const owner = drains.pop().?;
                assert(owner.state == .drain_queued);
                if (owner.in_flight != 0) {
                    // Armed again while closing; its last delivery drains it.
                    owner.state = .closing;
                    continue;
                }
                loop.drainNow(owner);
            }
            assert(drains.empty());
        }

        fn drainNow(loop: *Self, owner: *Owner) void {
            assert(owner.in_flight == 0);
            assert(owner.state == .closing or owner.state == .drain_queued);
            owner.state = .drained;
            loop.counters.drains_run += 1;
            owner.drained.?(loop, owner);
        }

        /// After a delivery: the owner just lost a reference, from inside
        /// the tick, so a drain it now owes may run here.
        fn settleDelivered(loop: *Self, owner: *Owner) void {
            assert(loop.in_tick);
            assert(owner.in_flight < std.math.maxInt(u16));
            if (owner.state == .closing and owner.in_flight == 0) loop.drainNow(owner);
        }

        /// Outside a delivery (a timer stopped, `close` with nothing held):
        /// a drain owed now runs on the next tick, never inline.
        fn settleReleased(loop: *Self, owner: *Owner) void {
            assert(owner.state != .drained);
            assert(owner.next == null or owner.state == .drain_queued);
            if (owner.state != .closing) return;
            if (owner.in_flight != 0) return;
            owner.state = .drain_queued;
            loop.drains.push(owner);
        }

        fn retain(owner: *Owner) void {
            assert(owner.state != .drained);
            assert(owner.in_flight < std.math.maxInt(u16));
            owner.in_flight += 1;
        }

        fn release(owner: *Owner) void {
            assert(owner.state != .drained);
            assert(owner.in_flight >= 1);
            owner.in_flight -= 1;
        }

        // --- Operations ----------------------------------------------------

        /// At most one accept armed per listener at a time.
        pub fn accept(
            loop: *Self,
            comptime T: type,
            comptime field: std.meta.FieldEnum(T),
            owner: *T,
            listener: types.Listener,
            comptime callback: fn (*T, types.Accept) void,
        ) void {
            assert(@backingInt(listener) >= 0);
            assert(loop.completionsInFlight() < loop.completionsMax());
            const op = opOf(T, field, owner);
            loop.submit(T, field, owner, op, .accept, &.{ .accept = .{ .listener = listener } }, callback);
        }

        /// Dial `address`, which must stay valid until the delivery.
        pub fn connect(
            loop: *Self,
            comptime T: type,
            comptime field: std.meta.FieldEnum(T),
            owner: *T,
            address: *const types.Address,
            comptime callback: fn (*T, types.Connect) void,
        ) void {
            if (address.* == .unix) assert(address.unix.len <= unix_path_bytes_max);
            if (address.* == .ip) assert(address.ip.getPort() != 0);
            const op = opOf(T, field, owner);
            loop.submit(T, field, owner, op, .connect, &.{ .connect = .{ .address = address } }, callback);
        }

        /// At most one receive-direction op per socket at a time.
        pub fn recv(
            loop: *Self,
            comptime T: type,
            comptime field: std.meta.FieldEnum(T),
            owner: *T,
            socket: types.Socket,
            buffer: []u8,
            comptime callback: fn (*T, types.Recv) void,
        ) void {
            assert(buffer.len >= 1);
            assert(@backingInt(socket) >= 0);
            const op = opOf(T, field, owner);
            const operation: types.Operation = .{ .recv = .{ .socket = socket, .buffer = buffer } };
            loop.submit(T, field, owner, op, .recv, &operation, callback);
        }

        /// A receive that carries no buffer: the backend binds one from the
        /// group only when data arrives, so an idle socket pins no memory.
        pub fn recvSelect(
            loop: *Self,
            comptime T: type,
            comptime field: std.meta.FieldEnum(T),
            owner: *T,
            socket: types.Socket,
            comptime callback: fn (*T, types.RecvSelect) void,
        ) void {
            assert(loop.buffer_checked_out.len >= 1);
            assert(@backingInt(socket) >= 0);
            const op = opOf(T, field, owner);
            const operation: types.Operation = .{ .recv_select = .{ .socket = socket } };
            loop.submit(T, field, owner, op, .recv_select, &operation, callback);
        }

        /// At most one send-direction op per socket at a time: two in flight
        /// on one socket may reorder bytes.
        pub fn send(
            loop: *Self,
            comptime T: type,
            comptime field: std.meta.FieldEnum(T),
            owner: *T,
            socket: types.Socket,
            bytes: []const u8,
            comptime callback: fn (*T, types.Send) void,
        ) void {
            assert(bytes.len >= 1);
            assert(@backingInt(socket) >= 0);
            const op = opOf(T, field, owner);
            const operation: types.Operation = .{ .send = .{ .socket = socket, .bytes = bytes } };
            loop.submit(T, field, owner, op, .send, &operation, callback);
        }

        /// Many receives may wait on one datagram socket; each takes one
        /// whole datagram.
        pub fn recvFrom(
            loop: *Self,
            comptime T: type,
            comptime field: std.meta.FieldEnum(T),
            owner: *T,
            socket: types.UdpSocket,
            buffer: []u8,
            comptime callback: fn (*T, types.RecvFrom) void,
        ) void {
            assert(buffer.len >= 1);
            assert(@backingInt(socket) >= 0);
            const datagram = datagramOf(T, field, owner);
            const operation: types.Operation = .{ .recv_from = .{
                .socket = socket,
                .buffer = buffer,
                .datagram = &datagram.state,
            } };
            loop.submit(T, field, owner, &datagram.op, .recv_from, &operation, callback);
        }

        /// `segment_bytes` zero sends `bytes` as one datagram; otherwise as
        /// datagrams of `segment_bytes` each, at most `udpSegmentsMax`.
        pub fn sendTo(
            loop: *Self,
            comptime T: type,
            comptime field: std.meta.FieldEnum(T),
            owner: *T,
            socket: types.UdpSocket,
            bytes: []const u8,
            segment_bytes: u16,
            peer: *const types.IpAddress,
            comptime callback: fn (*T, types.SendTo) void,
        ) void {
            assert(@backingInt(socket) >= 0);
            assert(peer.getPort() != 0);
            if (segment_bytes != 0) {
                const segments = std.math.divCeil(usize, bytes.len, segment_bytes) catch unreachable;
                assert(segments <= loop.backend.udpSegmentsMax(socket));
            }
            const datagram = datagramOf(T, field, owner);
            const operation: types.Operation = .{ .send_to = .{
                .socket = socket,
                .bytes = bytes,
                .segment_bytes = segment_bytes,
                .peer = peer.*,
                .datagram = &datagram.state,
            } };
            loop.submit(T, field, owner, &datagram.op, .send_to, &operation, callback);
            datagram.op.flags.segmented = segment_bytes != 0;
        }

        /// Append `bytes` to a file the caller opened with `O_APPEND`.
        pub fn write(
            loop: *Self,
            comptime T: type,
            comptime field: std.meta.FieldEnum(T),
            owner: *T,
            file: types.File,
            bytes: []const u8,
            comptime callback: fn (*T, types.Write) void,
        ) void {
            assert(bytes.len >= 1);
            assert(@backingInt(file) >= 0);
            const op = opOf(T, field, owner);
            const operation: types.Operation = .{ .write = .{ .file = file, .bytes = bytes } };
            loop.submit(T, field, owner, op, .write, &operation, callback);
        }

        /// Complete once `notifier` is notified. One waiter per notifier.
        pub fn wait(
            loop: *Self,
            comptime T: type,
            comptime field: std.meta.FieldEnum(T),
            owner: *T,
            notifier: *Notifier,
            comptime callback: fn (*T, types.Wait) void,
        ) void {
            assert(loop.completionsInFlight() < loop.completionsMax());
            const op = opOf(T, field, owner);
            assert(!op.flags.armed);
            const operation: types.Operation = .{ .wait = .{ .notifier = &notifier.state } };
            loop.submit(T, field, owner, op, .wait, &operation, callback);
        }

        /// Ask an armed op to finish early. Idempotent, and a no-op once the
        /// op has delivered. The op still delivers exactly once — with
        /// `Canceled`, or with its own result if it won the race — and the
        /// cancel's own completion is the loop's, never the caller's.
        pub fn cancel(
            loop: *Self,
            comptime T: type,
            comptime field: std.meta.FieldEnum(T),
            owner: *T,
        ) void {
            const op = anyOpOf(T, field, owner);
            assert(op.flags.armed == (op.thunk != null));
            if (!op.flags.armed) return;
            if (op.flags.cancel_requested) return;
            // Every cancel in flight holds a completion entry, as an op does.
            assert(loop.completionsInFlight() < loop.completionsMax());
            op.flags.cancel_requested = true;
            loop.cancels_in_flight += 1;
            loop.counters.cancel_submissions += 1;
            loop.backend.cancel(encode(op), &op.backend);
            assert(op.flags.armed);
        }

        fn submit(
            loop: *Self,
            comptime T: type,
            comptime field: std.meta.FieldEnum(T),
            owner: *T,
            op: *Op,
            comptime kind: Kind,
            operation: *const types.Operation,
            comptime callback: fn (*T, types.OutcomeOf(kind)) void,
        ) void {
            const header = ownerOf(T, owner);
            assert(!op.flags.armed);
            assert(op.thunk == null);
            assert(loop.completionsInFlight() < loop.completionsMax());
            retain(header);
            op.sequence +%= 1;
            assert(@as(Kind, operation.*) == kind);
            op.kind = kind;
            op.flags = .{ .armed = true };
            op.thunk = OpThunk(T, @tagName(field), kind, callback).deliver;
            loop.ops_in_flight += 1;
            loop.counters.submissions += 1;
            loop.backend.submit(encode(op), &op.backend, operation);
        }

        fn encode(op: *const Op) u64 {
            const address: u64 = @intFromPtr(op);
            assert(address & ~pointer_mask == 0);
            assert(address != 0);
            return address | (@as(u64, op.sequence) << pointer_bits);
        }

        fn OpThunk(
            comptime T: type,
            comptime name: []const u8,
            comptime kind: Kind,
            comptime callback: fn (*T, types.OutcomeOf(kind)) void,
        ) type {
            return struct {
                fn deliver(loop: *Self, op: *Op, completion: *const Completion) void {
                    assert(op.kind == kind);
                    assert(!op.flags.armed);
                    const owner = ownerFromOp(T, name, op);
                    const header = ownerOf(T, owner);
                    release(header);
                    callback(owner, loop.decode(kind, op, completion));
                    loop.settleDelivered(header);
                }
            };
        }

        fn ownerFromOp(comptime T: type, comptime name: []const u8, op: *Op) *T {
            if (@FieldType(T, name) == DatagramOp) {
                const datagram: *DatagramOp = @alignCast(@fieldParentPtr("op", op));
                return @alignCast(@fieldParentPtr(name, datagram));
            } else {
                return @alignCast(@fieldParentPtr(name, op));
            }
        }

        // --- Results -------------------------------------------------------

        fn decode(
            loop: *Self,
            comptime kind: Kind,
            op: *Op,
            completion: *const Completion,
        ) types.OutcomeOf(kind) {
            const Outcome = types.OutcomeOf(kind);
            const result = completion.result;
            // A value, or a negated errno: never below the errno range.
            assert(result > -4096);
            assert(completion.user_data != types.cancel_user_data);
            switch (kind) {
                .none => comptime unreachable,
                .connect => {
                    const finished = loop.backend.finishConnect(&op.backend, result);
                    if (finished < 0) return failure(kind, finished);
                    return .{ .value = @fromBackingInt(finished), .errno = 0 };
                },
                .accept => {
                    if (result < 0) return failure(kind, result);
                    return .{ .value = @fromBackingInt(result), .errno = 0 };
                },
                .recv_select => return loop.decodeSelected(completion),
                .recv_from => {
                    if (result < 0) return failure(kind, result);
                    const datagram: *DatagramOp = @alignCast(@fieldParentPtr("op", op));
                    const peer = Backend.datagramPeer(&datagram.state);
                    return .{ .value = .{ .len = @intCast(result), .peer = peer }, .errno = 0 };
                },
                .recv => {
                    if (result < 0) return failure(kind, result);
                    if (result == 0) return .{ .value = error.EndOfStream, .errno = 0 };
                    return .{ .value = @intCast(result), .errno = 0 };
                },
                .wait => {
                    if (result < 0) return failure(kind, result);
                    return Outcome{ .value = {}, .errno = 0 };
                },
                .send_to => {
                    if (result >= 0) return .{ .value = @intCast(result), .errno = 0 };
                    var outcome = failure(kind, result);
                    // EIO, EOPNOTSUPP and EINVAL mean "this send will not be
                    // segmented" only for a segmented send: the device cannot
                    // checksum a segment, or the path's MTU cannot carry one.
                    // An unsegmented send's EIO or EINVAL is `Unexpected`.
                    if (!op.flags.segmented) {
                        if (outcome.value == error.Unsupported) outcome.value = error.Unexpected;
                    }
                    return outcome;
                },
                .send, .write => {
                    if (result < 0) return failure(kind, result);
                    return .{ .value = @intCast(result), .errno = 0 };
                },
            }
        }

        fn decodeSelected(loop: *Self, completion: *const Completion) types.RecvSelect {
            const result = completion.result;
            if (result <= 0) {
                // A failure or end of stream hands the caller no buffer. A
                // kernel that consumed one anyway reports it in the flags
                // (not every version recycles it), and it goes straight back
                // to the group: the caller never holds it, so no teardown can
                // lose it.
                if (completion.bufferId()) |id| {
                    assert(id < loop.buffer_checked_out.len);
                    assert(!loop.buffer_checked_out[id]);
                    loop.backend.bufferReturn(id);
                }
                if (result == 0) return .{ .value = error.EndOfStream, .errno = 0 };
                return failure(.recv_select, result);
            }
            const id = completion.bufferId().?;
            assert(id < loop.buffer_checked_out.len);
            assert(!loop.buffer_checked_out[id]);
            loop.buffer_checked_out[id] = true;
            return .{ .value = .{ .len = @intCast(result), .buffer_id = id }, .errno = 0 };
        }

        fn failure(comptime kind: Kind, result: i32) types.OutcomeOf(kind) {
            assert(result < 0);
            assert(result > -4096);
            const errno: u16 = @intCast(-result);
            return .{ .value = mapError(kind, Backend.errorClass(errno)), .errno = errno };
        }

        /// One table, backend-neutral: the backend says what an errno means
        /// (`ErrorClass`), and each kind keeps the members its callers can
        /// act on differently. Everything else is `Unexpected`, with the
        /// errno beside it.
        fn mapError(comptime kind: Kind, class: types.ErrorClass) ErrorOf(kind) {
            if (class == .canceled) return error.Canceled;
            switch (kind) {
                .none => comptime unreachable,
                .connect => return switch (class) {
                    .refused => error.Refused,
                    .unreachable_host, .timed_out => error.Unreachable,
                    else => error.Unexpected,
                },
                .recv => return switch (class) {
                    .reset => error.Reset,
                    else => error.Unexpected,
                },
                .recv_select => return switch (class) {
                    .reset => error.Reset,
                    .no_buffers => error.NoBuffers,
                    else => error.Unexpected,
                },
                .send => return switch (class) {
                    .reset, .broken_pipe => error.Reset,
                    else => error.Unexpected,
                },
                .send_to => return switch (class) {
                    .unsupported, .io, .invalid => error.Unsupported,
                    else => error.Unexpected,
                },
                .accept, .recv_from, .write, .wait => return error.Unexpected,
            }
        }

        fn ErrorOf(comptime kind: Kind) type {
            const Outcome = types.OutcomeOf(kind);
            return @typeInfo(@FieldType(Outcome, "value")).error_union.error_set;
        }

        /// The backend's meaning of an errno a delivery carried: what a
        /// caller classifies pressure by.
        pub fn errorClass(errno: u16) types.ErrorClass {
            return Backend.errorClass(errno);
        }

        // --- Timers --------------------------------------------------------

        /// Arm or move a timer to fire at `deadline_ns` (monotonic, the
        /// clock `now` reads). Earlier or later, armed or not: synchronous,
        /// with nothing to cancel. A later deadline is a store.
        pub fn timerSet(
            loop: *Self,
            comptime T: type,
            comptime field: std.meta.FieldEnum(T),
            owner: *T,
            deadline_ns: u64,
            comptime callback: fn (*T) void,
        ) void {
            const timer = fieldOf(T, field, owner, Timer);
            timer.thunk = TimerThunk(T, @tagName(field), callback).fire;
            switch (timer.state) {
                .idle => {
                    retain(ownerOf(T, owner));
                    loop.queueTimer(timer, deadline_ns);
                },
                .armed => {
                    timer.deadline_ns = deadline_ns;
                    if (deadline_ns < timer.key_ns) {
                        timer.key_ns = deadline_ns;
                        loop.timers.decreased(timer);
                    }
                },
                // Popped this tick and not yet fired: out of the batch, and
                // queued again.
                .expiring => {
                    loop.retireExpiring(timer);
                    loop.queueTimer(timer, deadline_ns);
                },
            }
            assert(timer.state == .armed);
            assert(timer.key_ns <= timer.deadline_ns);
        }

        /// Disarm a timer. Synchronous; a no-op on an idle timer.
        pub fn timerStop(
            loop: *Self,
            comptime T: type,
            comptime field: std.meta.FieldEnum(T),
            owner: *T,
        ) void {
            const timer = fieldOf(T, field, owner, Timer);
            switch (timer.state) {
                .idle => return,
                .armed => loop.timers.remove(timer),
                .expiring => loop.retireExpiring(timer),
            }
            timer.state = .idle;
            timer.thunk = null;
            assert(timer.heap_index == heap_module.index_none);
            const header = ownerOf(T, owner);
            release(header);
            loop.settleReleased(header);
        }

        /// Take a popped timer out of the expiry batch before it fires. The
        /// owner reference it held goes with it — kept by `timerSet`,
        /// released by `timerStop` — so nothing in the batch outlives it.
        fn retireExpiring(loop: *Self, timer: *Timer) void {
            assert(loop.in_tick);
            assert(timer.state == .expiring);
            assert(loop.expiring[timer.batch_index] == timer);
            loop.expiring[timer.batch_index] = null;
        }

        fn queueTimer(loop: *Self, timer: *Timer, deadline_ns: u64) void {
            assert(timer.heap_index == heap_module.index_none);
            timer.deadline_ns = deadline_ns;
            timer.key_ns = deadline_ns;
            timer.sequence = loop.timer_sequence;
            loop.timer_sequence +%= 1;
            timer.state = .armed;
            loop.timers.insert(timer);
        }

        fn TimerThunk(comptime T: type, comptime name: []const u8, comptime callback: fn (*T) void) type {
            return struct {
                fn fire(loop: *Self, timer: *Timer) void {
                    // Out of the heap and disarmed before its callback, which
                    // may set it again.
                    assert(timer.state == .idle);
                    assert(timer.heap_index == heap_module.index_none);
                    const owner: *T = @alignCast(@fieldParentPtr(name, timer));
                    const header = ownerOf(T, owner);
                    release(header);
                    callback(owner);
                    loop.settleDelivered(header);
                }
            };
        }

        // --- Posts and drain -----------------------------------------------

        /// Run `callback` on the next tick.
        pub fn post(
            loop: *Self,
            comptime T: type,
            comptime field: std.meta.FieldEnum(T),
            owner: *T,
            comptime callback: fn (*T) void,
        ) void {
            const post_cell = fieldOf(T, field, owner, Post);
            assert(post_cell.thunk == null);
            retain(ownerOf(T, owner));
            post_cell.thunk = PostThunk(T, @tagName(field), callback).run;
            loop.posts.push(post_cell);
        }

        fn PostThunk(comptime T: type, comptime name: []const u8, comptime callback: fn (*T) void) type {
            return struct {
                fn run(loop: *Self, post_cell: *Post) void {
                    assert(post_cell.thunk == null);
                    assert(post_cell.next == null);
                    const owner: *T = @alignCast(@fieldParentPtr(name, post_cell));
                    const header = ownerOf(T, owner);
                    release(header);
                    callback(owner);
                    loop.settleDelivered(header);
                }
            };
        }

        /// Begin an owner's teardown. Its callbacks keep running; once
        /// nothing of it is armed or queued, `on_drained` runs — never inside
        /// this call — and the owner may be released or reopened.
        pub fn close(loop: *Self, comptime T: type, owner: *T, comptime on_drained: fn (*T) void) void {
            const header = ownerOf(T, owner);
            assert(header.state == .open);
            header.state = .closing;
            header.drained = DrainThunk(T, on_drained).run;
            loop.settleReleased(header);
            assert(header.state == .closing or header.state == .drain_queued);
        }

        /// Return a drained (or never-closed, idle) owner to service.
        pub fn reopen(loop: *Self, comptime T: type, owner: *T) void {
            _ = loop;
            const header = ownerOf(T, owner);
            assert(header.in_flight == 0);
            assert(header.state == .drained or header.state == .open);
            header.* = .{};
        }

        fn DrainThunk(comptime T: type, comptime on_drained: fn (*T) void) type {
            return struct {
                fn run(loop: *Self, header: *Owner) void {
                    _ = loop;
                    assert(header.state == .drained);
                    assert(header.in_flight == 0);
                    const owner: *T = @alignCast(@fieldParentPtr(ownerField(T), header));
                    on_drained(owner);
                }
            };
        }

        // --- Buffer group --------------------------------------------------

        /// The bytes behind a delivered buffer id, valid until returned.
        pub fn bufferSlice(loop: *Self, buffer_id: u16) []u8 {
            assert(buffer_id < loop.buffer_checked_out.len);
            assert(loop.buffer_checked_out[buffer_id]);
            return loop.backend.bufferSlice(buffer_id);
        }

        /// Give a delivered buffer back to the group. A double return would
        /// let two receives alias one buffer, so it is an assertion.
        pub fn bufferReturn(loop: *Self, buffer_id: u16) void {
            assert(buffer_id < loop.buffer_checked_out.len);
            assert(loop.buffer_checked_out[buffer_id]);
            loop.buffer_checked_out[buffer_id] = false;
            loop.backend.bufferReturn(buffer_id);
        }

        pub fn bufferCount(loop: *const Self) u16 {
            assert(loop.buffer_checked_out.len <= buffer_count_max);
            return @intCast(loop.buffer_checked_out.len);
        }

        // --- Notifiers and synchronous socket calls ------------------------

        pub fn notifierInit(loop: *Self, notifier: *Notifier) contract.NotifierError!void {
            notifier.* = .{};
            try loop.backend.notifierInit(&notifier.state);
        }

        pub fn notifierDeinit(loop: *Self, notifier: *Notifier) void {
            loop.backend.notifierDeinit(&notifier.state);
        }

        /// The errno behind the last synchronous call that failed — `listen`,
        /// `udpBind`, `setNodelay`, `setLingerRst`, `notifierInit` — in the
        /// backend's numbering; zero if none has. What their named errors
        /// leave out, for a startup message or a pressure gauge.
        pub fn lastErrno(loop: *const Self) u16 {
            const errno = loop.backend.lastErrno();
            assert(errno < 4096);
            return errno;
        }

        /// A unix path that already exists is `AddressInUse`: zev never
        /// deletes a socket file, so removing a stale one is the caller's.
        pub fn listen(
            loop: *Self,
            address: *const types.Address,
            options: types.ListenOptions,
        ) types.ListenError!types.Listener {
            assert(options.backlog >= 1);
            if (address.* == .unix) {
                if (address.unix.len == 0) return error.NameTooLong;
                if (address.unix.len > unix_path_bytes_max) return error.NameTooLong;
            }
            return loop.backend.listen(address, options);
        }

        pub fn listenerAddress(loop: *Self, listener: types.Listener) types.IpAddress {
            assert(@backingInt(listener) >= 0);
            return loop.backend.listenerAddress(listener);
        }

        /// Only with no accept armed on it.
        pub fn closeListener(loop: *Self, listener: types.Listener) void {
            assert(@backingInt(listener) >= 0);
            loop.backend.closeListener(listener);
        }

        pub fn udpBind(loop: *Self, address: *const types.IpAddress) types.ListenError!types.UdpSocket {
            return loop.backend.udpBind(address);
        }

        pub fn udpAddress(loop: *Self, socket: types.UdpSocket) types.IpAddress {
            assert(@backingInt(socket) >= 0);
            const address = loop.backend.udpAddress(socket);
            assert(address.getPort() != 0);
            return address;
        }

        /// How many datagrams one `sendTo` may carry: 1 without UDP GSO.
        pub fn udpSegmentsMax(loop: *Self, socket: types.UdpSocket) u16 {
            const segments = loop.backend.udpSegmentsMax(socket);
            assert(segments >= 1);
            return segments;
        }

        /// Only with nothing armed on it.
        pub fn closeUdp(loop: *Self, socket: types.UdpSocket) void {
            assert(@backingInt(socket) >= 0);
            loop.backend.closeUdp(socket);
        }

        /// Synchronous. Only with nothing armed on the socket: an armed op
        /// would otherwise complete against a reused descriptor.
        pub fn closeSocket(loop: *Self, socket: types.Socket) void {
            assert(@backingInt(socket) >= 0);
            loop.backend.close(socket);
        }

        /// Force armed ops on the socket to complete: `.read` ends an armed
        /// receive with end of stream; `.write` sends FIN, so a send armed
        /// after it fails and the peer reads end of stream; `.both` does both.
        pub fn shutdown(loop: *Self, socket: types.Socket, how: types.ShutdownHow) void {
            assert(@backingInt(socket) >= 0);
            loop.backend.shutdown(socket, how);
        }

        pub fn setNodelay(loop: *Self, socket: types.Socket) types.SetOptionError!void {
            assert(@backingInt(socket) >= 0);
            return loop.backend.setNodelay(socket);
        }

        /// Make the next close send a reset instead of a FIN.
        pub fn setLingerRst(loop: *Self, socket: types.Socket) types.SetOptionError!void {
            assert(@backingInt(socket) >= 0);
            return loop.backend.setLingerRst(socket);
        }

        pub fn peerAddress(loop: *Self, socket: types.Socket) types.IpAddress {
            assert(@backingInt(socket) >= 0);
            return loop.backend.peerAddress(socket);
        }

        pub fn localAddress(loop: *Self, socket: types.Socket) types.IpAddress {
            assert(@backingInt(socket) >= 0);
            return loop.backend.localAddress(socket);
        }

        // --- Reflection ----------------------------------------------------

        fn ownerField(comptime T: type) []const u8 {
            comptime {
                const info = structInfo(T);
                var found: ?[]const u8 = null;
                for (info.field_names, info.field_types) |name, F| {
                    if (F != Owner) continue;
                    if (found != null) {
                        @compileError("zev: " ++ @typeName(T) ++ " embeds more than one zev Owner; " ++
                            "it must embed exactly one");
                    }
                    found = name;
                }
                return found orelse @compileError("zev: " ++ @typeName(T) ++ " embeds no zev Owner; " ++
                    "every type that arms ops, timers or posts embeds exactly one");
            }
        }

        fn ownerOf(comptime T: type, owner: *T) *Owner {
            return &@field(owner, ownerField(T));
        }

        fn fieldOf(
            comptime T: type,
            comptime field: std.meta.FieldEnum(T),
            owner: *T,
            comptime F: type,
        ) *F {
            const name = @tagName(field);
            comptime {
                if (@FieldType(T, name) != F) {
                    @compileError("zev: " ++ @typeName(T) ++ "." ++ name ++ " is " ++
                        @typeName(@FieldType(T, name)) ++ ", not a zev " ++ @typeName(F));
                }
            }
            return &@field(owner, name);
        }

        fn opOf(comptime T: type, comptime field: std.meta.FieldEnum(T), owner: *T) *Op {
            return fieldOf(T, field, owner, Op);
        }

        fn datagramOf(comptime T: type, comptime field: std.meta.FieldEnum(T), owner: *T) *DatagramOp {
            return fieldOf(T, field, owner, DatagramOp);
        }

        fn anyOpOf(comptime T: type, comptime field: std.meta.FieldEnum(T), owner: *T) *Op {
            const name = @tagName(field);
            if (@FieldType(T, name) == DatagramOp) {
                return &@field(owner, name).op;
            } else {
                return opOf(T, field, owner);
            }
        }

        fn countFields(comptime T: type, comptime F: type) u32 {
            var count: u32 = 0;
            for (structInfo(T).field_types) |Field| {
                if (Field == F) count += 1;
            }
            return count;
        }

        fn structInfo(comptime T: type) std.lang.Type.Struct {
            return switch (@typeInfo(T)) {
                .@"struct" => |info| info,
                else => @compileError("zev: " ++ @typeName(T) ++ " is not a struct; owners are structs"),
            };
        }
    };
}

/// An intrusive FIFO over nodes with a `next` field.
fn Fifo(comptime Node: type) type {
    return struct {
        const Self = @This();

        head: ?*Node = null,
        tail: ?*Node = null,
        count: u32 = 0,

        fn empty(fifo: *const Self) bool {
            assert((fifo.head == null) == (fifo.count == 0));
            return fifo.head == null;
        }

        fn push(fifo: *Self, node: *Node) void {
            assert(node.next == null);
            assert(fifo.tail != node);
            if (fifo.tail) |tail| {
                tail.next = node;
            } else {
                fifo.head = node;
            }
            fifo.tail = node;
            fifo.count += 1;
        }

        fn pop(fifo: *Self) ?*Node {
            const node = fifo.head orelse return null;
            fifo.head = node.next;
            if (fifo.head == null) fifo.tail = null;
            node.next = null;
            fifo.count -= 1;
            return node;
        }
    };
}
