//! Domain-tagged, strictly budgeted resource `Pool` backed by a fixed
//! `SlotPool` slab and a pre-allocated FIFO borrower waiter table.
//!
//! Zero per-checkout heap allocations occur after `prepare`. All lifecycle
//! callbacks (`create_fn`, `destroy_fn`, `validate_fn`) execute strictly outside
//! the internal mutex. `shutdown()` waits for all active `Lease` handles to be
//! released or discarded.

const std = @import("std");
const mem_types = @import("../memory/types.zig");
const mem_pool = @import("../memory/pool.zig");
const io_types = @import("../io/types.zig");
const outcome = @import("../core/outcome.zig");
const cancellation = @import("../core/cancellation.zig");

const NONE_INDEX: usize = std.math.maxInt(usize);

/// Validation timing policy for pooled resources.
pub const ValidationPolicy = enum(u8) {
    none,
    on_borrow,
    on_return,
    both,
};

/// Configuration for `Pool`.
pub const PoolConfig = struct {
    capacity: usize,
    min_idle: usize = 0,
    idle_ttl_ns: ?u64 = null,
    validation: ValidationPolicy = .none,
    max_waiters: usize = 0,
    clock_ctx: ?*anyopaque = null,
    now_ns_fn: ?*const fn (?*anyopaque) u64 = null,
};

/// Typed error set for pool configuration, lifecycle, saturation, and cancellation.
pub const PoolError = error{
    InvalidConfiguration,
    Shutdown,
    Busy,
    Interrupted,
    ValidationFailed,
};

/// Lifecycle callbacks supplied by the consumer for creating, destroying, and
/// optionally validating pooled resources.
pub fn PoolLifecycle(comptime Resource: type, comptime E: type) type {
    return struct {
        ctx: ?*anyopaque = null,
        create_fn: *const fn (?*anyopaque) outcome.Result(Resource, E),
        destroy_fn: *const fn (?*anyopaque, *Resource) void,
        validate_fn: ?*const fn (?*anyopaque, *const Resource) bool = null,
    };
}

fn readNowNs(io: std.Io, clock_ctx: ?*anyopaque, now_ns_fn: ?*const fn (?*anyopaque) u64) u64 {
    if (now_ns_fn) |f| return f(clock_ctx);
    const raw = std.Io.Clock.awake.now(io);
    const ts = switch (@typeInfo(@TypeOf(raw))) {
        .error_union => raw catch return 0,
        else => raw,
    };
    return if (ts.nanoseconds <= 0) 0 else @intCast(ts.nanoseconds);
}

