//! Fixed-capacity cleanup failure buffers and slot-pooled cleanup storage.
//!
//! `CleanupBuffer(E, retained_entries)` reserves its final entry strictly for
//! the `.cleanup_overflow` defect sentinel so cleanup overflow is always
//! recorded without heap allocation.

const std = @import("std");
const mem_types = @import("../memory/types.zig");
const mem = @import("../memory/memory.zig");
const pool = @import("../memory/pool.zig");
const outcome = @import("outcome.zig");

/// Summary of cleanup buffer retention and overflow state.
pub const OverflowSummary = struct {
    retained: usize,
    omitted: usize,
    saturated: bool,
    defect: ?outcome.Defect,
};

/// Bounded cleanup failure buffer with a dedicated final slot for `.cleanup_overflow`.
pub fn CleanupBuffer(comptime E: type, comptime retained_entries: usize) type {
    return struct {
        const Self = @This();
        pub const Entry = outcome.CleanupFailure(E);
        pub const retained_capacity: usize = retained_entries;
        pub const overflow_slot_index: usize = retained_entries;

        entries: [retained_entries + 1]Entry = undefined,
        len: usize = 0,
        omitted: usize = 0,
        saturated: bool = false,

        pub fn init() Self {
            return .{
                .entries = undefined,
                .len = 0,
                .omitted = 0,
                .saturated = false,
            };
        }

        /// Append a cleanup failure. Once `retained_entries` slots are occupied,
        /// subsequent failures are discarded, counted in `omitted`, and the
        /// dedicated final slot records a `.cleanup_overflow` defect sentinel.
        pub fn push(self: *Self, failure: Entry) void {
            if (self.len < retained_entries) {
                self.entries[self.len] = failure;
                self.len += 1;
                return;
            }
            var dropped = failure;
            dropped.deinit();
            self.omitted += 1;
            if (!self.saturated) {
                self.saturated = true;
                self.entries[overflow_slot_index] = .{
                    .release_defect = outcome.Defect.cleanup_overflow(
                        "cleanup failure buffer saturated; additional cleanup failures omitted",
                    ),
                };
            }
        }

        /// Returns all recorded cleanup failures, including the dedicated
        /// `.cleanup_overflow` sentinel in the final slot when saturated.
        pub fn asSlice(self: *const Self) []const Entry {
            if (self.saturated) {
                return self.entries[0 .. retained_entries + 1];
            }
            return self.entries[0..self.len];
        }

        /// Releases any owned payloads stored in active entries and resets the buffer.
        pub fn clear(self: *Self) void {
            var i: usize = 0;
            while (i < self.len) : (i += 1) {
                self.entries[i].deinit();
            }
            if (self.saturated) {
                self.entries[overflow_slot_index].deinit();
            }
            self.len = 0;
            self.omitted = 0;
            self.saturated = false;
        }

        /// Returns a summary of retained entries, omitted failures, and overflow status.
        pub fn overflowSummary(self: *const Self) OverflowSummary {
            return .{
                .retained = self.len,
                .omitted = self.omitted,
                .saturated = self.saturated,
                .defect = if (self.saturated) self.entries[overflow_slot_index].release_defect else null,
            };
        }
    };
}

