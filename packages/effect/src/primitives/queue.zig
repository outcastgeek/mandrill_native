//! Domain-tagged bounded and rendezvous concurrent queue with single-slab storage.
//!
//! All backing storage (header and ring slots) is allocated once during
//! `prepare` from the consumer's `PreparingMemory` region with zero per-offer
//! or per-take allocation. Callers hold only a private opaque handle so backing
//! storage cannot be constructed or copied by value.

const std = @import("std");
const mem_types = @import("../memory/types.zig");
const io_types = @import("../io/types.zig");
const outcome = @import("../core/outcome.zig");
const cancellation = @import("../core/cancellation.zig");

/// Error set for non-blocking and blocking queue operations.
pub const QueueError = error{
    Shutdown,
    Closed,
    Full,
    Empty,
};

const QueueState = enum(u8) {
    open,
    draining,
    closed,
};

const SlabLayout = struct {
    slots_offset: usize,
    total_bytes: usize,
    slab_align: usize,
};

fn checkedAlignForward(offset: usize, alignment: usize) mem_types.MemoryError!usize {
    if (alignment == 0 or !std.math.isPowerOfTwo(alignment)) return error.InvalidLayout;
    const mask = alignment - 1;
    const bumped = std.math.add(usize, offset, mask) catch return error.ArithmeticOverflow;
    return bumped & ~mask;
}

fn computeLayout(comptime T: type, comptime InnerLayoutType: type, cap: usize) mem_types.MemoryError!SlabLayout {
    const align_inner = @alignOf(InnerLayoutType);
    const align_val = @max(@as(usize, 1), @alignOf(T));
    const slab_align = @max(align_inner, align_val);

    const slots_offset = try checkedAlignForward(@sizeOf(InnerLayoutType), align_val);
    const slots_bytes = std.math.mul(usize, cap, @sizeOf(T)) catch return error.ArithmeticOverflow;
    const total_bytes = std.math.add(usize, slots_offset, slots_bytes) catch return error.ArithmeticOverflow;

    return .{
        .slots_offset = slots_offset,
        .total_bytes = total_bytes,
        .slab_align = slab_align,
    };
}