/// Domain-tagged bounded resource pool backed strictly by a fixed `SlotPool` slab.
pub fn Pool(
    comptime Resource: type,
    comptime E: type,
    comptime domain: io_types.IoDomainId,
) type {
    const Lifecycle = PoolLifecycle(Resource, E);

    const Slot = struct {
        resource: Resource,
        returned_at_ns: u64,
    };

    const ResourcePool = mem_pool.SlotPool(Slot);

    const WaiterState = enum(u8) {
        free,
        waiting,
        granted_lease,
        granted_slot,
        shutdown,
    };

    const WaiterNode = struct {
        state: WaiterState,
        lease: ?ResourcePool.Lease,
        prev: usize,
        next: usize,
        next_free: usize,
    };

    return struct {
        const Self = @This();

        pub const io_domain: io_types.IoDomainId = domain;
        pub const PrepareError = mem_types.MemoryError || PoolError;

        const Inner = opaque {};

        const InnerLayout = struct {
            io: std.Io,
            mutex: std.Io.Mutex,
            cond: std.Io.Condition,
            config: PoolConfig,
            lifecycle: Lifecycle,
            slots: ResourcePool,
            idle_ring: []?ResourcePool.Lease,
            idle_head: usize,
            idle_len: usize,
            waiters: []WaiterNode,
            wait_head: usize,
            wait_tail: usize,
            wait_free_head: usize,
            active_waiters: usize,
            active_leases: usize,
            closed: bool,

            fn nowNs(self: *const InnerLayout) u64 {
                return readNowNs(self.io, self.config.clock_ctx, self.config.now_ns_fn);
            }

            fn isIdleExpired(self: *const InnerLayout, returned_at_ns: u64, now_ns: u64) bool {
                const ttl = self.config.idle_ttl_ns orelse return false;
                return now_ns >= returned_at_ns +| ttl;
            }

            fn pushIdleLocked(self: *InnerLayout, lease: ResourcePool.Lease) void {
                std.debug.assert(self.idle_len < self.idle_ring.len);
                const tail = (self.idle_head + self.idle_len) % self.idle_ring.len;
                self.idle_ring[tail] = lease;
                self.idle_len += 1;
            }

            fn popIdleLocked(self: *InnerLayout) ?ResourcePool.Lease {
                if (self.idle_len == 0) return null;
                const lease = self.idle_ring[self.idle_head].?;
                self.idle_ring[self.idle_head] = null;
                self.idle_head = (self.idle_head + 1) % self.idle_ring.len;
                self.idle_len -= 1;
                return lease;
            }

            fn allocWaiterLocked(self: *InnerLayout) PoolError!usize {
                const idx = self.wait_free_head;
                if (idx == NONE_INDEX) return error.Busy;
                const node = &self.waiters[idx];
                self.wait_free_head = node.next_free;
                node.* = .{
                    .state = .waiting,
                    .lease = null,
                    .prev = self.wait_tail,
                    .next = NONE_INDEX,
                    .next_free = NONE_INDEX,
                };
                if (self.wait_tail != NONE_INDEX) {
                    self.waiters[self.wait_tail].next = idx;
                } else {
                    self.wait_head = idx;
                }
                self.wait_tail = idx;
                self.active_waiters += 1;
                return idx;
            }

            fn unlinkWaiterLocked(self: *InnerLayout, idx: usize) void {
                const node = &self.waiters[idx];
                if (node.prev != NONE_INDEX) {
                    self.waiters[node.prev].next = node.next;
                } else if (self.wait_head == idx) {
                    self.wait_head = node.next;
                }
                if (node.next != NONE_INDEX) {
                    self.waiters[node.next].prev = node.prev;
                } else if (self.wait_tail == idx) {
                    self.wait_tail = node.prev;
                }
                node.prev = NONE_INDEX;
                node.next = NONE_INDEX;
            }

            fn freeWaiterLocked(self: *InnerLayout, idx: usize) void {
                const node = &self.waiters[idx];
                node.state = .free;
                node.lease = null;
                node.prev = NONE_INDEX;
                node.next = NONE_INDEX;
                node.next_free = self.wait_free_head;
                self.wait_free_head = idx;
                self.active_waiters -= 1;
            }

            fn handoffLeaseToWaiterLocked(self: *InnerLayout, lease: ResourcePool.Lease) bool {
                const head = self.wait_head;
                if (head == NONE_INDEX) return false;
                self.unlinkWaiterLocked(head);
                self.waiters[head].lease = lease;
                self.waiters[head].state = .granted_lease;
                self.active_leases += 1;
                self.cond.broadcast(self.io);
                return true;
            }

            fn handoffSlotToWaiterLocked(self: *InnerLayout, empty_slot: ResourcePool.Lease) bool {
                const head = self.wait_head;
                if (head == NONE_INDEX) return false;
                self.unlinkWaiterLocked(head);
                self.waiters[head].lease = empty_slot;
                self.waiters[head].state = .granted_slot;
                self.active_leases += 1;
                self.cond.broadcast(self.io);
                return true;
            }

            fn returnEmptySlotLocked(self: *InnerLayout, slot_lease: *ResourcePool.Lease) void {
                if (!self.closed and self.wait_head != NONE_INDEX) {
                    const transfer = slot_lease.*;
                    slot_lease.inner = null;
                    _ = self.handoffSlotToWaiterLocked(transfer);
                    return;
                }
                slot_lease.release();
            }
        };

        /// Exclusive lease over a pooled `Resource`. Must be finished via `release`
        /// or `discard` (or `deinit`, which aliases `release`).
        pub const Lease = struct {
            pub const effect_output_owner_witness = true;
            pub const effect_owned_payload = true;

            inner: ?*InnerLayout,
            slot: ResourcePool.Lease,

            /// Mutable pointer to the exclusively leased resource.
            pub fn resource(self: *Lease) *Resource {
                std.debug.assert(self.inner != null);
                return &self.slot.valuePtr().resource;
            }

            /// Immutable pointer to the exclusively leased resource.
            pub fn resourceConst(self: Lease) *const Resource {
                std.debug.assert(self.inner != null);
                return &self.slot.valueConstPtr().resource;
            }

            /// Return the resource to the pool (validating if configured) or destroy
            /// it if invalid or the pool is shutting down. Idempotent.
            pub fn release(self: *Lease) void {
                const inner = self.inner orelse return;
                self.inner = null;

                const validate_on_return =
                    inner.config.validation == .on_return or inner.config.validation == .both;

                var healthy = true;
                if (validate_on_return) {
                    if (inner.lifecycle.validate_fn) |vfn| {
                        healthy = vfn(inner.lifecycle.ctx, &self.slot.valueConstPtr().resource);
                    }
                }

                inner.mutex.lockUncancelable(inner.io);
                if (!healthy or inner.closed) {
                    inner.mutex.unlock(inner.io);
                    inner.lifecycle.destroy_fn(inner.lifecycle.ctx, &self.slot.valuePtr().resource);

                    inner.mutex.lockUncancelable(inner.io);
                    inner.active_leases -= 1;
                    inner.returnEmptySlotLocked(&self.slot);
                    inner.cond.broadcast(inner.io);
                    inner.mutex.unlock(inner.io);
                    return;
                }

                self.slot.valuePtr().returned_at_ns = inner.nowNs();
                inner.active_leases -= 1;
                if (!inner.handoffLeaseToWaiterLocked(self.slot)) {
                    inner.pushIdleLocked(self.slot);
                }
                self.slot.inner = null;
                inner.cond.broadcast(inner.io);
                inner.mutex.unlock(inner.io);
            }

            /// Destroy the resource immediately and return its slot to the pool so a
            /// waiting FIFO borrower can create a replacement. Idempotent.
            pub fn discard(self: *Lease) void {
                const inner = self.inner orelse return;
                self.inner = null;

                inner.lifecycle.destroy_fn(inner.lifecycle.ctx, &self.slot.valuePtr().resource);

                inner.mutex.lockUncancelable(inner.io);
                inner.active_leases -= 1;
                inner.returnEmptySlotLocked(&self.slot);
                inner.cond.broadcast(inner.io);
                inner.mutex.unlock(inner.io);
            }

            /// Alias for `release` for uniform `outcome.discardPayload` integration.
            pub fn deinit(self: *Lease) void {
                self.release();
            }
        };

        handle: *Inner,

        fn layoutPtr(handle: *Inner) *InnerLayout {
            return @ptrCast(@alignCast(handle));
        }

        fn onCancel(ptr: *anyopaque) void {
            const inner: *InnerLayout = @ptrCast(@alignCast(ptr));
            inner.mutex.lockUncancelable(inner.io);
            inner.cond.broadcast(inner.io);
            inner.mutex.unlock(inner.io);
        }

        /// Exact `SlotPool(Slot)` slab specification for `capacity` pooled resources.
        pub fn storageSpec(comptime capacity: usize) mem_types.AllocationSpec {
            return ResourcePool.storageSpec(capacity);
        }

        /// Complete allocation specifications covering `InnerLayout`, `ResourcePool`,
        /// the idle ring, and the FIFO waiter table for `capacity` and `max_waiters`.
        pub fn totalStorageSpec(
            comptime capacity: usize,
            comptime max_waiters: usize,
        ) [4]mem_types.AllocationSpec {
            return .{
                mem_types.AllocationSpec.of(InnerLayout, 1),
                ResourcePool.storageSpec(capacity),
                mem_types.AllocationSpec.slice(?ResourcePool.Lease, capacity, 1),
                if (max_waiters > 0)
                    mem_types.AllocationSpec.slice(WaiterNode, max_waiters, 1)
                else
                    .{ .size = 0, .alignment = 1, .count = 0 },
            };
        }

        /// Prepare a bounded resource pool backed by a fixed `SlotPool(Slot)` slab,
        /// fixed idle ring, and fixed FIFO waiter table. Pre-warms `config.min_idle`
        /// resources; rolls back cleanly on any failure.
        pub fn prepare(
            alloc: std.mem.Allocator,
            io: std.Io,
            config: PoolConfig,
            lifecycle: Lifecycle,
        ) PrepareError!Self {
            if (config.capacity == 0 or config.min_idle > config.capacity) {
                return error.InvalidConfiguration;
            }
            if (config.validation != .none and lifecycle.validate_fn == null) {
                return error.InvalidConfiguration;
            }

            const inner = alloc.create(InnerLayout) catch return error.CollectionReservationFailed;
            errdefer alloc.destroy(inner);

            var slots = try ResourcePool.prepareZeroed(alloc, config.capacity);
            errdefer slots.deinit(alloc, null);

            const idle_ring = alloc.alloc(?ResourcePool.Lease, config.capacity) catch
                return error.CollectionReservationFailed;
            errdefer alloc.free(idle_ring);
            @memset(idle_ring, null);

            const waiters: []WaiterNode = if (config.max_waiters > 0)
                alloc.alloc(WaiterNode, config.max_waiters) catch return error.CollectionReservationFailed
            else
                &.{};
            errdefer if (waiters.len > 0) alloc.free(waiters);

            for (waiters, 0..) |*w, idx| {
                w.* = .{
                    .state = .free,
                    .lease = null,
                    .prev = NONE_INDEX,
                    .next = NONE_INDEX,
                    .next_free = if (idx + 1 < config.max_waiters) idx + 1 else NONE_INDEX,
                };
            }

            inner.* = .{
                .io = io,
                .mutex = .init,
                .cond = .init,
                .config = config,
                .lifecycle = lifecycle,
                .slots = slots,
                .idle_ring = idle_ring,
                .idle_head = 0,
                .idle_len = 0,
                .waiters = waiters,
                .wait_head = NONE_INDEX,
                .wait_tail = NONE_INDEX,
                .wait_free_head = if (config.max_waiters > 0) 0 else NONE_INDEX,
                .active_waiters = 0,
                .active_leases = 0,
                .closed = false,
            };

            // Pre-warm `min_idle` resources.
            var warmed: usize = 0;
            errdefer {
                while (inner.popIdleLocked()) |l| {
                    var slot_lease = l;
                    lifecycle.destroy_fn(lifecycle.ctx, &slot_lease.valuePtr().resource);
                    slot_lease.release();
                }
            }
            while (warmed < config.min_idle) : (warmed += 1) {
                var slot_lease = try inner.slots.tryCheckout();
                switch (lifecycle.create_fn(lifecycle.ctx)) {
                    .ok => |res| {
                        slot_lease.valuePtr().* = .{
                            .resource = res,
                            .returned_at_ns = inner.nowNs(),
                        };
                        inner.pushIdleLocked(slot_lease);
                    },
                    .err => |err_val| {
                        var drop = err_val;
                        outcome.discardPayload(&drop);
                        slot_lease.release();
                        return error.InvalidConfiguration;
                    },
                }
            }

            return .{ .handle = @ptrCast(inner) };
        }

        fn validateOrDestroyIdle(
            inner: *InnerLayout,
            slot_lease: *ResourcePool.Lease,
            now_ns: u64,
        ) bool {
            if (inner.isIdleExpired(slot_lease.valueConstPtr().returned_at_ns, now_ns)) {
                inner.lifecycle.destroy_fn(inner.lifecycle.ctx, &slot_lease.valuePtr().resource);
                return false;
            }
            const validate_on_borrow =
                inner.config.validation == .on_borrow or inner.config.validation == .both;
            if (validate_on_borrow) {
                if (inner.lifecycle.validate_fn) |vfn| {
                    if (!vfn(inner.lifecycle.ctx, &slot_lease.valueConstPtr().resource)) {
                        inner.lifecycle.destroy_fn(inner.lifecycle.ctx, &slot_lease.valuePtr().resource);
                        return false;
                    }
                }
            }
            return true;
        }

        fn createInSlot(
            inner: *InnerLayout,
            slot_lease: ResourcePool.Lease,
        ) outcome.Result(Lease, E) {
            var sl = slot_lease;
            switch (inner.lifecycle.create_fn(inner.lifecycle.ctx)) {
                .ok => |res| {
                    sl.valuePtr().* = .{
                        .resource = res,
                        .returned_at_ns = inner.nowNs(),
                    };
                    return .{ .ok = .{ .inner = inner, .slot = sl } };
                },
                .err => |err_val| {
                    inner.mutex.lockUncancelable(inner.io);
                    inner.active_leases -= 1;
                    inner.returnEmptySlotLocked(&sl);
                    inner.cond.broadcast(inner.io);
                    inner.mutex.unlock(inner.io);
                    return .{ .err = err_val };
                },
            }
        }

        /// Attempt to borrow an exclusive `Lease` without blocking.
        /// Returns `null` if the pool is currently at capacity or waiters are queued.
        pub fn tryAcquire(self: Self) PoolError!?outcome.Result(Lease, E) {
            const inner = layoutPtr(self.handle);
            while (true) {
                inner.mutex.lockUncancelable(inner.io);
                if (inner.closed) {
                    inner.mutex.unlock(inner.io);
                    return error.Shutdown;
                }
                if (inner.wait_head != NONE_INDEX) {
                    inner.mutex.unlock(inner.io);
                    return null;
                }
                const now_ns = inner.nowNs();
                if (inner.popIdleLocked()) |idle_lease| {
                    var sl = idle_lease;
                    inner.active_leases += 1;
                    inner.mutex.unlock(inner.io);

                    if (validateOrDestroyIdle(inner, &sl, now_ns)) {
                        return .{ .ok = .{ .inner = inner, .slot = sl } };
                    }
                    // Expired or failed validation; release slot and retry.
                    inner.mutex.lockUncancelable(inner.io);
                    inner.active_leases -= 1;
                    inner.returnEmptySlotLocked(&sl);
                    inner.cond.broadcast(inner.io);
                    inner.mutex.unlock(inner.io);
                    continue;
                }

                if (inner.slots.tryCheckout()) |empty_slot| {
                    inner.active_leases += 1;
                    inner.mutex.unlock(inner.io);
                    return createInSlot(inner, empty_slot);
                } else |_| {
                    inner.mutex.unlock(inner.io);
                    return null;
                }
            }
        }

        /// Borrow an exclusive `Lease` in strict FIFO order, suspending until a
        /// resource or slot becomes available, `cancel` is requested, or `shutdown()` runs.
        pub fn acquire(
            self: Self,
            cancel: ?*cancellation.Cancellation,
        ) PoolError!outcome.Result(Lease, E) {
            const inner = layoutPtr(self.handle);

            while (true) {
                const waiter_idx: usize = blk: {
                    inner.mutex.lockUncancelable(inner.io);
                    if (inner.closed) {
                        inner.mutex.unlock(inner.io);
                        return error.Shutdown;
                    }
                    if (cancel) |tok| {
                        if (tok.isRequested()) {
                            inner.mutex.unlock(inner.io);
                            return error.Interrupted;
                        }
                    }

                    if (inner.wait_head == NONE_INDEX) {
                        const now_ns = inner.nowNs();
                        if (inner.popIdleLocked()) |idle_lease| {
                            var sl = idle_lease;
                            inner.active_leases += 1;
                            inner.mutex.unlock(inner.io);

                            if (validateOrDestroyIdle(inner, &sl, now_ns)) {
                                return .{ .ok = .{ .inner = inner, .slot = sl } };
                            }
                            inner.mutex.lockUncancelable(inner.io);
                            inner.active_leases -= 1;
                            inner.returnEmptySlotLocked(&sl);
                            inner.cond.broadcast(inner.io);
                            inner.mutex.unlock(inner.io);
                            continue;
                        }

                        if (inner.slots.tryCheckout()) |empty_slot| {
                            inner.active_leases += 1;
                            inner.mutex.unlock(inner.io);
                            return createInSlot(inner, empty_slot);
                        } else |_| {}
                    }

                    const idx = inner.allocWaiterLocked() catch |err| {
                        inner.mutex.unlock(inner.io);
                        return err;
                    };
                    inner.mutex.unlock(inner.io);
                    break :blk idx;
                };

                var reg: cancellation.Cancellation.Registration = undefined;
                if (cancel) |tok| {
                    tok.register(&reg, @ptrCast(inner), onCancel);
                }
                defer if (cancel != null) reg.unregister();

                inner.mutex.lockUncancelable(inner.io);
                while (true) {
                    const node = &inner.waiters[waiter_idx];
                    switch (node.state) {
                        .granted_lease => {
                            var sl = node.lease.?;
                            const now_ns = inner.nowNs();
                            inner.freeWaiterLocked(waiter_idx);
                            inner.mutex.unlock(inner.io);

                            if (validateOrDestroyIdle(inner, &sl, now_ns)) {
                                return .{ .ok = .{ .inner = inner, .slot = sl } };
                            }
                            // Idle resource failed borrow validation; release slot and retry.
                            inner.mutex.lockUncancelable(inner.io);
                            inner.active_leases -= 1;
                            inner.returnEmptySlotLocked(&sl);
                            inner.cond.broadcast(inner.io);
                            inner.mutex.unlock(inner.io);
                            break;
                        },
                        .granted_slot => {
                            var sl = node.lease.?;
                            inner.freeWaiterLocked(waiter_idx);
                            if (cancel) |tok| {
                                if (tok.isRequested()) {
                                    inner.active_leases -= 1;
                                    inner.returnEmptySlotLocked(&sl);
                                    inner.cond.broadcast(inner.io);
                                    inner.mutex.unlock(inner.io);
                                    return error.Interrupted;
                                }
                            }
                            inner.mutex.unlock(inner.io);
                            return createInSlot(inner, sl);
                        },
                        .shutdown => {
                            inner.freeWaiterLocked(waiter_idx);
                            inner.mutex.unlock(inner.io);
                            return error.Shutdown;
                        },
                        .waiting => {
                            if (cancel) |tok| {
                                if (tok.isRequested()) {
                                    inner.unlinkWaiterLocked(waiter_idx);
                                    inner.freeWaiterLocked(waiter_idx);
                                    inner.mutex.unlock(inner.io);
                                    return error.Interrupted;
                                }
                            }
                            inner.cond.waitUncancelable(inner.io, &inner.mutex);
                        },
                        .free => unreachable,
                    }
                }
            }
        }

        /// Close the pool to new acquisitions, fail queued waiters with `error.Shutdown`,
        /// destroy all idle resources, and wait until all active `Lease` handles are
        /// released or discarded.
        pub fn shutdown(self: Self) void {
            const inner = layoutPtr(self.handle);
            inner.mutex.lockUncancelable(inner.io);
            inner.closed = true;

            var cur = inner.wait_head;
            while (cur != NONE_INDEX) {
                const next = inner.waiters[cur].next;
                inner.waiters[cur].prev = NONE_INDEX;
                inner.waiters[cur].next = NONE_INDEX;
                inner.waiters[cur].state = .shutdown;
                cur = next;
            }
            inner.wait_head = NONE_INDEX;
            inner.wait_tail = NONE_INDEX;
            inner.cond.broadcast(inner.io);

            // Drain idle resources and destroy them outside `inner.mutex`.
            while (true) {
                if (inner.popIdleLocked()) |idle_lease| {
                    var sl = idle_lease;
                    inner.mutex.unlock(inner.io);
                    inner.lifecycle.destroy_fn(inner.lifecycle.ctx, &sl.valuePtr().resource);
                    sl.release();
                    inner.mutex.lockUncancelable(inner.io);
                    continue;
                }
                if (inner.active_leases == 0) {
                    inner.mutex.unlock(inner.io);
                    return;
                }
                inner.cond.waitUncancelable(inner.io, &inner.mutex);
            }
        }

        /// Shut down the pool, wait for active leases, and free all fixed slabs.
        pub fn deinit(self: *Self, alloc: std.mem.Allocator) void {
            const inner = layoutPtr(self.handle);
            self.shutdown();
            std.debug.assert(inner.active_leases == 0 and inner.idle_len == 0 and inner.active_waiters == 0);
            inner.slots.deinit(alloc, null);
            alloc.free(inner.idle_ring);
            if (inner.waiters.len > 0) {
                alloc.free(inner.waiters);
            }
            alloc.destroy(inner);
            self.handle = undefined;
        }
    };
}

