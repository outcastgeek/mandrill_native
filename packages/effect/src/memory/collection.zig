//! Fixed-capacity regional collections that never grow beyond their startup bound.
const std = @import("std");
const types = @import("types.zig");

/// Preserves caller initialization failures separately from fixed-capacity memory refusals.
pub fn InitializationError(comptime E: type) type {
    return union(enum) {
        memory: types.MemoryError,
        init: E,
    };
}

/// Prepared, fixed-maximum contiguous vector backed strictly by caller-supplied storage.
/// Never reallocates or grows beyond its declared capacity.
pub fn FixedVector(comptime T: type) type {
    return struct {
        const Self = @This();

        items: []T,
        count: usize,

        /// Checked byte footprint and alignment for `cap` elements, excluding allocator headers.
        pub fn storageSpec(cap: usize) types.MemoryError!types.AllocationSpec {
            const size = std.math.mul(usize, cap, @sizeOf(T)) catch return error.ArithmeticOverflow;
            return .{
                .size = size,
                .alignment = @alignOf(T),
            };
        }

        /// Reserve backing for at most `cap` elements from `alloc`. Zero capacity performs no allocation.
        pub fn init(alloc: std.mem.Allocator, cap: usize) types.MemoryError!Self {
            _ = try storageSpec(cap);
            if (cap == 0) {
                return .{
                    .items = &.{},
                    .count = 0,
                };
            }
            const backing = alloc.alloc(T, cap) catch return error.CollectionReservationFailed;
            return .{
                .items = backing,
                .count = 0,
            };
        }

        /// Release backing back to the original allocator and reset this vector to empty.
        pub fn deinit(self: *Self, alloc: std.mem.Allocator) void {
            if (self.items.len > 0) {
                alloc.free(self.items);
            }
            self.* = .{
                .items = &.{},
                .count = 0,
            };
        }

        /// Append `value` if spare capacity remains. Never grows beyond `capacity()`.
        pub fn push(self: *Self, value: T) types.MemoryError!void {
            if (self.count >= self.items.len) return error.NoSlot;
            self.items[self.count] = value;
            self.count += 1;
        }

        /// Remove and return the last initialized element, or `null` if empty.
        pub fn pop(self: *Self) ?T {
            if (self.count == 0) return null;
            self.count -= 1;
            return self.items[self.count];
        }

        /// Borrow an initialized element by index, or `null` if out of bounds.
        pub fn get(self: *const Self, idx: usize) ?*const T {
            if (idx >= self.count) return null;
            return &self.items[idx];
        }

        /// Mutably borrow an initialized element by index, or `null` if out of bounds.
        pub fn getMut(self: *Self, idx: usize) ?*T {
            if (idx >= self.count) return null;
            return &self.items[idx];
        }

        /// Remove an element in O(1) by swapping with the tail element.
        pub fn swapRemove(self: *Self, idx: usize) ?T {
            if (idx >= self.count) return null;
            const removed = self.items[idx];
            self.count -= 1;
            if (idx < self.count) {
                self.items[idx] = self.items[self.count];
            }
            return removed;
        }

        /// Borrow only the initialized prefix in storage order.
        pub fn asSlice(self: *const Self) []const T {
            return self.items[0..self.count];
        }

        /// Mutably borrow only the initialized prefix in storage order.
        pub fn asMutableSlice(self: *Self) []T {
            return self.items[0..self.count];
        }

        /// Reset logical length to zero while retaining the fixed backing storage.
        pub fn clear(self: *Self) void {
            self.count = 0;
        }

        /// Return the number of initialized elements.
        pub fn len(self: *const Self) usize {
            return self.count;
        }

        /// Return the fixed maximum element capacity.
        pub fn capacity(self: *const Self) usize {
            return self.items.len;
        }

        /// Report whether no elements are currently stored.
        pub fn isEmpty(self: *const Self) bool {
            return self.count == 0;
        }
    };
}

