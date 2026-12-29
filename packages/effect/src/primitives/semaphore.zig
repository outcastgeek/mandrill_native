//! Domain-tagged, strictly budgeted weighted FIFO `Semaphore` and fixed-bound
//! `PartitionedSemaphore`.
//!
//! All waiter tables and per-partition semaphores are pre-allocated once during
//! `prepare`. Zero heap allocations occur on `tryAcquire`, `acquire`, or
//! `release`. Callers hold only a private opaque handle so backing storage
//! cannot be copied or constructed by value.

const std = @import("std");
const mem_types = @import("../memory/types.zig");
const collection = @import("../memory/collection.zig");
const io_types = @import("../io/types.zig");
const cancellation = @import("../core/cancellation.zig");

const NONE_INDEX: usize = std.math.maxInt(usize);

/// Typed error set for semaphore capacity, lifecycle, contention, and release violations.
pub const SemaphoreError = error{
    InvalidCapacity,
    Shutdown,
    InvalidRelease,
    Busy,
};

/// Combined error set for blocking acquisitions that observe cooperative cancellation.
pub const AcquireError = SemaphoreError || error{Interrupted};

const WaiterState = enum(u8) {
    free,
    waiting,
    granted,
    shutdown,
};

const WaiterNode = struct {
    permits: usize,
    state: WaiterState,
    prev: usize,
    next: usize,
    next_free: usize,
};

const SlabLayout = struct {
    waiters_offset: usize,
    total_bytes: usize,
    slab_align: usize,
};

fn checkedAlignForward(offset: usize, alignment: usize) mem_types.MemoryError!usize {
    if (alignment == 0 or !std.math.isPowerOfTwo(alignment)) return error.InvalidLayout;
    const mask = alignment - 1;
    const bumped = std.math.add(usize, offset, mask) catch return error.ArithmeticOverflow;
    return bumped & ~mask;
}

fn computeSlabLayout(comptime InnerLayoutType: type, max_waiters: usize) mem_types.MemoryError!SlabLayout {
    const slab_align = @max(@alignOf(InnerLayoutType), @alignOf(WaiterNode));
    const waiters_offset = try checkedAlignForward(@sizeOf(InnerLayoutType), @alignOf(WaiterNode));
    const waiters_bytes = std.math.mul(usize, max_waiters, @sizeOf(WaiterNode)) catch return error.ArithmeticOverflow;
    const total_bytes = std.math.add(usize, waiters_offset, waiters_bytes) catch return error.ArithmeticOverflow;
    return .{
        .waiters_offset = waiters_offset,
        .total_bytes = total_bytes,
        .slab_align = slab_align,
    };
}