/// Domain-tagged bounded (`capacity > 0`) or rendezvous (`capacity == 0`) queue
/// synchronized via `std.Io.Mutex` and `std.Io.Condition` over `domain`'s `std.Io`.
pub fn Queue(comptime T: type, comptime domain: io_types.IoDomainId) type {
    return struct {
        const Self = @This();

        /// Compile-time I/O domain tag preventing accidental cross-domain mixing.
        pub const io_domain: io_types.IoDomainId = domain;

        /// Private opaque handle preventing callers from constructing or copying slab storage.
        const Storage = opaque {};

        const InnerLayout = struct {
            io: std.Io,
            mutex: std.Io.Mutex,
            not_full: std.Io.Condition,
            not_empty: std.Io.Condition,
            cap: usize,
            max_waiters: usize,
            head: usize,
            count: usize,
            offer_waiters: usize,
            take_waiters: usize,
            state: QueueState,
            rendezvous_item: ?T,
            rendezvous_in_flight: bool,
            slots_offset: usize,
            total_bytes: usize,
            slab_align: usize,

            fn basePtr(self: *InnerLayout) [*]u8 {
                return @ptrCast(self);
            }

            fn slotPtrAt(self: *InnerLayout, index: usize) *T {
                if (@sizeOf(T) == 0) {
                    return @ptrFromInt(@max(@as(usize, 1), @alignOf(T)));
                }
                const raw = self.basePtr() + self.slots_offset;
                const ptr: [*]T = @ptrCast(@alignCast(raw));
                return &ptr[index];
            }

            fn totalWaitersLocked(self: *const InnerLayout) usize {
                return self.offer_waiters + self.take_waiters;
            }

            fn pushRingLocked(self: *InnerLayout, value: T) void {
                const tail = (self.head + self.count) % self.cap;
                if (@sizeOf(T) > 0) {
                    self.slotPtrAt(tail).* = value;
                }
                self.count += 1;
            }

            fn popRingLocked(self: *InnerLayout) T {
                const value: T = if (@sizeOf(T) > 0) self.slotPtrAt(self.head).* else undefined;
                self.head = (self.head + 1) % self.cap;
                self.count -= 1;
                return value;
            }

            fn discardBufferedLocked(self: *InnerLayout) void {
                while (self.count > 0) {
                    var item = self.popRingLocked();
                    outcome.discardPayload(&item);
                }
                self.head = 0;
                if (self.rendezvous_item) |*rv| {
                    outcome.discardPayload(rv);
                    self.rendezvous_item = null;
                }
            }
        };

        handle: *Storage,

        fn layoutPtr(handle: *Storage) *InnerLayout {
            return @ptrCast(@alignCast(handle));
        }

        fn toHandle(inner: *InnerLayout) *Storage {
            return @ptrCast(inner);
        }

        /// Exact single-allocation specification for a queue with `cap` slots and
        /// `max_waiters` concurrent blocked waiters.
        pub fn storageSpec(comptime cap: usize, comptime max_waiters: usize) mem_types.AllocationSpec {
            _ = max_waiters;
            const layout = computeLayout(T, InnerLayout, cap) catch {
                @compileError("Queue.storageSpec overflowed usize");
            };
            return .{
                .size = layout.total_bytes,
                .alignment = layout.slab_align,
            };
        }

        /// Allocates and initializes the queue in a single contiguous slab.
        pub fn prepare(
            alloc: std.mem.Allocator,
            io: std.Io,
            cap: usize,
            max_waiters: usize,
        ) mem_types.MemoryError!Self {
            const layout = try computeLayout(T, InnerLayout, cap);
            const alignment = std.mem.Alignment.fromByteUnits(layout.slab_align);
            const raw = alloc.rawAlloc(layout.total_bytes, alignment, @returnAddress()) orelse
                return error.CollectionReservationFailed;

            const inner: *InnerLayout = @ptrCast(@alignCast(raw));
            inner.* = .{
                .io = io,
                .mutex = .init,
                .not_full = .init,
                .not_empty = .init,
                .cap = cap,
                .max_waiters = max_waiters,
                .head = 0,
                .count = 0,
                .offer_waiters = 0,
                .take_waiters = 0,
                .state = .open,
                .rendezvous_item = null,
                .rendezvous_in_flight = false,
                .slots_offset = layout.slots_offset,
                .total_bytes = layout.total_bytes,
                .slab_align = layout.slab_align,
            };

            return .{ .handle = toHandle(inner) };
        }

        /// Attempts to enqueue `value` without blocking.
        pub fn tryOffer(self: Self, value: T) QueueError!void {
            const inner = layoutPtr(self.handle);
            inner.mutex.lockUncancelable(inner.io);
            defer inner.mutex.unlock(inner.io);

            if (inner.state != .open) return error.Shutdown;

            if (inner.cap == 0) {
                if (inner.take_waiters > 0 and inner.rendezvous_item == null) {
                    inner.rendezvous_item = value;
                    inner.not_empty.signal(inner.io);
                    return;
                }
                return error.Full;
            }

            if (inner.count >= inner.cap) return error.Full;

            inner.pushRingLocked(value);
            inner.not_empty.signal(inner.io);
        }

        /// Enqueues `value`, blocking on the domain's `std.Io` until capacity is
        /// available, the queue shuts down, or `cancel` is requested.
        pub fn offer(
            self: Self,
            value: T,
            cancel: ?*const cancellation.Cancellation,
        ) (QueueError || mem_types.MemoryError)!void {
            if (cancel) |c| {
                if (c.isRequested()) return error.Closed;
            }

            const inner = layoutPtr(self.handle);
            inner.mutex.lockUncancelable(inner.io);
            defer inner.mutex.unlock(inner.io);

            if (inner.cap == 0) {
                return offerRendezvousLocked(inner, value, cancel);
            }

            while (true) {
                if (inner.state != .open) return error.Shutdown;
                if (inner.count < inner.cap) {
                    inner.pushRingLocked(value);
                    inner.not_empty.signal(inner.io);
                    return;
                }
                if (cancel) |c| {
                    if (c.isRequested()) return error.Closed;
                }
                if (inner.totalWaitersLocked() >= inner.max_waiters) {
                    return error.CapacityExceeded;
                }
                inner.offer_waiters += 1;
                defer inner.offer_waiters -= 1;

                inner.not_full.wait(inner.io, &inner.mutex) catch return error.Closed;
            }
        }

        fn offerRendezvousLocked(
            inner: *InnerLayout,
            value: T,
            cancel: ?*const cancellation.Cancellation,
        ) (QueueError || mem_types.MemoryError)!void {
            // Wait until no other rendezvous handoff is in flight.
            while (inner.rendezvous_in_flight or inner.rendezvous_item != null) {
                if (inner.state != .open) return error.Shutdown;
                if (cancel) |c| {
                    if (c.isRequested()) return error.Closed;
                }
                if (inner.totalWaitersLocked() >= inner.max_waiters) {
                    return error.CapacityExceeded;
                }
                inner.offer_waiters += 1;
                defer inner.offer_waiters -= 1;

                inner.not_full.wait(inner.io, &inner.mutex) catch return error.Closed;
            }

            if (inner.state != .open) return error.Shutdown;
            if (cancel) |c| {
                if (c.isRequested()) return error.Closed;
            }

            // Direct handoff if a taker is already parked.
            if (inner.take_waiters > 0) {
                inner.rendezvous_item = value;
                inner.not_empty.signal(inner.io);
                return;
            }

            if (inner.totalWaitersLocked() >= inner.max_waiters) {
                return error.CapacityExceeded;
            }

            inner.rendezvous_in_flight = true;
            inner.rendezvous_item = value;
            inner.offer_waiters += 1;
            defer {
                inner.offer_waiters -= 1;
                inner.rendezvous_in_flight = false;
                inner.not_full.broadcast(inner.io);
            }

            inner.not_empty.signal(inner.io);

            while (inner.rendezvous_item != null) {
                if (inner.state != .open) {
                    if (inner.rendezvous_item) |*rv| {
                        outcome.discardPayload(rv);
                        inner.rendezvous_item = null;
                    }
                    return error.Shutdown;
                }
                if (cancel) |c| {
                    if (c.isRequested()) {
                        if (inner.rendezvous_item) |*rv| {
                            outcome.discardPayload(rv);
                            inner.rendezvous_item = null;
                        }
                        return error.Closed;
                    }
                }
                inner.not_full.wait(inner.io, &inner.mutex) catch {
                    if (inner.rendezvous_item) |*rv| {
                        outcome.discardPayload(rv);
                        inner.rendezvous_item = null;
                    }
                    return error.Closed;
                };
            }
        }

        /// Attempts to dequeue the next item without blocking.
        pub fn tryTake(self: Self) QueueError!T {
            const inner = layoutPtr(self.handle);
            inner.mutex.lockUncancelable(inner.io);
            defer inner.mutex.unlock(inner.io);

            if (inner.cap == 0) {
                if (inner.rendezvous_item) |val| {
                    inner.rendezvous_item = null;
                    inner.not_full.broadcast(inner.io);
                    return val;
                }
                if (inner.state != .open) return error.Shutdown;
                return error.Empty;
            }

            if (inner.count > 0) {
                const value = inner.popRingLocked();
                inner.not_full.signal(inner.io);
                return value;
            }

            if (inner.state != .open) return error.Shutdown;
            return error.Empty;
        }

        /// Dequeues the next item, blocking on the domain's `std.Io` until an item
        /// arrives, the queue shuts down and drains, or `cancel` is requested.
        pub fn take(
            self: Self,
            cancel: ?*const cancellation.Cancellation,
        ) (QueueError || mem_types.MemoryError)!T {
            if (cancel) |c| {
                if (c.isRequested()) return error.Closed;
            }

            const inner = layoutPtr(self.handle);
            inner.mutex.lockUncancelable(inner.io);
            defer inner.mutex.unlock(inner.io);

            while (true) {
                if (inner.cap == 0) {
                    if (inner.rendezvous_item) |val| {
                        inner.rendezvous_item = null;
                        inner.not_full.broadcast(inner.io);
                        return val;
                    }
                    if (inner.state != .open) return error.Shutdown;
                } else {
                    if (inner.count > 0) {
                        const value = inner.popRingLocked();
                        inner.not_full.signal(inner.io);
                        return value;
                    }
                    if (inner.state != .open) return error.Shutdown;
                }

                if (cancel) |c| {
                    if (c.isRequested()) return error.Closed;
                }
                if (inner.totalWaitersLocked() >= inner.max_waiters) {
                    return error.CapacityExceeded;
                }

                inner.take_waiters += 1;
                defer inner.take_waiters -= 1;

                if (inner.cap == 0) {
                    inner.not_full.signal(inner.io);
                }
                inner.not_empty.wait(inner.io, &inner.mutex) catch return error.Closed;
            }
        }

        /// Shuts down the queue and wakes all blocked waiters.
        /// When `drain` is true, already buffered items remain takeable until empty;
        /// when `drain` is false, buffered items are discarded immediately.
        pub fn shutdown(self: Self, drain: bool) void {
            const inner = layoutPtr(self.handle);
            inner.mutex.lockUncancelable(inner.io);
            defer inner.mutex.unlock(inner.io);

            if (drain) {
                if (inner.state == .open) {
                    inner.state = .draining;
                }
            } else {
                inner.state = .closed;
                inner.discardBufferedLocked();
            }

            inner.not_full.broadcast(inner.io);
            inner.not_empty.broadcast(inner.io);
        }

        /// Returns the number of items currently buffered in the queue.
        pub fn len(self: Self) usize {
            const inner = layoutPtr(self.handle);
            inner.mutex.lockUncancelable(inner.io);
            defer inner.mutex.unlock(inner.io);
            return inner.count + @as(usize, @intFromBool(inner.rendezvous_item != null));
        }

        /// Returns the fixed ring capacity (`0` for rendezvous mode).
        pub fn capacity(self: Self) usize {
            return layoutPtr(self.handle).cap;
        }

        /// Discards any remaining buffered payloads, frees the backing slab, and
        /// invalidates `self`. All waiters must have exited before `deinit`.
        pub fn deinit(self: *Self, alloc: std.mem.Allocator) void {
            const inner = layoutPtr(self.handle);
            inner.mutex.lockUncancelable(inner.io);
            std.debug.assert(inner.offer_waiters == 0 and inner.take_waiters == 0);
            inner.state = .closed;
            inner.discardBufferedLocked();
            const total_bytes = inner.total_bytes;
            const alignment = std.mem.Alignment.fromByteUnits(inner.slab_align);
            const io = inner.io;
            inner.mutex.unlock(io);

            const raw: [*]u8 = @ptrCast(inner);
            alloc.rawFree(raw[0..total_bytes], alignment, @returnAddress());
            self.handle = undefined;
        }
    };
}