/// Fixed-capacity associative index using linear lookup and zero rehashing.
pub fn FixedIndex(
    comptime K: type,
    comptime V: type,
    comptime eql: fn (K, K) bool,
) type {
    return struct {
        const Self = @This();

        pub const Entry = struct {
            key: K,
            value: V,
        };

        entries: FixedVector(Entry),

        /// Checked byte footprint and alignment for `cap` key-value entries.
        pub fn storageSpec(cap: usize) types.MemoryError!types.AllocationSpec {
            return FixedVector(Entry).storageSpec(cap);
        }

        /// Allocate fixed entry storage from `alloc`. Never grows or rehashes.
        pub fn init(alloc: std.mem.Allocator, cap: usize) types.MemoryError!Self {
            return .{
                .entries = try FixedVector(Entry).init(alloc, cap),
            };
        }

        /// Release backing back to `alloc` and reset this index to empty.
        pub fn deinit(self: *Self, alloc: std.mem.Allocator) void {
            self.entries.deinit(alloc);
        }

        /// Insert or replace `k -> v`. Fails with `error.NoSlot` if full and `k` is absent.
        pub fn put(self: *Self, k: K, v: V) types.MemoryError!void {
            for (self.entries.asMutableSlice()) |*entry| {
                if (eql(entry.key, k)) {
                    entry.value = v;
                    return;
                }
            }
            try self.entries.push(.{ .key = k, .value = v });
        }

        /// Borrow the value associated with `k`, or `null` if absent.
        pub fn get(self: *const Self, k: K) ?*const V {
            for (self.entries.asSlice()) |*entry| {
                if (eql(entry.key, k)) return &entry.value;
            }
            return null;
        }

        /// Mutably borrow the value associated with `k`, or `null` if absent.
        pub fn getMut(self: *Self, k: K) ?*V {
            for (self.entries.asMutableSlice()) |*entry| {
                if (eql(entry.key, k)) return &entry.value;
            }
            return null;
        }

        /// Remove `k` in O(1) via swap-remove after linear search. Returns whether an entry was removed.
        pub fn remove(self: *Self, k: K) bool {
            const slice = self.entries.asSlice();
            for (slice, 0..) |entry, idx| {
                if (eql(entry.key, k)) {
                    _ = self.entries.swapRemove(idx);
                    return true;
                }
            }
            return false;
        }

        /// Remove all entries while retaining fixed backing storage.
        pub fn clear(self: *Self) void {
            self.entries.clear();
        }

        /// Return the number of stored entries.
        pub fn len(self: *const Self) usize {
            return self.entries.len();
        }

        /// Return the fixed maximum number of entries.
        pub fn capacity(self: *const Self) usize {
            return self.entries.capacity();
        }

        /// Report whether no entries are currently stored.
        pub fn isEmpty(self: *const Self) bool {
            return self.entries.isEmpty();
        }
    };
}

fn eqlU32(a: u32, b: u32) bool {
    return a == b;
}

test "FixedVector enforces fixed capacity without growth" {
    var backing: [256]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&backing);
    var vec = try FixedVector(u32).init(fba.allocator(), 3);
    defer vec.deinit(fba.allocator());

    try std.testing.expect(vec.isEmpty());
    try std.testing.expectEqual(@as(usize, 3), vec.capacity());
    try vec.push(10);
    try vec.push(20);
    try vec.push(30);
    try std.testing.expectError(error.NoSlot, vec.push(40));
    try std.testing.expectEqual(@as(usize, 3), vec.len());
    try std.testing.expectEqual(@as(u32, 20), vec.get(1).?.*);
    vec.getMut(1).?.* = 25;
    try std.testing.expectEqualSlices(u32, &.{ 10, 25, 30 }, vec.asSlice());
    try std.testing.expectEqual(@as(?u32, 30), vec.pop());
    try std.testing.expectEqual(@as(usize, 2), vec.len());
    vec.clear();
    try std.testing.expect(vec.isEmpty());
    try std.testing.expectEqual(@as(?u32, null), vec.pop());
}

test "FixedIndex inserts updates looks up and removes linearly" {
    var backing: [256]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&backing);
    var idx = try FixedIndex(u32, u64, eqlU32).init(fba.allocator(), 2);
    defer idx.deinit(fba.allocator());

    try idx.put(1, 100);
    try idx.put(2, 200);
    try std.testing.expectError(error.NoSlot, idx.put(3, 300));
    try idx.put(1, 111);
    try std.testing.expectEqual(@as(u64, 111), idx.get(1).?.*);
    idx.getMut(2).?.* = 222;
    try std.testing.expectEqual(@as(u64, 222), idx.get(2).?.*);
    try std.testing.expect(idx.remove(1));
    try std.testing.expect(!idx.remove(1));
    try std.testing.expectEqual(@as(usize, 1), idx.len());
    try idx.put(3, 333);
    try std.testing.expectEqual(@as(u64, 333), idx.get(3).?.*);
}

test "InitializationError separates memory and initializer errors" {
    const Err = error{BadInput};
    const InitErr = InitializationError(Err);
    const mem_err: InitErr = .{ .memory = error.NoSlot };
    const init_err: InitErr = .{ .init = error.BadInput };
    try std.testing.expectEqual(InitErr.memory, std.meta.activeTag(mem_err));
    try std.testing.expectEqual(InitErr.init, std.meta.activeTag(init_err));
}
