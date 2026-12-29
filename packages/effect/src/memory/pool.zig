//! Fixed-capacity, generation-guarded slot pools with single-allocation slab backing.
//!
//! Callers hold only an opaque handle (`*Inner`) so slab storage cannot be
//! constructed or copied by value. Generation exhaustion permanently retires a
//! slot rather than wrapping and risking ABA aliasing.

const std = @import("std");
const types = @import("types.zig");

const NONE_INDEX: usize = std.math.maxInt(usize);

/// Snapshot of pool capacity, utilization, retirements, and admission counters.
pub const SlotPoolUsage = struct {
    capacity: usize,
    active: usize,
    high_water_active: usize,
    retired: usize,
    closed: bool,
    attempts: usize,
    refusals: usize,
};

const SlotState = enum(u8) {
    free,
    exclusive,
    shared,
    retired,
};

const Record = struct {
    state: SlotState,
    generation: u64,
    strong_count: usize,
    weak_count: usize,
    next_free: usize,
};

const SlabLayout = struct {
    records_offset: usize,
    values_offset: usize,
    total_bytes: usize,
    slab_align: usize,
};

fn checkedAlignForward(offset: usize, alignment: usize) types.MemoryError!usize {
    if (alignment == 0 or !std.math.isPowerOfTwo(alignment)) return error.InvalidLayout;
    const mask = alignment - 1;
    const bumped = std.math.add(usize, offset, mask) catch return error.ArithmeticOverflow;
    return bumped & ~mask;
}

fn computeLayout(comptime T: type, comptime InnerLayoutType: type, count: usize) types.MemoryError!SlabLayout {
    const align_inner = @alignOf(InnerLayoutType);
    const align_record = @alignOf(Record);
    const align_value = @max(@as(usize, 1), @alignOf(T));
    const slab_align = @max(align_inner, @max(align_record, align_value));

    const records_offset = try checkedAlignForward(@sizeOf(InnerLayoutType), align_record);
    const records_bytes = std.math.mul(usize, count, @sizeOf(Record)) catch return error.ArithmeticOverflow;
    const after_records = std.math.add(usize, records_offset, records_bytes) catch return error.ArithmeticOverflow;

    const values_offset = try checkedAlignForward(after_records, align_value);
    const values_bytes = std.math.mul(usize, count, @sizeOf(T)) catch return error.ArithmeticOverflow;
    const total_bytes = std.math.add(usize, values_offset, values_bytes) catch return error.ArithmeticOverflow;

    return .{
        .records_offset = records_offset,
        .values_offset = values_offset,
        .total_bytes = total_bytes,
        .slab_align = slab_align,
    };
}

