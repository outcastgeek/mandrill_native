//! Domain-tagged, strictly budgeted `PubSub` and `CallbackPubSub`.
//!
//! Both primitives pre-allocate a fixed ring buffer and fixed subscriber slot
//! table in a single contiguous slab at `prepare` time. Zero heap allocations
//! occur on `publish`, `subscribe`, `tryReceive`, or `receive`.

const std = @import("std");
const mem_types = @import("../memory/types.zig");
const io_types = @import("../io/types.zig");
const outcome = @import("../core/outcome.zig");
const cancellation = @import("../core/cancellation.zig");

/// Overload policy for `PubSub`.
pub const Overflow = enum(u8) {
    backpressure,
    drop_oldest,
    drop_newest,
    reject,
};

/// Nonblocking overload policy for `CallbackPubSub` (`.backpressure` is
/// unrepresentable at compile time).
pub const NonBlockingOverflow = enum(u8) {
    drop_oldest,
    drop_newest,
    reject,
};

/// Typed error set for pub/sub preparation, subscription, publication, and reception.
pub const PubSubError = error{
    InvalidCapacity,
    Shutdown,
    Full,
    Busy,
    InvalidSubscriber,
    Interrupted,
};

/// Combined error set for receiving values that may require payload cloning.
pub const ReceiveError = PubSubError || outcome.CloneError;

/// Generation-checked subscriber handle for `PubSub` and `CallbackPubSub`.
pub const Subscription = struct {
    index: usize,
    generation: u64,
};

fn checkedAlignForward(offset: usize, alignment: usize) mem_types.MemoryError!usize {
    if (alignment == 0 or !std.math.isPowerOfTwo(alignment)) return error.InvalidLayout;
    const mask = alignment - 1;
    const bumped = std.math.add(usize, offset, mask) catch return error.ArithmeticOverflow;
    return bumped & ~mask;
}