/// Fixed-capacity pool of `CleanupBuffer(E, retained_entries)` backed by
/// `SlotPool` behind a private opaque handle.
pub fn CleanupPool(comptime E: type, comptime retained_entries: usize) type {
    return struct {
        const Self = @This();
        pub const Buffer = CleanupBuffer(E, retained_entries);
        const BackingPool = pool.SlotPool(Buffer);

        /// Private opaque handle preventing callers from fabricating or copying
        /// pool backing storage by value.
        const Inner = opaque {};

        handle: *Inner,

        fn fromBacking(backing: BackingPool) Self {
            return .{ .handle = @ptrCast(backing.handle) };
        }

        fn toBacking(self: Self) BackingPool {
            return .{ .handle = @ptrCast(self.handle) };
        }

        /// Exclusive checked-out lease over a `CleanupBuffer`. Automatically
        /// clears the buffer when released.
        pub const Lease = struct {
            pub const effect_output_owner_witness = true;
            pub const effect_owned_payload = true;

            inner: BackingPool.Lease,

            pub fn buffer(self: Lease) *Buffer {
                return self.inner.valuePtr();
            }

            pub fn bufferConst(self: Lease) *const Buffer {
                return self.inner.valueConstPtr();
            }

            pub fn release(self: *Lease) void {
                if (self.inner.inner == null) return;
                self.inner.valuePtr().clear();
                self.inner.release();
            }

            pub fn deinit(self: *Lease) void {
                self.release();
            }
        };

        /// Exact single-allocation specification required for `count` cleanup buffers.
        pub fn storageSpec(comptime count: usize) mem_types.AllocationSpec {
            return BackingPool.storageSpec(count);
        }

        /// Prepare a fixed-capacity pool of `count` cleanup buffers in a single allocation.
        pub fn prepare(alloc: std.mem.Allocator, count: usize) mem_types.MemoryError!Self {
            const initFn = struct {
                fn call(_: void, _: usize) mem_types.MemoryError!Buffer {
                    return Buffer.init();
                }
            }.call;
            const backing = try BackingPool.prepare(alloc, count, {}, initFn);
            return fromBacking(backing);
        }

        /// Prepare a fixed-capacity pool of `count` cleanup buffers inside `preparing`'s `region`.
        pub fn prepareIn(
            preparing: *const mem.PreparingMemory,
            region: mem_types.RegionId,
            count: usize,
        ) mem_types.MemoryError!Self {
            const alloc = try preparing.allocator(region);
            return prepare(alloc, count);
        }

        /// Check out an exclusive cleared `CleanupBuffer` lease without allocating.
        pub fn tryCheckout(self: Self) mem_types.MemoryError!Lease {
            const lease = try self.toBacking().tryCheckout();
            lease.valuePtr().clear();
            return .{ .inner = lease };
        }

        /// Close the pool to new checkouts while allowing active leases to release cleanly.
        pub fn close(self: Self) void {
            self.toBacking().close();
        }

        /// Return a consistent snapshot of pool utilization and admission counters.
        pub fn usage(self: Self) pool.SlotPoolUsage {
            return self.toBacking().usage();
        }

        /// Clear all slot buffers and free the backing slab.
        pub fn deinit(self: *Self, alloc: std.mem.Allocator) void {
            var backing = self.toBacking();
            backing.deinit(alloc, Buffer.clear);
            self.handle = undefined;
        }
    };
}

test "CleanupBuffer dedicates final slot to cleanup_overflow and CleanupPool reuses slots" {
    const Pool = CleanupPool(u32, 2);
    const spec = Pool.storageSpec(2);
    var backing: [spec.size + spec.alignment]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&backing);

    var cp = try Pool.prepare(fba.allocator(), 2);
    defer cp.deinit(fba.allocator());

    var lease = try cp.tryCheckout();
    const buf = lease.buffer();

    buf.push(.{ .release_failure = 1 });
    buf.push(.{ .release_failure = 2 });
    try std.testing.expectEqual(@as(usize, 2), buf.asSlice().len);
    try std.testing.expect(!buf.overflowSummary().saturated);

    buf.push(.{ .release_failure = 3 });
    buf.push(.release_interrupted);

    const slice = buf.asSlice();
    try std.testing.expectEqual(@as(usize, 3), slice.len);
    try std.testing.expectEqual(@as(u32, 1), slice[0].release_failure);
    try std.testing.expectEqual(@as(u32, 2), slice[1].release_failure);
    try std.testing.expectEqual(outcome.Defect.Kind.cleanup_overflow, slice[2].release_defect.kind);

    const summary = buf.overflowSummary();
    try std.testing.expect(summary.saturated);
    try std.testing.expectEqual(@as(usize, 2), summary.retained);
    try std.testing.expectEqual(@as(usize, 2), summary.omitted);

    lease.release();

    var lease2 = try cp.tryCheckout();
    try std.testing.expectEqual(@as(usize, 0), lease2.bufferConst().asSlice().len);
    lease2.release();

    cp.close();
    try std.testing.expectError(error.Closed, cp.tryCheckout());
}