/// Fixed-capacity slot pool whose metadata, generation records, and payloads live
/// in a single contiguous allocation behind an opaque handle.
pub fn SlotPool(comptime T: type) type {
    return struct {
        const Self = @This();

        /// Private opaque handle type so callers cannot construct or copy slab storage by value.
        const Inner = opaque {};

        const InnerLayout = struct {
            gate: std.atomic.Value(bool),
            capacity: usize,
            active: usize,
            high_water_active: usize,
            retired: usize,
            closed: bool,
            attempts: usize,
            refusals: usize,
            free_head: usize,
            records_offset: usize,
            values_offset: usize,
            total_bytes: usize,
            slab_align: usize,

            fn lock(self: *InnerLayout) void {
                while (self.gate.cmpxchgWeak(false, true, .acquire, .monotonic) != null) {
                    std.atomic.spinLoopHint();
                }
            }

            fn unlock(self: *InnerLayout) void {
                self.gate.store(false, .release);
            }

            fn basePtr(self: *InnerLayout) [*]u8 {
                return @ptrCast(self);
            }

            fn recordsSlice(self: *InnerLayout) []Record {
                if (self.capacity == 0) return &.{};
                const raw = self.basePtr() + self.records_offset;
                const ptr: [*]Record = @ptrCast(@alignCast(raw));
                return ptr[0..self.capacity];
            }

            fn valuePtrAt(self: *InnerLayout, index: usize) *T {
                if (@sizeOf(T) == 0) {
                    return @ptrFromInt(@max(@as(usize, 1), @alignOf(T)));
                }
                const raw = self.basePtr() + self.values_offset;
                const ptr: [*]T = @ptrCast(@alignCast(raw));
                return &ptr[index];
            }

            fn releaseActiveSlotLocked(self: *InnerLayout, index: usize) void {
                const records = self.recordsSlice();
                const rec = &records[index];
                self.active -= 1;
                rec.strong_count = 0;

                if (rec.generation == std.math.maxInt(u64)) {
                    rec.state = .retired;
                    rec.next_free = NONE_INDEX;
                    self.retired += 1;
                } else {
                    rec.generation += 1;
                    rec.state = .free;
                    rec.next_free = self.free_head;
                    self.free_head = index;
                }
            }
        };

        handle: *Inner,

        fn layoutPtr(handle: *Inner) *InnerLayout {
            return @ptrCast(@alignCast(handle));
        }

        fn toHandle(inner: *InnerLayout) *Inner {
            return @ptrCast(inner);
        }

        /// Exact single-allocation byte size and alignment required for `count` slots.
        pub fn storageSpec(comptime count: usize) types.AllocationSpec {
            return comptime blk: {
                const layout = computeLayout(T, InnerLayout, count) catch {
                    @compileError("SlotPool.storageSpec overflowed usize");
                };
                break :blk .{
                    .size = layout.total_bytes,
                    .alignment = layout.slab_align,
                };
            };
        }

        /// Prepare a fixed-capacity pool in a single contiguous allocation and initialize
        /// each slot via `init_fn(init_ctx, index)`. Rolls back and frees the slab on failure.
        pub fn prepare(
            alloc: std.mem.Allocator,
            count: usize,
            init_ctx: anytype,
            comptime init_fn: fn (@TypeOf(init_ctx), usize) types.MemoryError!T,
        ) types.MemoryError!Self {
            const layout = try computeLayout(T, InnerLayout, count);
            const alignment = std.mem.Alignment.fromByteUnits(layout.slab_align);
            const raw = alloc.rawAlloc(layout.total_bytes, alignment, @returnAddress()) orelse
                return error.CollectionReservationFailed;
            const slab = raw[0..layout.total_bytes];

            var initialized_count: usize = 0;
            errdefer {
                if (@sizeOf(T) > 0 and initialized_count > 0) {
                    const bytes_to_clear = initialized_count * @sizeOf(T);
                    @memset(slab[layout.values_offset .. layout.values_offset + bytes_to_clear], 0);
                }
                alloc.rawFree(slab, alignment, @returnAddress());
            }

            const inner: *InnerLayout = @ptrCast(@alignCast(raw));
            initInnerMetadata(inner, count, layout);

            var i: usize = 0;
            while (i < count) : (i += 1) {
                const value = try init_fn(init_ctx, i);
                if (@sizeOf(T) > 0) {
                    inner.valuePtrAt(i).* = value;
                }
                initialized_count = i + 1;
            }

            return .{ .handle = toHandle(inner) };
        }

        /// Prepare a fixed-capacity pool in a single contiguous allocation with zeroed slot payloads.
        pub fn prepareZeroed(alloc: std.mem.Allocator, count: usize) types.MemoryError!Self {
            const layout = try computeLayout(T, InnerLayout, count);
            const alignment = std.mem.Alignment.fromByteUnits(layout.slab_align);
            const raw = alloc.rawAlloc(layout.total_bytes, alignment, @returnAddress()) orelse
                return error.CollectionReservationFailed;
            const slab = raw[0..layout.total_bytes];

            if (@sizeOf(T) > 0 and count > 0) {
                const values_bytes = count * @sizeOf(T);
                @memset(slab[layout.values_offset .. layout.values_offset + values_bytes], 0);
            }

            const inner: *InnerLayout = @ptrCast(@alignCast(raw));
            initInnerMetadata(inner, count, layout);

            return .{ .handle = toHandle(inner) };
        }

        fn initInnerMetadata(inner: *InnerLayout, count: usize, layout: SlabLayout) void {
            inner.* = .{
                .gate = .init(false),
                .capacity = count,
                .active = 0,
                .high_water_active = 0,
                .retired = 0,
                .closed = false,
                .attempts = 0,
                .refusals = 0,
                .free_head = if (count > 0) 0 else NONE_INDEX,
                .records_offset = layout.records_offset,
                .values_offset = layout.values_offset,
                .total_bytes = layout.total_bytes,
                .slab_align = layout.slab_align,
            };

            const records = inner.recordsSlice();
            for (records, 0..) |*rec, idx| {
                rec.* = .{
                    .state = .free,
                    .generation = 1,
                    .strong_count = 0,
                    .weak_count = 0,
                    .next_free = if (idx + 1 < count) idx + 1 else NONE_INDEX,
                };
            }
        }

        /// Attempt to check out an exclusive slot lease without blocking or growing.
        pub fn tryCheckout(self: Self) types.MemoryError!Lease {
            const inner = layoutPtr(self.handle);
            inner.lock();
            defer inner.unlock();

            inner.attempts += 1;

            if (inner.closed) {
                inner.refusals += 1;
                return error.Closed;
            }

            const index = inner.free_head;
            if (index == NONE_INDEX) {
                inner.refusals += 1;
                return error.NoSlot;
            }

            const records = inner.recordsSlice();
            const rec = &records[index];
            inner.free_head = rec.next_free;
            rec.next_free = NONE_INDEX;
            rec.state = .exclusive;
            rec.strong_count = 1;

            inner.active += 1;
            if (inner.active > inner.high_water_active) {
                inner.high_water_active = inner.active;
            }

            return .{
                .inner = inner,
                .index = index,
                .generation = rec.generation,
            };
        }

        /// Close the pool to new checkouts while allowing active leases to release cleanly.
        pub fn close(self: Self) void {
            const inner = layoutPtr(self.handle);
            inner.lock();
            defer inner.unlock();
            inner.closed = true;
        }

        /// Return a consistent snapshot of pool utilization and admission counters.
        pub fn usage(self: Self) SlotPoolUsage {
            const inner = layoutPtr(self.handle);
            inner.lock();
            defer inner.unlock();
            return .{
                .capacity = inner.capacity,
                .active = inner.active,
                .high_water_active = inner.high_water_active,
                .retired = inner.retired,
                .closed = inner.closed,
                .attempts = inner.attempts,
                .refusals = inner.refusals,
            };
        }

        /// Tear down all slot payloads (if `deinit_fn` is provided) and free the backing slab.
        pub fn deinit(
            self: *Self,
            alloc: std.mem.Allocator,
            comptime deinit_fn: ?*const fn (*T) void,
        ) void {
            const inner = layoutPtr(self.handle);
            std.debug.assert(inner.active == 0);
            if (comptime deinit_fn != null) {
                const drop = deinit_fn.?;
                var i: usize = 0;
                while (i < inner.capacity) : (i += 1) {
                    drop(inner.valuePtrAt(i));
                }
            }
            const total_bytes = inner.total_bytes;
            const alignment = std.mem.Alignment.fromByteUnits(inner.slab_align);
            const raw: [*]u8 = @ptrCast(inner);
            alloc.rawFree(raw[0..total_bytes], alignment, @returnAddress());
            self.handle = undefined;
        }

        /// Exclusive mutable lease over a checked-out slot.
        pub const Lease = struct {
            pub const effect_output_owner_witness = true;

            inner: ?*InnerLayout,
            index: usize,
            generation: u64,

            /// Mutable pointer to the leased slot value.
            pub fn valuePtr(self: Lease) *T {
                const inner = self.inner orelse @panic("SlotPool.Lease used after release or share");
                return inner.valuePtrAt(self.index);
            }

            /// Immutable pointer to the leased slot value.
            pub fn valueConstPtr(self: Lease) *const T {
                const inner = self.inner orelse @panic("SlotPool.Lease used after release or share");
                return inner.valuePtrAt(self.index);
            }

            /// Convert this exclusive lease into a reference-counted immutable `SharedSlot(T)`.
            /// Consumes the lease; subsequent `release` calls on this lease are no-ops.
            pub fn share(self: *Lease) SharedSlot(T) {
                const inner = self.inner orelse @panic("SlotPool.Lease.share called after release or share");
                inner.lock();
                defer inner.unlock();

                const rec = &inner.recordsSlice()[self.index];
                std.debug.assert(rec.state == .exclusive and rec.generation == self.generation);
                rec.state = .shared;
                rec.strong_count = 1;

                self.inner = null;
                return .{
                    .inner = inner,
                    .index = self.index,
                    .generation = self.generation,
                };
            }

            /// Return the slot to the pool, advancing generation or retiring on exhaustion.
            pub fn release(self: *Lease) void {
                const inner = self.inner orelse return;
                self.inner = null;

                inner.lock();
                defer inner.unlock();

                const rec = &inner.recordsSlice()[self.index];
                std.debug.assert(rec.state == .exclusive and rec.generation == self.generation);
                inner.releaseActiveSlotLocked(self.index);
            }
        };
    };
}

