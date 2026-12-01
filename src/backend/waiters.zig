//! The kqueue backend's waiter chains (DESIGN.md §9). kqueue holds one
//! registration per descriptor and filter, so ops that wait on the same
//! pair — many datagram receives on one socket — wait in one FIFO chain
//! under that key, and readiness retries the whole chain. The chains live
//! apart from Kqueue.zig, which only Darwin compiles, so that their bounds
//! are tested on every host. They touch no OS interface: they link nodes
//! the caller embeds.

const builtin = @import("builtin");
const std = @import("std");

const assert = std.debug.assert;

/// Chains of `Node`s keyed by a `u64`: open addressing over arrays sized
/// at init to twice the completion budget, so it never fills and never
/// allocates (DESIGN.md §7). A chain keeps its tail, so joining one is
/// O(1): a readiness event that sends n waiters back to wait rebuilds their
/// chain in O(n) link writes, not O(n²) link walks.
pub fn Waiters(comptime Node: type) type {
    comptime {
        if (!@hasField(Node, "next_waiter")) {
            @compileError("zev: " ++ @typeName(Node) ++ " has no next_waiter field; waiter chains link through it");
        }
        if (@FieldType(Node, "next_waiter") != ?*Node) {
            @compileError("zev: " ++ @typeName(Node) ++ ".next_waiter must be ?*" ++ @typeName(Node));
        }
    }
    return struct {
        const Self = @This();

        keys: []u64,
        heads: []?*Node,
        tails: []?*Node,
        mask: u64,
        /// Links followed walking a chain, in tests: the bound they check.
        steps: if (builtin.is_test) u64 else void,

        const empty: u64 = std.math.maxInt(u64);

        pub fn init(allocator: std.mem.Allocator, entries: u32) error{OutOfMemory}!Self {
            assert(entries >= 1);
            const capacity = std.math.ceilPowerOfTwoAssert(u64, @as(u64, entries) * 2);
            const keys = try allocator.alloc(u64, capacity);
            errdefer allocator.free(keys);
            const heads = try allocator.alloc(?*Node, capacity);
            errdefer allocator.free(heads);
            const tails = try allocator.alloc(?*Node, capacity);
            @memset(keys, empty);
            @memset(heads, null);
            @memset(tails, null);
            return .{
                .keys = keys,
                .heads = heads,
                .tails = tails,
                .mask = capacity - 1,
                .steps = if (builtin.is_test) 0 else {},
            };
        }

        pub fn deinit(waiters: *Self, allocator: std.mem.Allocator) void {
            assert(waiters.keys.len == waiters.heads.len);
            assert(waiters.keys.len == waiters.tails.len);
            allocator.free(waiters.tails);
            allocator.free(waiters.heads);
            allocator.free(waiters.keys);
        }

        pub fn find(waiters: *const Self, key: u64) ?usize {
            var slot = waiters.slotOf(key);
            for (0..waiters.keys.len) |_| {
                if (waiters.keys[slot] == empty) return null;
                if (waiters.keys[slot] == key) return slot;
                slot = (slot + 1) & waiters.mask;
            }
            return null;
        }

        /// A new chain of one, under a key no chain holds.
        pub fn insert(waiters: *Self, key: u64, node: *Node) void {
            assert(waiters.find(key) == null);
            assert(node.next_waiter == null);
            var slot = waiters.slotOf(key);
            for (0..waiters.keys.len) |_| {
                if (waiters.keys[slot] == empty) {
                    waiters.keys[slot] = key;
                    waiters.heads[slot] = node;
                    waiters.tails[slot] = node;
                    return;
                }
                slot = (slot + 1) & waiters.mask;
            }
            unreachable; // Twice the completion budget: never full.
        }

        /// Join the end of the chain at `index`, through its tail.
        pub fn append(waiters: *Self, index: usize, node: *Node) void {
            assert(waiters.keys[index] != empty);
            assert(node.next_waiter == null);
            const tail = waiters.tails[index].?;
            assert(tail.next_waiter == null);
            assert(tail != node);
            tail.next_waiter = node;
            waiters.tails[index] = node;
        }

        /// The whole chain at `index`, oldest first, out of the table.
        pub fn take(waiters: *Self, index: usize) *Node {
            assert(waiters.keys[index] != empty);
            const head = waiters.heads[index].?;
            assert(waiters.tails[index].?.next_waiter == null);
            waiters.remove(index);
            return head;
        }

        /// Leave the chain at `index` from wherever `node` is in it. True
        /// when it was the last: the chain is gone from the table, and the
        /// caller's registration with it.
        pub fn unlink(waiters: *Self, index: usize, node: *Node) bool {
            assert(waiters.keys[index] != empty);
            const head = waiters.heads[index].?;
            defer node.next_waiter = null;
            if (head == node) {
                if (node.next_waiter) |next| {
                    // The key names the chain, not the node: it stays.
                    waiters.heads[index] = next;
                    return false;
                }
                assert(waiters.tails[index] == node);
                waiters.remove(index);
                return true;
            }
            var previous = head;
            var steps: u32 = 0;
            while (previous.next_waiter != node) : (steps += 1) {
                assert(steps < std.math.maxInt(u32));
                previous = previous.next_waiter.?;
            }
            if (builtin.is_test) waiters.steps += steps;
            previous.next_waiter = node.next_waiter;
            if (waiters.tails[index] == node) waiters.tails[index] = previous;
            return false;
        }

        fn slotOf(waiters: *const Self, key: u64) u64 {
            assert(key != empty);
            return ((key *% 0x9e3779b97f4a7c15) >> 32) & waiters.mask;
        }

        /// Backward-shift deletion: no tombstones, so `find` stays exact.
        fn remove(waiters: *Self, index: usize) void {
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
                    waiters.tails[hole] = waiters.tails[probe];
                    hole = probe;
                }
                probe = (probe + 1) & waiters.mask;
            }
            waiters.keys[hole] = empty;
            waiters.heads[hole] = null;
            waiters.tails[hole] = null;
        }
    };
}

