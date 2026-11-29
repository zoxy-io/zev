//! An indexed binary min-heap of intrusive nodes, ordered by `key_ns` then
//! by `sequence`. Each node records its own slot so removal and
//! decrease-key are O(log n) with no search. The slot array is the
//! caller's, sized once at init: the heap never allocates (§7).
//!
//! A sift moves a hole rather than swapping at every level: each node it
//! passes is stored once, and the sifting node once at the end.
//!
//! The sequence tiebreak makes the order of equal keys a property of the
//! library, so the simulator reproduces it exactly (§6).

const std = @import("std");

const assert = std.debug.assert;

/// `heap_index` of a node that is not in any heap.
pub const index_none: u32 = std.math.maxInt(u32);

pub fn Heap(comptime Node: type) type {
    comptime {
        for ([_][]const u8{ "key_ns", "sequence", "heap_index" }) |name| {
            if (!@hasField(Node, name)) {
                @compileError("zev heap: " ++ @typeName(Node) ++ " has no field '" ++ name ++ "'");
            }
        }
    }
    return struct {
        const Self = @This();

        nodes: []*Node,
        count: u32,

        /// Children per node: binary, on measurement (#7). On the bench host
        /// (Intel Core Ultra 7 258V, Linux 7.2.15), timer churn at 4,096
        /// timers ran 4.4% faster than with swapping sifts when a binary
        /// heap moves a hole, and only 2.1% faster when a 4-ary one does:
        /// its `siftDown` compares four children per level, each through a
        /// node pointer, which costs removal more than the halved height
        /// saves decrease-key.
        const arity: u32 = 2;

        comptime {
            assert(arity >= 2);
        }

        pub fn init(slots: []*Node) Self {
            assert(slots.len <= index_none);
            // `siftDown` computes `slot * arity + 1 + arity` in u32.
            assert(slots.len <= (index_none - 1) / arity);
            return .{ .nodes = slots, .count = 0 };
        }

        pub fn capacity(heap: *const Self) u32 {
            assert(heap.nodes.len <= index_none);
            assert(heap.count <= heap.nodes.len);
            return @intCast(heap.nodes.len);
        }

        pub fn peek(heap: *const Self) ?*Node {
            assert(heap.count <= heap.nodes.len);
            if (heap.count == 0) return null;
            assert(heap.nodes[0].heap_index == 0);
            return heap.nodes[0];
        }

        pub fn insert(heap: *Self, node: *Node) void {
            assert(node.heap_index == index_none);
            assert(heap.count < heap.nodes.len);
            const slot = heap.count;
            heap.count += 1;
            heap.place(node, slot);
            heap.siftUp(slot);
        }

        pub fn remove(heap: *Self, node: *Node) void {
            const slot = node.heap_index;
            assert(slot < heap.count);
            assert(heap.nodes[slot] == node);
            heap.count -= 1;
            node.heap_index = index_none;
            if (slot == heap.count) return;
            const last = heap.nodes[heap.count];
            heap.place(last, slot);
            heap.siftUp(slot);
            heap.siftDown(last.heap_index);
        }

        pub fn pop(heap: *Self) *Node {
            assert(heap.count >= 1);
            const top = heap.nodes[0];
            heap.remove(top);
            assert(top.heap_index == index_none);
            return top;
        }

        /// Restore order after `node.key_ns` moved earlier.
        pub fn decreased(heap: *Self, node: *Node) void {
            assert(node.heap_index < heap.count);
            assert(heap.nodes[node.heap_index] == node);
            heap.siftUp(node.heap_index);
        }

        fn place(heap: *Self, node: *Node, slot: u32) void {
            assert(slot < heap.count);
            assert(slot < heap.nodes.len);
            heap.nodes[slot] = node;
            node.heap_index = slot;
        }

        /// Moves `start`'s node up by shifting each later parent down into
        /// the hole, then stores the node once.
        fn siftUp(heap: *Self, start: u32) void {
            assert(start < heap.count);
            const node = heap.nodes[start];
            assert(node.heap_index == start);
            var slot = start;
            // Bounded by the tree's height: each pass divides `slot` by the arity.
            while (slot > 0) {
                const parent = (slot - 1) / arity;
                const above = heap.nodes[parent];
                if (!before(node, above)) break;
                heap.place(above, slot);
                slot = parent;
            }
            heap.place(node, slot);
            assert(heap.nodes[slot] == node);
        }

        /// Moves `start`'s node down by shifting its earliest child up into
        /// the hole at each level, then stores the node once. The node's
        /// `heap_index` still names `start` meanwhile: `before` asserts it
        /// is not `index_none`, and nothing outside the sift runs.
        fn siftDown(heap: *Self, start: u32) void {
            assert(start < heap.count);
            const node = heap.nodes[start];
            assert(node.heap_index == start);
            var slot = start;
            while (true) { // lint:unbounded-ok — `slot` at least multiplies by the arity each pass and stops below `count`.
                const first = slot * arity + 1;
                if (first >= heap.count) break;
                const end = @min(first + arity, heap.count);
                var child = first;
                var index = first + 1;
                // Bounded by the arity: at most `arity - 1` siblings.
                while (index < end) : (index += 1) {
                    if (before(heap.nodes[index], heap.nodes[child])) child = index;
                }
                const below = heap.nodes[child];
                if (!before(below, node)) break;
                heap.place(below, slot);
                slot = child;
            }
            heap.place(node, slot);
            assert(heap.nodes[slot] == node);
        }

        fn before(a: *const Node, b: *const Node) bool {
            assert(a != b);
            assert(a.heap_index != index_none);
            if (a.key_ns != b.key_ns) return a.key_ns < b.key_ns;
            return a.sequence < b.sequence;
        }
    };
}

