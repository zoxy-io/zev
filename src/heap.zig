//! An indexed binary min-heap of intrusive nodes, ordered by `key_ns` then
//! by `sequence`. Each node records its own slot so removal and
//! decrease-key are O(log n) with no search. The slot array is the
//! caller's, sized once at init: the heap never allocates (§7).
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

        pub fn init(slots: []*Node) Self {
            assert(slots.len <= index_none);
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

        fn siftUp(heap: *Self, start: u32) void {
            assert(start < heap.count);
            assert(heap.nodes[start].heap_index == start);
            var slot = start;
            // Bounded by the tree's height: each pass halves `slot`.
            while (slot > 0) {
                const parent = (slot - 1) / 2;
                if (!before(heap.nodes[slot], heap.nodes[parent])) break;
                heap.swap(slot, parent);
                slot = parent;
            }
        }

        fn siftDown(heap: *Self, start: u32) void {
            assert(start < heap.count);
            assert(heap.nodes[start].heap_index == start);
            var slot = start;
            // Bounded by the tree's height: each pass at least doubles `slot`.
            while (true) { // lint:unbounded-ok — `slot` at least doubles each pass and stops below `count`.
                const left = slot * 2 + 1;
                if (left >= heap.count) break;
                const right = left + 1;
                var child = left;
                if (right < heap.count and before(heap.nodes[right], heap.nodes[left])) {
                    child = right;
                }
                if (!before(heap.nodes[child], heap.nodes[slot])) break;
                heap.swap(slot, child);
                slot = child;
            }
        }

        fn swap(heap: *Self, a: u32, b: u32) void {
            assert(a < heap.count);
            assert(b < heap.count);
            const node_a = heap.nodes[a];
            const node_b = heap.nodes[b];
            heap.place(node_b, a);
            heap.place(node_a, b);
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