/// Domain-tagged bounded publish/subscribe bus backed by a fixed ring buffer and
/// fixed subscriber table in a single contiguous allocation.
pub fn PubSub(comptime T: type, comptime domain: io_types.IoDomainId) type {
    const RingSlot = struct {
        seq: u64,
        occupied: bool,
        value: T,
    };

    const SubSlot = struct {
        active: bool,
        generation: u64,
        next_seq: u64,
        lagged: usize,
    };

    const SlabLayout = struct {
        ring_offset: usize,
        subs_offset: usize,
        total_bytes: usize,
        slab_align: usize,
    };

    return struct {
        const Self = @This();

        pub const io_domain: io_types.IoDomainId = domain;

        const Inner = opaque {};

        const InnerLayout = struct {
            io: std.Io,
            mutex: std.Io.Mutex,
            cond: std.Io.Condition,
            capacity: usize,
            max_subscribers: usize,
            overflow: Overflow,
            next_publish_seq: u64,
            active_subscribers: usize,
            closed: bool,
            ring_offset: usize,
            subs_offset: usize,
            total_bytes: usize,
            slab_align: usize,

            fn basePtr(self: *InnerLayout) [*]u8 {
                return @ptrCast(self);
            }

            fn ringSlice(self: *InnerLayout) []RingSlot {
                const raw = self.basePtr() + self.ring_offset;
                const ptr: [*]RingSlot = @ptrCast(@alignCast(raw));
                return ptr[0..self.capacity];
            }

            fn subsSlice(self: *InnerLayout) []SubSlot {
                const raw = self.basePtr() + self.subs_offset;
                const ptr: [*]SubSlot = @ptrCast(@alignCast(raw));
                return ptr[0..self.max_subscribers];
            }

            fn isFullLocked(self: *InnerLayout) bool {
                if (self.active_subscribers == 0) return false;
                var min_seq: u64 = self.next_publish_seq;
                for (self.subsSlice()) |sub| {
                    if (sub.active and sub.next_seq < min_seq) {
                        min_seq = sub.next_seq;
                    }
                }
                return (self.next_publish_seq - min_seq) >= @as(u64, @intCast(self.capacity));
            }

            fn storeItemLocked(self: *InnerLayout, value: T) void {
                const seq = self.next_publish_seq;
                const slot = &self.ringSlice()[@intCast(seq % @as(u64, @intCast(self.capacity)))];
                if (slot.occupied) {
                    outcome.discardPayload(&slot.value);
                }
                slot.* = .{
                    .seq = seq,
                    .occupied = true,
                    .value = value,
                };
                self.next_publish_seq += 1;
            }

            fn lookupSubLocked(self: *InnerLayout, handle: Subscription) PubSubError!*SubSlot {
                if (handle.index >= self.max_subscribers) return error.InvalidSubscriber;
                const sub = &self.subsSlice()[handle.index];
                if (!sub.active or sub.generation != handle.generation) {
                    return error.InvalidSubscriber;
                }
                return sub;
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

        fn computeLayout(capacity: usize, max_subscribers: usize) mem_types.MemoryError!SlabLayout {
            const ring_align = @max(@as(usize, 1), @alignOf(RingSlot));
            const subs_align = @alignOf(SubSlot);
            const slab_align = @max(@alignOf(InnerLayout), @max(ring_align, subs_align));

            const ring_offset = try checkedAlignForward(@sizeOf(InnerLayout), ring_align);
            const ring_bytes = std.math.mul(usize, capacity, @sizeOf(RingSlot)) catch return error.ArithmeticOverflow;
            const after_ring = std.math.add(usize, ring_offset, ring_bytes) catch return error.ArithmeticOverflow;

            const subs_offset = try checkedAlignForward(after_ring, subs_align);
            const subs_bytes = std.math.mul(usize, max_subscribers, @sizeOf(SubSlot)) catch return error.ArithmeticOverflow;
            const total_bytes = std.math.add(usize, subs_offset, subs_bytes) catch return error.ArithmeticOverflow;

            return .{
                .ring_offset = ring_offset,
                .subs_offset = subs_offset,
                .total_bytes = total_bytes,
                .slab_align = slab_align,
            };
        }

        /// Exact single-allocation specification for `capacity` ring entries and
        /// `max_subscribers` subscriber slots.
        pub fn storageSpec(
            comptime capacity: usize,
            comptime max_subscribers: usize,
        ) mem_types.AllocationSpec {
            const layout = computeLayout(capacity, max_subscribers) catch {
                @compileError("PubSub.storageSpec overflowed usize");
            };
            return .{
                .size = layout.total_bytes,
                .alignment = layout.slab_align,
            };
        }

        /// Prepare a bounded pub/sub bus in a single contiguous allocation.
        pub fn prepare(
            alloc: std.mem.Allocator,
            io: std.Io,
            capacity: usize,
            max_subscribers: usize,
            overflow: Overflow,
        ) (mem_types.MemoryError || PubSubError)!Self {
            if (capacity == 0 or max_subscribers == 0) return error.InvalidCapacity;
            const layout = try computeLayout(capacity, max_subscribers);
            const alignment = std.mem.Alignment.fromByteUnits(layout.slab_align);
            const raw = alloc.rawAlloc(layout.total_bytes, alignment, @returnAddress()) orelse
                return error.CollectionReservationFailed;

            const inner: *InnerLayout = @ptrCast(@alignCast(raw));
            inner.* = .{
                .io = io,
                .mutex = .init,
                .cond = .init,
                .capacity = capacity,
                .max_subscribers = max_subscribers,
                .overflow = overflow,
                .next_publish_seq = 0,
                .active_subscribers = 0,
                .closed = false,
                .ring_offset = layout.ring_offset,
                .subs_offset = layout.subs_offset,
                .total_bytes = layout.total_bytes,
                .slab_align = layout.slab_align,
            };

            for (inner.ringSlice()) |*slot| {
                slot.* = .{
                    .seq = 0,
                    .occupied = false,
                    .value = undefined,
                };
            }
            for (inner.subsSlice()) |*sub| {
                sub.* = .{
                    .active = false,
                    .generation = 1,
                    .next_seq = 0,
                    .lagged = 0,
                };
            }

            return .{ .handle = toHandle(inner) };
        }

        /// Register a new subscriber starting at the current publication cursor.
        pub fn subscribe(self: Self) PubSubError!Subscription {
            const inner = layoutPtr(self.handle);
            inner.mutex.lockUncancelable(inner.io);
            defer inner.mutex.unlock(inner.io);

            if (inner.closed) return error.Shutdown;
            for (inner.subsSlice(), 0..) |*sub, idx| {
                if (!sub.active) {
                    sub.active = true;
                    sub.next_seq = inner.next_publish_seq;
                    sub.lagged = 0;
                    inner.active_subscribers += 1;
                    return .{ .index = idx, .generation = sub.generation };
                }
            }
            return error.Busy;
        }

        /// Unsubscribe `sub` and wake any publisher waiting on backpressure.
        pub fn unsubscribe(self: Self, sub: Subscription) void {
            const inner = layoutPtr(self.handle);
            inner.mutex.lockUncancelable(inner.io);
            defer inner.mutex.unlock(inner.io);

            if (sub.index >= inner.max_subscribers) return;
            const slot = &inner.subsSlice()[sub.index];
            if (!slot.active or slot.generation != sub.generation) return;

            slot.active = false;
            slot.generation +%= 1;
            inner.active_subscribers -= 1;
            inner.cond.broadcast(inner.io);
        }

        /// Publish `value` to all active subscribers according to the configured `Overflow` policy.
        /// Returns `true` if published, or `false` if dropped under `.drop_newest`.
        pub fn publish(
            self: Self,
            value: T,
            cancel: ?*cancellation.Cancellation,
        ) PubSubError!bool {
            const inner = layoutPtr(self.handle);
            var owned_value = value;

            // Register cancellation before waiting only if backpressure may suspend.
            var reg: cancellation.Cancellation.Registration = undefined;
            if (inner.overflow == .backpressure) {
                if (cancel) |tok| {
                    tok.register(&reg, @ptrCast(inner), onCancel);
                }
            }
            defer if (inner.overflow == .backpressure and cancel != null) reg.unregister();

            inner.mutex.lockUncancelable(inner.io);
            defer inner.mutex.unlock(inner.io);

            while (true) {
                if (inner.closed) {
                    outcome.discardPayload(&owned_value);
                    return error.Shutdown;
                }
                if (!inner.isFullLocked()) {
                    inner.storeItemLocked(owned_value);
                    inner.cond.broadcast(inner.io);
                    return true;
                }
                switch (inner.overflow) {
                    .reject => {
                        outcome.discardPayload(&owned_value);
                        return error.Full;
                    },
                    .drop_newest => {
                        outcome.discardPayload(&owned_value);
                        return false;
                    },
                    .drop_oldest => {
                        const oldest_kept = inner.next_publish_seq - @as(u64, @intCast(inner.capacity)) + 1;
                        for (inner.subsSlice()) |*sub| {
                            if (sub.active and sub.next_seq < oldest_kept) {
                                sub.lagged += @intCast(oldest_kept - sub.next_seq);
                                sub.next_seq = oldest_kept;
                            }
                        }
                        inner.storeItemLocked(owned_value);
                        inner.cond.broadcast(inner.io);
                        return true;
                    },
                    .backpressure => {
                        if (cancel) |tok| {
                            if (tok.isRequested()) {
                                outcome.discardPayload(&owned_value);
                                return error.Interrupted;
                            }
                        }
                        inner.cond.waitUncancelable(inner.io, &inner.mutex);
                    },
                }
            }
        }

        /// Attempt to receive the next item for `sub` without blocking.
        /// Returns `null` if no item is currently available and the bus is still open.
        pub fn tryReceive(self: Self, sub: Subscription) ReceiveError!?T {
            const inner = layoutPtr(self.handle);
            inner.mutex.lockUncancelable(inner.io);
            defer inner.mutex.unlock(inner.io);

            const slot = try inner.lookupSubLocked(sub);
            if (slot.next_seq < inner.next_publish_seq) {
                const ring_slot = &inner.ringSlice()[@intCast(slot.next_seq % @as(u64, @intCast(inner.capacity)))];
                const item = try outcome.clonePayload(ring_slot.value);
                slot.next_seq += 1;
                inner.cond.broadcast(inner.io);
                return item;
            }
            if (inner.closed) return error.Shutdown;
            return null;
        }

        /// Receive the next item for `sub`, suspending until an item is published,
        /// the bus is closed and drained, or `cancel` is requested.
        pub fn receive(
            self: Self,
            sub: Subscription,
            cancel: ?*cancellation.Cancellation,
        ) ReceiveError!T {
            const inner = layoutPtr(self.handle);

            var reg: cancellation.Cancellation.Registration = undefined;
            if (cancel) |tok| {
                tok.register(&reg, @ptrCast(inner), onCancel);
            }
            defer if (cancel != null) reg.unregister();

            inner.mutex.lockUncancelable(inner.io);
            defer inner.mutex.unlock(inner.io);

            while (true) {
                const slot = try inner.lookupSubLocked(sub);
                if (slot.next_seq < inner.next_publish_seq) {
                    const ring_slot = &inner.ringSlice()[@intCast(slot.next_seq % @as(u64, @intCast(inner.capacity)))];
                    const item = try outcome.clonePayload(ring_slot.value);
                    slot.next_seq += 1;
                    inner.cond.broadcast(inner.io);
                    return item;
                }
                if (inner.closed) return error.Shutdown;
                if (cancel) |tok| {
                    if (tok.isRequested()) return error.Interrupted;
                }
                inner.cond.waitUncancelable(inner.io, &inner.mutex);
            }
        }

        /// Close the bus to new publications and subscribers. Existing subscribers
        /// may drain retained items before observing `error.Shutdown`.
        pub fn close(self: Self) void {
            const inner = layoutPtr(self.handle);
            inner.mutex.lockUncancelable(inner.io);
            defer inner.mutex.unlock(inner.io);
            inner.closed = true;
            inner.cond.broadcast(inner.io);
        }

        /// Discard retained ring payloads and free the contiguous backing slab.
        pub fn deinit(self: *Self, alloc: std.mem.Allocator) void {
            const inner = layoutPtr(self.handle);
            self.close();
            for (inner.ringSlice()) |*slot| {
                if (slot.occupied) {
                    outcome.discardPayload(&slot.value);
                    slot.occupied = false;
                }
            }
            const total_bytes = inner.total_bytes;
            const alignment = std.mem.Alignment.fromByteUnits(inner.slab_align);
            const raw: [*]u8 = @ptrCast(inner);
            alloc.rawFree(raw[0..total_bytes], alignment, @returnAddress());
            self.handle = undefined;
        }
    };
}

/// Finite-capacity, strictly nonblocking callback pub/sub bus bound to `domain`.
/// Dispatches published items to registered callbacks outside the internal mutex
/// using a pre-allocated dispatch buffer in the same contiguous slab.
pub fn CallbackPubSub(comptime T: type, comptime domain: io_types.IoDomainId) type {
    const RingSlot = struct {
        occupied: bool,
        value: T,
    };

    return struct {
        const Self = @This();

        pub const io_domain: io_types.IoDomainId = domain;

        pub const Callback = struct {
            ctx: ?*anyopaque = null,
            on_item: *const fn (?*anyopaque, *const T) void,
        };

        const CallbackSlot = struct {
            active: bool,
            generation: u64,
            cb: Callback,
        };

        const SlabLayout = struct {
            ring_offset: usize,
            subs_offset: usize,
            scratch_offset: usize,
            total_bytes: usize,
            slab_align: usize,
        };

        const Inner = opaque {};

        const InnerLayout = struct {
            io: std.Io,
            mutex: std.Io.Mutex,
            dispatch_mutex: std.Io.Mutex,
            capacity: usize,
            max_subscribers: usize,
            overflow: NonBlockingOverflow,
            head: usize,
            len: usize,
            closed: bool,
            ring_offset: usize,
            subs_offset: usize,
            scratch_offset: usize,
            total_bytes: usize,
            slab_align: usize,

            fn basePtr(self: *InnerLayout) [*]u8 {
                return @ptrCast(self);
            }

            fn ringSlice(self: *InnerLayout) []RingSlot {
                const raw = self.basePtr() + self.ring_offset;
                const ptr: [*]RingSlot = @ptrCast(@alignCast(raw));
                return ptr[0..self.capacity];
            }

            fn subsSlice(self: *InnerLayout) []CallbackSlot {
                const raw = self.basePtr() + self.subs_offset;
                const ptr: [*]CallbackSlot = @ptrCast(@alignCast(raw));
                return ptr[0..self.max_subscribers];
            }

            fn scratchSlice(self: *InnerLayout) []Callback {
                const raw = self.basePtr() + self.scratch_offset;
                const ptr: [*]Callback = @ptrCast(@alignCast(raw));
                return ptr[0..self.max_subscribers];
            }
        };

        handle: *Inner,

        fn layoutPtr(handle: *Inner) *InnerLayout {
            return @ptrCast(@alignCast(handle));
        }

        fn computeLayout(capacity: usize, max_subscribers: usize) mem_types.MemoryError!SlabLayout {
            const ring_align = @max(@as(usize, 1), @alignOf(RingSlot));
            const subs_align = @alignOf(CallbackSlot);
            const scratch_align = @alignOf(Callback);
            const slab_align = @max(@alignOf(InnerLayout), @max(ring_align, @max(subs_align, scratch_align)));

            const ring_offset = try checkedAlignForward(@sizeOf(InnerLayout), ring_align);
            const ring_bytes = std.math.mul(usize, capacity, @sizeOf(RingSlot)) catch return error.ArithmeticOverflow;
            const after_ring = std.math.add(usize, ring_offset, ring_bytes) catch return error.ArithmeticOverflow;

            const subs_offset = try checkedAlignForward(after_ring, subs_align);
            const subs_bytes = std.math.mul(usize, max_subscribers, @sizeOf(CallbackSlot)) catch return error.ArithmeticOverflow;
            const after_subs = std.math.add(usize, subs_offset, subs_bytes) catch return error.ArithmeticOverflow;

            const scratch_offset = try checkedAlignForward(after_subs, scratch_align);
            const scratch_bytes = std.math.mul(usize, max_subscribers, @sizeOf(Callback)) catch return error.ArithmeticOverflow;
            const total_bytes = std.math.add(usize, scratch_offset, scratch_bytes) catch return error.ArithmeticOverflow;

            return .{
                .ring_offset = ring_offset,
                .subs_offset = subs_offset,
                .scratch_offset = scratch_offset,
                .total_bytes = total_bytes,
                .slab_align = slab_align,
            };
        }

        /// Exact single-allocation specification for `capacity` history slots and
        /// `max_subscribers` callback registrations.
        pub fn storageSpec(
            comptime capacity: usize,
            comptime max_subscribers: usize,
        ) mem_types.AllocationSpec {
            const layout = computeLayout(capacity, max_subscribers) catch {
                @compileError("CallbackPubSub.storageSpec overflowed usize");
            };
            return .{
                .size = layout.total_bytes,
                .alignment = layout.slab_align,
            };
        }

        /// Prepare a nonblocking callback pub/sub bus in a single contiguous slab.
        pub fn prepare(
            alloc: std.mem.Allocator,
            io: std.Io,
            capacity: usize,
            max_subscribers: usize,
            overflow: NonBlockingOverflow,
        ) (mem_types.MemoryError || PubSubError)!Self {
            if (capacity == 0 or max_subscribers == 0) return error.InvalidCapacity;
            const layout = try computeLayout(capacity, max_subscribers);
            const alignment = std.mem.Alignment.fromByteUnits(layout.slab_align);
            const raw = alloc.rawAlloc(layout.total_bytes, alignment, @returnAddress()) orelse
                return error.CollectionReservationFailed;

            const inner: *InnerLayout = @ptrCast(@alignCast(raw));
            inner.* = .{
                .io = io,
                .mutex = .init,
                .dispatch_mutex = .init,
                .capacity = capacity,
                .max_subscribers = max_subscribers,
                .overflow = overflow,
                .head = 0,
                .len = 0,
                .closed = false,
                .ring_offset = layout.ring_offset,
                .subs_offset = layout.subs_offset,
                .scratch_offset = layout.scratch_offset,
                .total_bytes = layout.total_bytes,
                .slab_align = layout.slab_align,
            };

            for (inner.ringSlice()) |*slot| {
                slot.* = .{ .occupied = false, .value = undefined };
            }
            for (inner.subsSlice()) |*sub| {
                sub.* = .{ .active = false, .generation = 1, .cb = undefined };
            }

            return .{ .handle = @ptrCast(inner) };
        }

        /// Register a callback subscriber.
        pub fn subscribe(self: Self, cb: Callback) PubSubError!Subscription {
            const inner = layoutPtr(self.handle);
            inner.mutex.lockUncancelable(inner.io);
            defer inner.mutex.unlock(inner.io);

            if (inner.closed) return error.Shutdown;
            for (inner.subsSlice(), 0..) |*sub, idx| {
                if (!sub.active) {
                    sub.active = true;
                    sub.cb = cb;
                    return .{ .index = idx, .generation = sub.generation };
                }
            }
            return error.Busy;
        }

        /// Unregister a previously registered callback subscriber.
        pub fn unsubscribe(self: Self, sub: Subscription) void {
            const inner = layoutPtr(self.handle);
            inner.mutex.lockUncancelable(inner.io);
            defer inner.mutex.unlock(inner.io);

            if (sub.index >= inner.max_subscribers) return;
            const slot = &inner.subsSlice()[sub.index];
            if (!slot.active or slot.generation != sub.generation) return;
            slot.active = false;
            slot.generation +%= 1;
        }

        /// Nonblocking publish: enqueues into the finite ring according to `NonBlockingOverflow`,
        /// then drains and invokes active subscriber callbacks outside `inner.mutex`.
        pub fn publish(self: Self, value: T) PubSubError!bool {
            const inner = layoutPtr(self.handle);
            var owned_value = value;

            inner.mutex.lockUncancelable(inner.io);
            if (inner.closed) {
                inner.mutex.unlock(inner.io);
                outcome.discardPayload(&owned_value);
                return error.Shutdown;
            }

            if (inner.len == inner.capacity) {
                switch (inner.overflow) {
                    .reject => {
                        inner.mutex.unlock(inner.io);
                        outcome.discardPayload(&owned_value);
                        return error.Full;
                    },
                    .drop_newest => {
                        inner.mutex.unlock(inner.io);
                        outcome.discardPayload(&owned_value);
                        return false;
                    },
                    .drop_oldest => {
                        const ring = inner.ringSlice();
                        if (ring[inner.head].occupied) {
                            outcome.discardPayload(&ring[inner.head].value);
                            ring[inner.head].occupied = false;
                        }
                        inner.head = (inner.head + 1) % inner.capacity;
                        inner.len -= 1;
                    },
                }
            }

            const tail = (inner.head + inner.len) % inner.capacity;
            const ring = inner.ringSlice();
            ring[tail] = .{ .occupied = true, .value = owned_value };
            inner.len += 1;
            inner.mutex.unlock(inner.io);

            self.drainDispatch();
            return true;
        }

        fn drainDispatch(self: Self) void {
            const inner = layoutPtr(self.handle);
            inner.dispatch_mutex.lockUncancelable(inner.io);
            defer inner.dispatch_mutex.unlock(inner.io);

            while (true) {
                inner.mutex.lockUncancelable(inner.io);
                if (inner.len == 0) {
                    inner.mutex.unlock(inner.io);
                    return;
                }
                const ring = inner.ringSlice();
                var item = ring[inner.head].value;
                ring[inner.head].occupied = false;
                inner.head = (inner.head + 1) % inner.capacity;
                inner.len -= 1;

                const scratch = inner.scratchSlice();
                var count: usize = 0;
                for (inner.subsSlice()) |sub| {
                    if (sub.active) {
                        scratch[count] = sub.cb;
                        count += 1;
                    }
                }
                inner.mutex.unlock(inner.io);

                for (scratch[0..count]) |cb| {
                    cb.on_item(cb.ctx, &item);
                }
                outcome.discardPayload(&item);
            }
        }

        /// Close the callback bus to new publications and subscribers.
        pub fn close(self: Self) void {
            const inner = layoutPtr(self.handle);
            inner.mutex.lockUncancelable(inner.io);
            defer inner.mutex.unlock(inner.io);
            inner.closed = true;
        }

        /// Discard any undelivered ring payloads and free the contiguous slab.
        pub fn deinit(self: *Self, alloc: std.mem.Allocator) void {
            const inner = layoutPtr(self.handle);
            self.close();
            for (inner.ringSlice()) |*slot| {
                if (slot.occupied) {
                    outcome.discardPayload(&slot.value);
                    slot.occupied = false;
                }
            }
            const total_bytes = inner.total_bytes;
            const alignment = std.mem.Alignment.fromByteUnits(inner.slab_align);
            const raw: [*]u8 = @ptrCast(inner);
            alloc.rawFree(raw[0..total_bytes], alignment, @returnAddress());
            self.handle = undefined;
        }
    };
}

test "PubSub bounded ring, overflow policies, and drain on close" {
    const dom = comptime io_types.IoDomainId.named("pubsub_test");
    const Bus = PubSub(u64, dom);
    try std.testing.expectEqual(dom, Bus.io_domain);

    const spec = Bus.storageSpec(2, 2);
    var backing: [spec.size + spec.alignment]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&backing);

    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var bus = try Bus.prepare(fba.allocator(), io, 2, 2, .reject);
    defer bus.deinit(fba.allocator());

    const sub = try bus.subscribe();
    try std.testing.expect(try bus.publish(10, null));
    try std.testing.expect(try bus.publish(20, null));
    try std.testing.expectError(error.Full, bus.publish(30, null));

    bus.close();
    try std.testing.expectEqual(@as(?u64, 10), try bus.tryReceive(sub));
    try std.testing.expectEqual(@as(?u64, 20), try bus.tryReceive(sub));
    try std.testing.expectError(error.Shutdown, bus.tryReceive(sub));
    bus.unsubscribe(sub);
}

test "CallbackPubSub nonblocking publish dispatches to subscribers" {
    const dom = comptime io_types.IoDomainId.named("cb_pubsub_test");
    const Bus = CallbackPubSub(u32, dom);

    const spec = Bus.storageSpec(4, 2);
    var backing: [spec.size + spec.alignment]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&backing);

    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var bus = try Bus.prepare(fba.allocator(), io, 4, 2, .drop_oldest);
    defer bus.deinit(fba.allocator());

    const Sink = struct {
        sum: u32 = 0,
        fn onItem(ctx: ?*anyopaque, item: *const u32) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.sum += item.*;
        }
    };
    var sink: Sink = .{};
    const sub = try bus.subscribe(.{ .ctx = @ptrCast(&sink), .on_item = Sink.onItem });
    defer bus.unsubscribe(sub);

    try std.testing.expect(try bus.publish(5));
    try std.testing.expect(try bus.publish(7));
    try std.testing.expectEqual(@as(u32, 12), sink.sum);
}