/// Domain-tagged, weighted FIFO permit semaphore with a pre-allocated waiter table.
pub fn Semaphore(comptime domain: io_types.IoDomainId) type {
    return struct {
        const Self = @This();

        /// Compile-time I/O domain tag this semaphore is bound to.
        pub const io_domain: io_types.IoDomainId = domain;

        /// Private opaque handle preventing by-value copying or direct construction.
        const Inner = opaque {};

        const InnerLayout = struct {
            io: std.Io,
            mutex: std.Io.Mutex,
            cond: std.Io.Condition,
            capacity: usize,
            available: usize,
            max_waiters: usize,
            active_waiters: usize,
            head: usize,
            tail: usize,
            free_head: usize,
            closed: bool,
            waiters_offset: usize,
            total_bytes: usize,
            slab_align: usize,

            fn basePtr(self: *InnerLayout) [*]u8 {
                return @ptrCast(self);
            }

            fn waitersSlice(self: *InnerLayout) []WaiterNode {
                if (self.max_waiters == 0) return &.{};
                const raw = self.basePtr() + self.waiters_offset;
                const ptr: [*]WaiterNode = @ptrCast(@alignCast(raw));
                return ptr[0..self.max_waiters];
            }

            fn allocWaiterLocked(self: *InnerLayout, permits: usize) SemaphoreError!usize {
                const idx = self.free_head;
                if (idx == NONE_INDEX) return error.Busy;
                const waiters = self.waitersSlice();
                const node = &waiters[idx];
                self.free_head = node.next_free;
                node.* = .{
                    .permits = permits,
                    .state = .waiting,
                    .prev = self.tail,
                    .next = NONE_INDEX,
                    .next_free = NONE_INDEX,
                };
                if (self.tail != NONE_INDEX) {
                    waiters[self.tail].next = idx;
                } else {
                    self.head = idx;
                }
                self.tail = idx;
                self.active_waiters += 1;
                return idx;
            }

            fn unlinkQueueLocked(self: *InnerLayout, idx: usize) void {
                const waiters = self.waitersSlice();
                const node = &waiters[idx];
                if (node.prev != NONE_INDEX) {
                    waiters[node.prev].next = node.next;
                } else if (self.head == idx) {
                    self.head = node.next;
                }
                if (node.next != NONE_INDEX) {
                    waiters[node.next].prev = node.prev;
                } else if (self.tail == idx) {
                    self.tail = node.prev;
                }
                node.prev = NONE_INDEX;
                node.next = NONE_INDEX;
            }

            fn freeWaiterLocked(self: *InnerLayout, idx: usize) void {
                const waiters = self.waitersSlice();
                const node = &waiters[idx];
                node.state = .free;
                node.permits = 0;
                node.prev = NONE_INDEX;
                node.next = NONE_INDEX;
                node.next_free = self.free_head;
                self.free_head = idx;
                self.active_waiters -= 1;
            }

            fn drainWaitersLocked(self: *InnerLayout) bool {
                const waiters = self.waitersSlice();
                var woke = false;
                while (self.head != NONE_INDEX) {
                    const idx = self.head;
                    const node = &waiters[idx];
                    if (node.permits > self.available) break;
                    self.available -= node.permits;
                    self.unlinkQueueLocked(idx);
                    node.state = .granted;
                    woke = true;
                }
                return woke;
            }
        };

        handle: *Inner,

        fn layoutPtr(handle: *Inner) *InnerLayout {
            return @ptrCast(@alignCast(handle));
        }

        fn toHandle(layout: *InnerLayout) *Inner {
            return @ptrCast(layout);
        }

        fn onCancel(ptr: *anyopaque) void {
            const inner: *InnerLayout = @ptrCast(@alignCast(ptr));
            inner.mutex.lockUncancelable(inner.io);
            inner.cond.broadcast(inner.io);
            inner.mutex.unlock(inner.io);
        }

        /// Exact single-allocation byte size and alignment for `max_waiters` queued waiters.
        pub fn storageSpec(comptime max_waiters: usize) mem_types.AllocationSpec {
            const layout = computeSlabLayout(InnerLayout, max_waiters) catch {
                @compileError("Semaphore.storageSpec overflowed usize");
            };
            return .{
                .size = layout.total_bytes,
                .alignment = layout.slab_align,
            };
        }

        /// Prepare a semaphore with `permits` initial/maximum permits and a fixed table
        /// of `max_waiters` FIFO waiter slots in a single contiguous allocation.
        pub fn prepare(
            alloc: std.mem.Allocator,
            io: std.Io,
            permits: usize,
            max_waiters: usize,
        ) (mem_types.MemoryError || SemaphoreError)!Self {
            if (permits == 0) return error.InvalidCapacity;
            const layout = try computeSlabLayout(InnerLayout, max_waiters);
            const alignment = std.mem.Alignment.fromByteUnits(layout.slab_align);
            const raw = alloc.rawAlloc(layout.total_bytes, alignment, @returnAddress()) orelse
                return error.CollectionReservationFailed;

            const inner: *InnerLayout = @ptrCast(@alignCast(raw));
            inner.* = .{
                .io = io,
                .mutex = .init,
                .cond = .init,
                .capacity = permits,
                .available = permits,
                .max_waiters = max_waiters,
                .active_waiters = 0,
                .head = NONE_INDEX,
                .tail = NONE_INDEX,
                .free_head = if (max_waiters > 0) 0 else NONE_INDEX,
                .closed = false,
                .waiters_offset = layout.waiters_offset,
                .total_bytes = layout.total_bytes,
                .slab_align = layout.slab_align,
            };

            const waiters = inner.waitersSlice();
            for (waiters, 0..) |*node, idx| {
                node.* = .{
                    .permits = 0,
                    .state = .free,
                    .prev = NONE_INDEX,
                    .next = NONE_INDEX,
                    .next_free = if (idx + 1 < max_waiters) idx + 1 else NONE_INDEX,
                };
            }

            return .{ .handle = toHandle(inner) };
        }

        /// Attempt to acquire `n` permits without blocking, preserving strict FIFO fairness.
        pub fn tryAcquire(self: Self, n: usize) SemaphoreError!bool {
            const inner = layoutPtr(self.handle);
            inner.mutex.lockUncancelable(inner.io);
            defer inner.mutex.unlock(inner.io);

            if (inner.closed) return error.Shutdown;
            if (n == 0) return true;
            if (n > inner.capacity) return error.InvalidCapacity;

            if (inner.head == NONE_INDEX and inner.available >= n) {
                inner.available -= n;
                return true;
            }
            return false;
        }

        /// Acquire `n` permits in strict FIFO order, suspending on the semaphore's
        /// bound `std.Io` until granted, cancelled, or shut down. Zero heap allocation.
        pub fn acquire(
            self: Self,
            n: usize,
            cancel: ?*cancellation.Cancellation,
        ) AcquireError!void {
            const inner = layoutPtr(self.handle);

            // Fast path & waiter reservation under lock.
            const waiter_idx: usize = blk: {
                inner.mutex.lockUncancelable(inner.io);
                defer inner.mutex.unlock(inner.io);

                if (inner.closed) return error.Shutdown;
                if (n == 0) return;
                if (n > inner.capacity) return error.InvalidCapacity;

                if (inner.head == NONE_INDEX and inner.available >= n) {
                    inner.available -= n;
                    return;
                }
                if (cancel) |tok| {
                    if (tok.isRequested()) return error.Interrupted;
                }
                break :blk try inner.allocWaiterLocked(n);
            };

            // Register cancellation callback outside `inner.mutex` to avoid lock inversion.
            var reg: cancellation.Cancellation.Registration = undefined;
            if (cancel) |tok| {
                tok.register(&reg, @ptrCast(inner), onCancel);
            }
            defer if (cancel != null) reg.unregister();

            inner.mutex.lockUncancelable(inner.io);
            defer inner.mutex.unlock(inner.io);

            const waiters = inner.waitersSlice();
            while (true) {
                const state = waiters[waiter_idx].state;
                if (state == .granted) {
                    inner.freeWaiterLocked(waiter_idx);
                    return;
                }
                if (state == .shutdown) {
                    inner.freeWaiterLocked(waiter_idx);
                    return error.Shutdown;
                }
                if (cancel) |tok| {
                    if (tok.isRequested()) {
                        inner.unlinkQueueLocked(waiter_idx);
                        inner.freeWaiterLocked(waiter_idx);
                        if (inner.drainWaitersLocked()) {
                            inner.cond.broadcast(inner.io);
                        }
                        return error.Interrupted;
                    }
                }
                inner.cond.waitUncancelable(inner.io, &inner.mutex);
            }
        }

        /// Release `n` permits back to the semaphore and wake eligible FIFO waiters.
        pub fn release(self: Self, n: usize) SemaphoreError!void {
            const inner = layoutPtr(self.handle);
            inner.mutex.lockUncancelable(inner.io);
            defer inner.mutex.unlock(inner.io);

            if (n == 0) return;
            if (n > inner.capacity - inner.available) return error.InvalidRelease;
            inner.available += n;
            if (inner.drainWaitersLocked()) {
                inner.cond.broadcast(inner.io);
            }
        }

        /// Return the number of currently available permits.
        pub fn available(self: Self) usize {
            const inner = layoutPtr(self.handle);
            inner.mutex.lockUncancelable(inner.io);
            defer inner.mutex.unlock(inner.io);
            return inner.available;
        }

        /// Close the semaphore and fail all queued waiters with `error.Shutdown`.
        pub fn close(self: Self) void {
            const inner = layoutPtr(self.handle);
            inner.mutex.lockUncancelable(inner.io);
            defer inner.mutex.unlock(inner.io);

            if (inner.closed) return;
            inner.closed = true;

            const waiters = inner.waitersSlice();
            var cur = inner.head;
            while (cur != NONE_INDEX) {
                const next = waiters[cur].next;
                waiters[cur].prev = NONE_INDEX;
                waiters[cur].next = NONE_INDEX;
                waiters[cur].state = .shutdown;
                cur = next;
            }
            inner.head = NONE_INDEX;
            inner.tail = NONE_INDEX;
            inner.cond.broadcast(inner.io);
        }

        /// Free the backing slab. All blocked waiters must have exited first.
        pub fn deinit(self: *Self, alloc: std.mem.Allocator) void {
            const inner = layoutPtr(self.handle);
            self.close();
            std.debug.assert(inner.active_waiters == 0);
            const total_bytes = inner.total_bytes;
            const alignment = std.mem.Alignment.fromByteUnits(inner.slab_align);
            const raw: [*]u8 = @ptrCast(inner);
            alloc.rawFree(raw[0..total_bytes], alignment, @returnAddress());
            self.handle = undefined;
        }
    };
}