const testing = std.testing;

const TestNode = struct {
    id: u8,
    next_waiter: ?*TestNode = null,
};

/// The chain at `key`, by id, oldest first.
fn chainIds(waiters: *Waiters(TestNode), key: u64, ids: []u8) []u8 {
    var node = waiters.heads[waiters.find(key).?];
    var count: usize = 0;
    while (node) |waiter| : (count += 1) {
        assert(count < ids.len);
        ids[count] = waiter.id;
        node = waiter.next_waiter;
    }
    return ids[0..count];
}

test "waiters: a chain rebuilt after readiness takes no walks, and keeps its order" {
    var waiters = try Waiters(TestNode).init(testing.allocator, 16);
    defer waiters.deinit(testing.allocator);
    var nodes: [8]TestNode = undefined;
    for (&nodes, 0..) |*node, index| node.* = .{ .id = @intCast(index) };
    const key: u64 = 7 << 1;
    waiters.insert(key, &nodes[0]);
    for (nodes[1..]) |*node| waiters.append(waiters.find(key).?, node);

    // Readiness, as `onEvent` takes it: the whole chain leaves the table,
    // the oldest waiter is satisfied, and every other one, still blocked,
    // waits again in turn.
    var node: ?*TestNode = waiters.take(waiters.find(key).?);
    try testing.expectEqual(@as(?usize, null), waiters.find(key));
    var retried: u32 = 0;
    while (node) |waiter| : (retried += 1) {
        assert(retried < nodes.len);
        node = waiter.next_waiter;
        waiter.next_waiter = null;
        if (waiter.id == 0) continue;
        if (waiters.find(key)) |index| waiters.append(index, waiter) else waiters.insert(key, waiter);
    }
    var ids: [8]u8 = undefined;
    try testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4, 5, 6, 7 }, chainIds(&waiters, key, &ids));
    // Building the chain of eight and rebuilding the seven followed no
    // link: walking to the tail would have taken 21 + 15.
    try testing.expectEqual(@as(u64, 0), waiters.steps);
}

test "waiters: a waiter leaves from the head, the middle or the tail, and the last takes the chain" {
    var waiters = try Waiters(TestNode).init(testing.allocator, 16);
    defer waiters.deinit(testing.allocator);
    var nodes: [5]TestNode = undefined;
    for (&nodes, 0..) |*node, index| node.* = .{ .id = @intCast(index) };
    const key: u64 = (9 << 1) | 1;
    waiters.insert(key, &nodes[0]);
    for (nodes[1..4]) |*node| waiters.append(waiters.find(key).?, node);
    var ids: [5]u8 = undefined;

    try testing.expect(!waiters.unlink(waiters.find(key).?, &nodes[2]));
    try testing.expectEqualSlices(u8, &.{ 0, 1, 3 }, chainIds(&waiters, key, &ids));
    // The tail leaves: the next waiter joins after the new tail.
    try testing.expect(!waiters.unlink(waiters.find(key).?, &nodes[3]));
    waiters.append(waiters.find(key).?, &nodes[4]);
    try testing.expectEqualSlices(u8, &.{ 0, 1, 4 }, chainIds(&waiters, key, &ids));
    // The head leaves: the key stays, naming the rest.
    try testing.expect(!waiters.unlink(waiters.find(key).?, &nodes[0]));
    try testing.expectEqualSlices(u8, &.{ 1, 4 }, chainIds(&waiters, key, &ids));
    try testing.expect(!waiters.unlink(waiters.find(key).?, &nodes[4]));
    // The last leaves, and the chain with it.
    try testing.expect(waiters.unlink(waiters.find(key).?, &nodes[1]));
    try testing.expectEqual(@as(?usize, null), waiters.find(key));
    for (nodes) |node| try testing.expectEqual(@as(?*TestNode, null), node.next_waiter);
}