/// Reference-counted immutable handle to a shared slot in `SlotPool(U)`.
pub fn SharedSlot(comptime U: type) type {
    const Pool = SlotPool(U);
    return struct {
        const Self = @This();

        pub const effect_output_owner_witness = true;

        inner: ?*Pool.InnerLayout,
        index: usize,
        generation: u64,

        /// Immutable pointer to the shared slot value.
        pub fn valueConstPtr(self: Self) *const U {
            const inner = self.inner orelse @panic("SharedSlot used after release");
            return inner.valuePtrAt(self.index);
        }

        /// Increment the strong owner count without allocating. Returns `error.OwnerLimit` on saturation.
        pub fn tryClone(self: Self) types.MemoryError!Self {
            const inner = self.inner orelse return error.Closed;
            inner.lock();
            defer inner.unlock();

            const rec = &inner.recordsSlice()[self.index];
            std.debug.assert(rec.state == .shared and rec.generation == self.generation and rec.strong_count > 0);
            if (rec.strong_count == std.math.maxInt(usize)) {
                return error.OwnerLimit;
            }
            rec.strong_count += 1;
            return .{
                .inner = inner,
                .index = self.index,
                .generation = self.generation,
            };
        }

        /// Create a generation-checked weak observer for this shared slot.
        pub fn downgrade(self: Self) WeakSlot(U) {
            const inner = self.inner orelse @panic("SharedSlot.downgrade called after release");
            inner.lock();
            defer inner.unlock();

            const rec = &inner.recordsSlice()[self.index];
            std.debug.assert(rec.state == .shared and rec.generation == self.generation and rec.strong_count > 0);
            rec.weak_count += 1;
            return .{
                .inner = inner,
                .index = self.index,
                .generation = self.generation,
            };
        }

        /// Release one strong owner reference. The final owner returns or retires the slot.
        pub fn release(self: *Self) void {
            const inner = self.inner orelse return;
            self.inner = null;

            inner.lock();
            defer inner.unlock();

            const rec = &inner.recordsSlice()[self.index];
            std.debug.assert(rec.state == .shared and rec.generation == self.generation and rec.strong_count > 0);
            rec.strong_count -= 1;
            if (rec.strong_count == 0) {
                inner.releaseActiveSlotLocked(self.index);
            }
        }
    };
}