/// Domain-tagged keyed semaphore over a fixed-capacity `FixedIndex` of
/// pre-prepared per-key semaphores. Zero dynamic map growth and zero runtime
/// heap allocations.
pub fn PartitionedSemaphore(
    comptime K: type,
    comptime domain: io_types.IoDomainId,
    comptime eql: fn (K, K) bool,
) type {
    const Sem = Semaphore(domain);
    const Index = collection.FixedIndex(K, usize, eql);

    const PartitionSlot = struct {
        sem: Sem,
        active_users: usize,
        in_use: bool,
    };

    return struct {
        const Self = @This();

        pub const io_domain: io_types.IoDomainId = domain;

        const Inner = opaque {};

        const InnerLayout = struct {
            io: std.Io,
            mutex: std.Io.Mutex,
            permits_per_key: usize,
            closed: bool,
            index: Index,
            slots: []PartitionSlot,

            fn claimSlotLocked(self: *InnerLayout, key: K) SemaphoreError!usize {
                if (self.closed) return error.Shutdown;
                if (self.index.get(key)) |slot_idx| {
                    self.slots[slot_idx.*].active_users += 1;
                    return slot_idx.*;
                }
                for (self.slots, 0..) |*slot, idx| {
                    if (!slot.in_use) {
                        self.index.put(key, idx) catch return error.Busy;
                        slot.in_use = true;
                        slot.active_users = 1;
                        return idx;
                    }
                }
                return error.Busy;
            }

            fn maybeReclaimLocked(self: *InnerLayout, key: K, slot_idx: usize) void {
                const slot = &self.slots[slot_idx];
                if (slot.active_users > 0) {
                    slot.active_users -= 1;
                }
                if (slot.active_users == 0 and slot.sem.available() == self.permits_per_key) {
                    _ = self.index.remove(key);
                    slot.in_use = false;
                }
            }
        };

        handle: *Inner,

        fn layoutPtr(handle: *Inner) *InnerLayout {
            return @ptrCast(@alignCast(handle));
        }

        /// Prepare a fixed-bound partitioned semaphore with `max_partitions` slots,
        /// each pre-initialized with `permits_per_key` permits and `max_waiters_per_key` waiters.
        pub fn prepare(
            alloc: std.mem.Allocator,
            io: std.Io,
            max_partitions: usize,
            permits_per_key: usize,
            max_waiters_per_key: usize,
        ) (mem_types.MemoryError || SemaphoreError)!Self {
            if (max_partitions == 0 or permits_per_key == 0) return error.InvalidCapacity;

            const inner = alloc.create(InnerLayout) catch return error.CollectionReservationFailed;
            errdefer alloc.destroy(inner);

            var index = try Index.init(alloc, max_partitions);
            errdefer index.deinit(alloc);

            const slots = alloc.alloc(PartitionSlot, max_partitions) catch return error.CollectionReservationFailed;
            errdefer alloc.free(slots);

            var prepared_count: usize = 0;
            errdefer {
                var j = prepared_count;
                while (j > 0) {
                    j -= 1;
                    slots[j].sem.deinit(alloc);
                }
            }

            for (slots, 0..) |*slot, i| {
                slot.* = .{
                    .sem = try Sem.prepare(alloc, io, permits_per_key, max_waiters_per_key),
                    .active_users = 0,
                    .in_use = false,
                };
                prepared_count = i + 1;
            }

            inner.* = .{
                .io = io,
                .mutex = .init,
                .permits_per_key = permits_per_key,
                .closed = false,
                .index = index,
                .slots = slots,
            };

            return .{ .handle = @ptrCast(inner) };
        }

        /// Attempt to acquire `n` permits for `key` without blocking.
        pub fn tryAcquire(self: Self, key: K, n: usize) SemaphoreError!bool {
            const inner = layoutPtr(self.handle);
            inner.mutex.lockUncancelable(inner.io);
            const slot_idx = inner.claimSlotLocked(key) catch |err| {
                inner.mutex.unlock(inner.io);
                return err;
            };
            const sem = inner.slots[slot_idx].sem;
            inner.mutex.unlock(inner.io);

            defer {
                inner.mutex.lockUncancelable(inner.io);
                inner.maybeReclaimLocked(key, slot_idx);
                inner.mutex.unlock(inner.io);
            }
            return try sem.tryAcquire(n);
        }

        /// Acquire `n` permits for `key`, waiting on `key`'s independent semaphore
        /// without holding the partition map lock.
        pub fn acquire(
            self: Self,
            key: K,
            n: usize,
            cancel: ?*cancellation.Cancellation,
        ) AcquireError!void {
            const inner = layoutPtr(self.handle);
            inner.mutex.lockUncancelable(inner.io);
            const slot_idx = inner.claimSlotLocked(key) catch |err| {
                inner.mutex.unlock(inner.io);
                return err;
            };
            const sem = inner.slots[slot_idx].sem;
            inner.mutex.unlock(inner.io);

            defer {
                inner.mutex.lockUncancelable(inner.io);
                inner.maybeReclaimLocked(key, slot_idx);
                inner.mutex.unlock(inner.io);
            }
            try sem.acquire(n, cancel);
        }

        /// Release `n` permits for `key`, reclaiming the partition slot once idle.
        pub fn release(self: Self, key: K, n: usize) SemaphoreError!void {
            const inner = layoutPtr(self.handle);
            inner.mutex.lockUncancelable(inner.io);
            const slot_idx_ptr = inner.index.get(key) orelse {
                inner.mutex.unlock(inner.io);
                return error.InvalidRelease;
            };
            const slot_idx = slot_idx_ptr.*;
            inner.slots[slot_idx].active_users += 1;
            const sem = inner.slots[slot_idx].sem;
            inner.mutex.unlock(inner.io);

            defer {
                inner.mutex.lockUncancelable(inner.io);
                inner.maybeReclaimLocked(key, slot_idx);
                inner.mutex.unlock(inner.io);
            }
            try sem.release(n);
        }

        /// Return the available permits for `key` (or `permits_per_key` if inactive).
        pub fn available(self: Self, key: K) usize {
            const inner = layoutPtr(self.handle);
            inner.mutex.lockUncancelable(inner.io);
            defer inner.mutex.unlock(inner.io);
            if (inner.index.get(key)) |slot_idx| {
                return inner.slots[slot_idx.*].sem.available();
            }
            return inner.permits_per_key;
        }

        /// Close all partition semaphores and reject new acquisitions.
        pub fn close(self: Self) void {
            const inner = layoutPtr(self.handle);
            inner.mutex.lockUncancelable(inner.io);
            inner.closed = true;
            for (inner.slots) |slot| {
                slot.sem.close();
            }
            inner.mutex.unlock(inner.io);
        }

        /// Tear down all partition semaphores and free backing storage.
        pub fn deinit(self: *Self, alloc: std.mem.Allocator) void {
            const inner = layoutPtr(self.handle);
            self.close();
            for (inner.slots) |*slot| {
                slot.sem.deinit(alloc);
            }
            alloc.free(inner.slots);
            inner.index.deinit(alloc);
            alloc.destroy(inner);
            self.handle = undefined;
        }
    };
}