const TestNode = struct {
    key_ns: u64,
    sequence: u32,
    heap_index: u32 = index_none,
};

test "heap: pops in key order, ties in sequence order" {
    var slots: [8]*TestNode = undefined;
    var heap = Heap(TestNode).init(&slots);
    var nodes = [_]TestNode{
        .{ .key_ns = 30, .sequence = 0 },
        .{ .key_ns = 10, .sequence = 1 },
        .{ .key_ns = 20, .sequence = 2 },
        .{ .key_ns = 10, .sequence = 3 },
    };
    for (&nodes) |*node| heap.insert(node);
    try std.testing.expectEqual(@as(u32, 4), heap.count);
    try std.testing.expectEqual(&nodes[1], heap.pop());
    try std.testing.expectEqual(&nodes[3], heap.pop());
    try std.testing.expectEqual(&nodes[2], heap.pop());
    try std.testing.expectEqual(&nodes[0], heap.pop());
    try std.testing.expect(heap.peek() == null);
}

test "heap: remove from the middle and decrease a key" {
    var slots: [8]*TestNode = undefined;
    var heap = Heap(TestNode).init(&slots);
    var nodes: [6]TestNode = undefined;
    for (&nodes, 0..) |*node, index| {
        node.* = .{ .key_ns = 100 + index * 10, .sequence = @intCast(index) };
        heap.insert(node);
    }
    heap.remove(&nodes[2]);
    try std.testing.expectEqual(index_none, nodes[2].heap_index);
    nodes[5].key_ns = 1;
    heap.decreased(&nodes[5]);
    try std.testing.expectEqual(&nodes[5], heap.pop());
    try std.testing.expectEqual(&nodes[0], heap.pop());
    try std.testing.expectEqual(&nodes[1], heap.pop());
    try std.testing.expectEqual(&nodes[3], heap.pop());
    try std.testing.expectEqual(&nodes[4], heap.pop());
    try std.testing.expectEqual(@as(u32, 0), heap.count);
}

test "heap: seeded inserts, removes and decreases keep every slot and the order" {
    const count = 64;
    var slots: [count]*TestNode = undefined;
    var heap = Heap(TestNode).init(&slots);
    var nodes: [count]TestNode = undefined;
    for (&nodes, 0..) |*node, index| node.* = .{ .key_ns = 0, .sequence = @intCast(index) };
    var prng = std.Random.DefaultPrng.init(0x7e5);
    const random = prng.random();
    var live: u32 = 0;
    for (0..4096) |_| {
        const node = &nodes[random.uintLessThan(u32, count)];
        if (node.heap_index == index_none) {
            // Few distinct keys, so the sequence tiebreak is exercised.
            node.key_ns = random.uintLessThan(u64, 16);
            heap.insert(node);
            live += 1;
        } else if (random.boolean()) {
            heap.remove(node);
            try std.testing.expectEqual(index_none, node.heap_index);
            live -= 1;
        } else if (node.key_ns > 0) {
            node.key_ns -= 1;
            heap.decreased(node);
        }
        try std.testing.expectEqual(live, heap.count);
        for (slots[0..heap.count], 0..) |slotted, slot| {
            try std.testing.expectEqual(@as(u32, @intCast(slot)), slotted.heap_index);
            // No node orders before its parent.
            if (slot > 0) try std.testing.expect(!ordersBefore(slotted, slots[(slot - 1) / 2]));
        }
    }
    var popped: u32 = 0;
    var previous: ?*TestNode = null;
    while (heap.count != 0) : (popped += 1) {
        const top = heap.pop();
        if (previous) |earlier| try std.testing.expect(ordersBefore(earlier, top));
        previous = top;
    }
    try std.testing.expectEqual(live, popped);
}

fn ordersBefore(a: *const TestNode, b: *const TestNode) bool {
    if (a.key_ns != b.key_ns) return a.key_ns < b.key_ns;
    return a.sequence < b.sequence;
}