/// Generation-checked non-owning observer for a `SharedSlot(U)`.
pub fn WeakSlot(comptime U: type) type {
    const Pool = SlotPool(U);
    return struct {
        const Self = @This();

        inner: ?*Pool.InnerLayout,
        index: usize,
        generation: u64,

        /// Attempt to upgrade to a strong `SharedSlot(U)`. Returns `null` if the generation
        /// has advanced, the slot was released/retired, or strong owners are saturated.
        pub fn upgrade(self: Self) ?SharedSlot(U) {
            const inner = self.inner orelse return null;
            inner.lock();
            defer inner.unlock();

            const rec = &inner.recordsSlice()[self.index];
            if (rec.state != .shared or rec.generation != self.generation or rec.strong_count == 0) {
                return null;
            }
            if (rec.strong_count == std.math.maxInt(usize)) {
                return null;
            }
            rec.strong_count += 1;
            return .{
                .inner = inner,
                .index = self.index,
                .generation = self.generation,
            };
        }

        /// Release this weak observer handle. Safe to call more than once.
        pub fn release(self: *Self) void {
            const inner = self.inner orelse return;
            self.inner = null;

            inner.lock();
            defer inner.unlock();

            const rec = &inner.recordsSlice()[self.index];
            std.debug.assert(rec.weak_count > 0);
            rec.weak_count -= 1;
        }
    };
}