fn eqlU32(a: u32, b: u32) bool {
    return a == b;
}

test "Semaphore weighted acquire, release, cancellation, and close" {
    const dom = comptime io_types.IoDomainId.named("sem_test");
    const Sem = Semaphore(dom);
    try std.testing.expectEqual(dom, Sem.io_domain);

    const spec = Sem.storageSpec(4);
    var backing: [spec.size + spec.alignment]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&backing);

    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var sem = try Sem.prepare(fba.allocator(), io, 4, 4);
    defer sem.deinit(fba.allocator());

    try std.testing.expectEqual(@as(usize, 4), sem.available());
    try std.testing.expect(try sem.tryAcquire(3));
    try std.testing.expectEqual(@as(usize, 1), sem.available());
    try std.testing.expect(!(try sem.tryAcquire(2)));

    var tok = cancellation.Cancellation.init();
    tok.request();
    try std.testing.expectError(error.Interrupted, sem.acquire(2, &tok));

    try std.testing.expectError(error.InvalidRelease, sem.release(4));
    try sem.release(3);
    try std.testing.expectEqual(@as(usize, 4), sem.available());

    sem.close();
    try std.testing.expectError(error.Shutdown, sem.tryAcquire(1));
}

test "PartitionedSemaphore bounds partitions and reclaims idle keys" {
    const dom = comptime io_types.IoDomainId.named("psem_test");
    const PSem = PartitionedSemaphore(u32, dom, eqlU32);

    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var psem = try PSem.prepare(std.testing.allocator, io, 2, 2, 2);
    defer psem.deinit(std.testing.allocator);

    try std.testing.expect(try psem.tryAcquire(10, 2));
    try std.testing.expect(try psem.tryAcquire(20, 1));
    try std.testing.expectError(error.Busy, psem.tryAcquire(30, 1));

    try psem.release(10, 2);
    try std.testing.expectEqual(@as(usize, 2), psem.available(10));
    try std.testing.expect(try psem.tryAcquire(30, 1));
    try psem.release(20, 1);
    try psem.release(30, 1);
}