test "Pool reuses idle resources, honors discard, and shuts down cleanly" {
    const dom = comptime io_types.IoDomainId.named("pool_test");
    const Err = enum { create_failed };
    const Res = struct { id: usize };
    const P = Pool(Res, Err, dom);
    try std.testing.expectEqual(dom, P.io_domain);

    const Tracker = struct {
        created: usize = 0,
        destroyed: usize = 0,

        fn create(ctx: ?*anyopaque) outcome.Result(Res, Err) {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.created += 1;
            return .{ .ok = .{ .id = self.created } };
        }

        fn destroy(ctx: ?*anyopaque, _: *Res) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.destroyed += 1;
        }
    };

    var tracker: Tracker = .{};
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var pool = try P.prepare(std.testing.allocator, io, .{
        .capacity = 2,
        .min_idle = 1,
        .max_waiters = 2,
    }, .{
        .ctx = @ptrCast(&tracker),
        .create_fn = Tracker.create,
        .destroy_fn = Tracker.destroy,
    });
    defer pool.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 1), tracker.created);

    var l1 = (try pool.acquire(null)).ok;
    try std.testing.expectEqual(@as(usize, 1), l1.resourceConst().id);
    var l2 = (try pool.acquire(null)).ok;
    try std.testing.expectEqual(@as(usize, 2), l2.resourceConst().id);
    try std.testing.expect((try pool.tryAcquire()) == null);

    l1.release();
    var l3 = (try pool.acquire(null)).ok;
    try std.testing.expectEqual(@as(usize, 1), l3.resourceConst().id);

    l3.discard();
    try std.testing.expectEqual(@as(usize, 1), tracker.destroyed);
    l2.release();

    pool.shutdown();
    try std.testing.expectEqual(@as(usize, 2), tracker.destroyed);
}