test "SlotPool checkout, share, weak upgrade, close, and generation retirement" {
    const Item = struct { id: usize, tag: u32 };
    const InitCtx = struct { base: u32 };
    const initFn = struct {
        fn call(ctx: InitCtx, idx: usize) types.MemoryError!Item {
            return .{ .id = idx, .tag = ctx.base + @as(u32, @intCast(idx)) };
        }
    }.call;

    const spec = comptime SlotPool(Item).storageSpec(2);
    var backing: [spec.size + spec.alignment]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&backing);

    var pool = try SlotPool(Item).prepare(fba.allocator(), 2, InitCtx{ .base = 10 }, initFn);
    defer pool.deinit(fba.allocator(), null);

    var l0 = try pool.tryCheckout();
    var l1 = try pool.tryCheckout();
    try std.testing.expectError(error.NoSlot, pool.tryCheckout());

    const u_busy = pool.usage();
    try std.testing.expectEqual(@as(usize, 2), u_busy.capacity);
    try std.testing.expectEqual(@as(usize, 2), u_busy.active);
    try std.testing.expectEqual(@as(usize, 2), u_busy.high_water_active);
    try std.testing.expectEqual(@as(usize, 3), u_busy.attempts);
    try std.testing.expectEqual(@as(usize, 1), u_busy.refusals);

    l0.valuePtr().tag = 99;
    var shared = l0.share();
    l0.release(); // no-op after share

    var cloned = try shared.tryClone();
    var weak = shared.downgrade();
    try std.testing.expectEqual(@as(u32, 99), cloned.valueConstPtr().tag);

    var upgraded = weak.upgrade().?;
    upgraded.release();
    cloned.release();
    shared.release();

    // After final strong release, weak upgrade must fail due to generation advance.
    try std.testing.expect(weak.upgrade() == null);
    weak.release();

    // Simulate generation exhaustion on l1's slot to verify permanent retirement.
    const inner = SlotPool(Item).layoutPtr(pool.handle);
    inner.recordsSlice()[l1.index].generation = std.math.maxInt(u64);
    l1.generation = std.math.maxInt(u64);
    l1.release();

    const u_retired = pool.usage();
    try std.testing.expectEqual(@as(usize, 1), u_retired.retired);
    try std.testing.expectEqual(@as(usize, 0), u_retired.active);

    pool.close();
    try std.testing.expectError(error.Closed, pool.tryCheckout());
}

test "SlotPool prepareZeroed and rollback on init failure" {
    const FailingCtx = struct { fail_at: usize };
    const failInit = struct {
        fn call(ctx: FailingCtx, idx: usize) types.MemoryError!u64 {
            if (idx == ctx.fail_at) return error.Busy;
            return idx + 1;
        }
    }.call;

    const spec = comptime SlotPool(u64).storageSpec(4);
    var backing: [spec.size + spec.alignment]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&backing);

    try std.testing.expectError(error.Busy, SlotPool(u64).prepare(fba.allocator(), 4, FailingCtx{ .fail_at = 2 }, failInit));

    fba.reset();
    var zero_pool = try SlotPool(u64).prepareZeroed(fba.allocator(), 4);
    defer zero_pool.deinit(fba.allocator(), null);

    var lease = try zero_pool.tryCheckout();
    try std.testing.expectEqual(@as(u64, 0), lease.valueConstPtr().*);
    lease.release();
}