test "Queue bounded tryOffer, tryTake, drain shutdown, and cancellation" {
    const dom = comptime io_types.IoDomainId.named("queue_test");
    const Q = Queue(u64, dom);
    try std.testing.expectEqual(dom, Q.io_domain);

    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const spec = Q.storageSpec(2, 4);
    var backing: [spec.size + spec.alignment]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&backing);

    var q = try Q.prepare(fba.allocator(), io, 2, 4);
    defer q.deinit(fba.allocator());

    try std.testing.expectEqual(@as(usize, 2), q.capacity());
    try std.testing.expectEqual(@as(usize, 0), q.len());
    try std.testing.expectError(error.Empty, q.tryTake());

    try q.tryOffer(10);
    try q.tryOffer(20);
    try std.testing.expectError(error.Full, q.tryOffer(30));
    try std.testing.expectEqual(@as(usize, 2), q.len());

    var cancel = cancellation.Cancellation.init();
    cancel.request();
    try std.testing.expectError(error.Closed, q.offer(30, &cancel));

    q.shutdown(true);
    try std.testing.expectError(error.Shutdown, q.tryOffer(40));
    try std.testing.expectEqual(@as(u64, 10), try q.tryTake());
    try std.testing.expectEqual(@as(u64, 20), try q.tryTake());
    try std.testing.expectError(error.Shutdown, q.tryTake());
}

test "Queue rendezvous capacity == 0 rejects non-blocking offer without taker" {
    const dom = comptime io_types.IoDomainId.named("queue_rv_test");
    const Q = Queue(u32, dom);

    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const spec = Q.storageSpec(0, 2);
    var backing: [spec.size + spec.alignment]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&backing);

    var q = try Q.prepare(fba.allocator(), io, 0, 2);
    defer q.deinit(fba.allocator());

    try std.testing.expectEqual(@as(usize, 0), q.capacity());
    try std.testing.expectError(error.Full, q.tryOffer(7));
    try std.testing.expectError(error.Empty, q.tryTake());
}
