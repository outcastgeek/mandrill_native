//! Fixed-buffer per-run scratch arena pool with non-resettable user views.
//!
//! Each arena is backed by a fixed byte slice inside a single contiguous slab
//! managed by `std.heap.FixedBufferAllocator` (zero chaining, zero growth, O(1)
//! reset). User code only receives `ScratchView`, which exposes `allocator()`
//! and intentionally omits `reset()` and `release()`. Only `InternalAccess`
//! (intended for `core/` and `runtime/`) can check out an `InternalLease` and
//! call `resetAfterDrain()` once all run work has drained.

const std = @import("std");
const types = @import("types.zig");
const storage = @import("storage.zig");
const pool = @import("pool.zig");

const NONE_INDEX: usize = std.math.maxInt(usize);

const ArenaSlot = struct {
    fba: std.heap.FixedBufferAllocator,
    next_free: usize,
    in_use: bool,
};

const ArenaSlabLayout = struct {
    slots_offset: usize,
    buffers_offset: usize,
    scratch_stride: usize,
    total_bytes: usize,
    slab_align: usize,
};

const StorageLayout = struct {
    gate: std.atomic.Value(bool),
    capacity: usize,
    active: usize,
    high_water_active: usize,
    closed: bool,
    attempts: usize,
    refusals: usize,
    free_head: usize,
    scratch_bytes: usize,
    scratch_stride: usize,
    slots_offset: usize,
    buffers_offset: usize,
    total_bytes: usize,
    slab_align: usize,

    fn lock(self: *StorageLayout) void {
        while (self.gate.cmpxchgWeak(false, true, .acquire, .monotonic) != null) {
            std.atomic.spinLoopHint();
        }
    }

    fn unlock(self: *StorageLayout) void {
        self.gate.store(false, .release);
    }

    fn basePtr(self: *StorageLayout) [*]u8 {
        return @ptrCast(self);
    }

    fn slotsSlice(self: *StorageLayout) []ArenaSlot {
        if (self.capacity == 0) return &.{};
        const raw = self.basePtr() + self.slots_offset;
        const ptr: [*]ArenaSlot = @ptrCast(@alignCast(raw));
        return ptr[0..self.capacity];
    }

    fn bufferSliceAt(self: *StorageLayout, index: usize) []u8 {
        if (self.scratch_bytes == 0) return &.{};
        const raw = self.basePtr() + self.buffers_offset + (index * self.scratch_stride);
        return raw[0..self.scratch_bytes];
    }
};

fn checkedAlignForward(offset: usize, alignment: usize) types.MemoryError!usize {
    if (alignment == 0 or !std.math.isPowerOfTwo(alignment)) return error.InvalidLayout;
    const mask = alignment - 1;
    const bumped = std.math.add(usize, offset, mask) catch return error.ArithmeticOverflow;
    return bumped & ~mask;
}

fn computeArenaLayout(count: usize, scratch_bytes: usize) types.MemoryError!ArenaSlabLayout {
    const buf_align: usize = storage.BLOCK_ALIGN;
    const scratch_stride = if (scratch_bytes == 0) 0 else try checkedAlignForward(scratch_bytes, buf_align);
    const slab_align = @max(@alignOf(StorageLayout), @max(@alignOf(ArenaSlot), buf_align));

    const slots_offset = try checkedAlignForward(@sizeOf(StorageLayout), @alignOf(ArenaSlot));
    const slots_bytes = std.math.mul(usize, count, @sizeOf(ArenaSlot)) catch return error.ArithmeticOverflow;
    const after_slots = std.math.add(usize, slots_offset, slots_bytes) catch return error.ArithmeticOverflow;

    const buffers_offset = try checkedAlignForward(after_slots, buf_align);
    const buffers_bytes = std.math.mul(usize, count, scratch_stride) catch return error.ArithmeticOverflow;
    const total_bytes = std.math.add(usize, buffers_offset, buffers_bytes) catch return error.ArithmeticOverflow;

    return .{
        .slots_offset = slots_offset,
        .buffers_offset = buffers_offset,
        .scratch_stride = scratch_stride,
        .total_bytes = total_bytes,
        .slab_align = slab_align,
    };
}

/// Non-resettable scratch allocator view exposed to user effects during a run.
/// Intentionally exposes NO `reset()` or `release()` method.
pub const ScratchView = struct {
    fba: *std.heap.FixedBufferAllocator,

    /// Return the fixed-buffer `std.mem.Allocator` for run-scoped scratch allocations.
    pub fn allocator(self: ScratchView) std.mem.Allocator {
        return self.fba.allocator();
    }
};

/// Fixed-capacity pool of fixed-buffer scratch arenas behind a private opaque handle.
pub const RunArenaPool = struct {
    /// Private opaque handle so callers cannot construct or copy backing storage by value.
    const Storage = opaque {};

    handle: *Storage,

    fn layoutPtr(handle: *Storage) *StorageLayout {
        return @ptrCast(@alignCast(handle));
    }

    fn toHandle(layout: *StorageLayout) *Storage {
        return @ptrCast(layout);
    }

    /// Exact single-allocation byte size and alignment required for `count` scratch arenas.
    pub fn storageSpec(comptime count: usize, comptime scratch_bytes: usize) types.AllocationSpec {
        return comptime blk: {
            const layout = computeArenaLayout(count, scratch_bytes) catch {
                @compileError("RunArenaPool.storageSpec overflowed usize");
            };
            break :blk .{
                .size = layout.total_bytes,
                .alignment = layout.slab_align,
            };
        };
    }

    /// Prepare `count` fixed-buffer scratch arenas of `scratch_bytes` each in a single allocation.
    pub fn prepare(
        alloc: std.mem.Allocator,
        count: usize,
        scratch_bytes: usize,
    ) types.MemoryError!RunArenaPool {
        const layout = try computeArenaLayout(count, scratch_bytes);
        const alignment = std.mem.Alignment.fromByteUnits(layout.slab_align);
        const raw = alloc.rawAlloc(layout.total_bytes, alignment, @returnAddress()) orelse
            return error.CollectionReservationFailed;

        const ctrl: *StorageLayout = @ptrCast(@alignCast(raw));
        ctrl.* = .{
            .gate = .init(false),
            .capacity = count,
            .active = 0,
            .high_water_active = 0,
            .closed = false,
            .attempts = 0,
            .refusals = 0,
            .free_head = if (count > 0) 0 else NONE_INDEX,
            .scratch_bytes = scratch_bytes,
            .scratch_stride = layout.scratch_stride,
            .slots_offset = layout.slots_offset,
            .buffers_offset = layout.buffers_offset,
            .total_bytes = layout.total_bytes,
            .slab_align = layout.slab_align,
        };

        const slots = ctrl.slotsSlice();
        for (slots, 0..) |*slot, idx| {
            slot.* = .{
                .fba = std.heap.FixedBufferAllocator.init(ctrl.bufferSliceAt(idx)),
                .next_free = if (idx + 1 < count) idx + 1 else NONE_INDEX,
                .in_use = false,
            };
        }

        return .{ .handle = toHandle(ctrl) };
    }

    /// Close the pool to new checkouts while permitting active arenas to drain and reset.
    pub fn close(self: RunArenaPool) void {
        const ctrl = layoutPtr(self.handle);
        ctrl.lock();
        defer ctrl.unlock();
        ctrl.closed = true;
    }

    /// Snapshot pool capacity, active usage, and admission counters.
    pub fn usage(self: RunArenaPool) pool.SlotPoolUsage {
        const ctrl = layoutPtr(self.handle);
        ctrl.lock();
        defer ctrl.unlock();
        return .{
            .capacity = ctrl.capacity,
            .active = ctrl.active,
            .high_water_active = ctrl.high_water_active,
            .retired = 0,
            .closed = ctrl.closed,
            .attempts = ctrl.attempts,
            .refusals = ctrl.refusals,
        };
    }

    /// Free the backing slab allocation. All active arenas must have been drained and reset first.
    pub fn deinit(self: *RunArenaPool, alloc: std.mem.Allocator) void {
        const ctrl = layoutPtr(self.handle);
        std.debug.assert(ctrl.active == 0);
        const total_bytes = ctrl.total_bytes;
        const alignment = std.mem.Alignment.fromByteUnits(ctrl.slab_align);
        const raw: [*]u8 = @ptrCast(ctrl);
        alloc.rawFree(raw[0..total_bytes], alignment, @returnAddress());
        self.handle = undefined;
    }
};

/// Runtime-internal access surface for `core/` and `runtime/` to check out
/// scratch arenas and reset them in O(1) strictly after run drain completes.
pub const InternalAccess = struct {
    /// Exclusive runtime lease owning one checked-out fixed-buffer arena.
    pub const InternalLease = struct {
        ctrl: ?*StorageLayout,
        index: usize,

        /// Borrow a non-resettable `ScratchView` for passing to user effect code.
        pub fn view(self: InternalLease) ScratchView {
            const ctrl = self.ctrl orelse @panic("InternalLease.view called after resetAfterDrain");
            return .{ .fba = &ctrl.slotsSlice()[self.index].fba };
        }

        /// Deterministically reset the fixed buffer in O(1) and return the arena to the pool.
        /// Safe to call more than once.
        pub fn resetAfterDrain(self: *InternalLease) void {
            const ctrl = self.ctrl orelse return;
            self.ctrl = null;

            const slot = &ctrl.slotsSlice()[self.index];
            slot.fba.reset();

            ctrl.lock();
            defer ctrl.unlock();

            std.debug.assert(slot.in_use);
            slot.in_use = false;
            slot.next_free = ctrl.free_head;
            ctrl.free_head = self.index;
            ctrl.active -= 1;
        }
    };

    /// Check out an exclusive fixed-buffer arena for a single run.
    pub fn checkout(arena_pool: RunArenaPool) types.MemoryError!InternalLease {
        const ctrl = RunArenaPool.layoutPtr(arena_pool.handle);
        ctrl.lock();
        defer ctrl.unlock();

        ctrl.attempts += 1;

        if (ctrl.closed) {
            ctrl.refusals += 1;
            return error.Closed;
        }

        const index = ctrl.free_head;
        if (index == NONE_INDEX) {
            ctrl.refusals += 1;
            return error.NoSlot;
        }

        const slot = &ctrl.slotsSlice()[index];
        ctrl.free_head = slot.next_free;
        slot.next_free = NONE_INDEX;
        slot.in_use = true;
        slot.fba.reset();

        ctrl.active += 1;
        if (ctrl.active > ctrl.high_water_active) {
            ctrl.high_water_active = ctrl.active;
        }

        return .{
            .ctrl = ctrl,
            .index = index,
        };
    }
};

test "RunArenaPool checkout, ScratchView allocation cap, O(1) resetAfterDrain, and close" {
    const spec = comptime RunArenaPool.storageSpec(2, 256);
    var backing: [spec.size + spec.alignment]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&backing);

    var arena_pool = try RunArenaPool.prepare(fba.allocator(), 2, 256);
    defer arena_pool.deinit(fba.allocator());

    // ScratchView intentionally omits reset() and release().
    comptime {
        if (@hasDecl(ScratchView, "reset")) @compileError("ScratchView must not expose reset");
        if (@hasDecl(ScratchView, "release")) @compileError("ScratchView must not expose release");
    }

    var lease0 = try InternalAccess.checkout(arena_pool);
    var lease1 = try InternalAccess.checkout(arena_pool);
    try std.testing.expectError(error.NoSlot, InternalAccess.checkout(arena_pool));

    const view0 = lease0.view();
    const buf = try view0.allocator().alloc(u8, 128);
    @memset(buf, 0xAB);
    try std.testing.expectError(error.OutOfMemory, view0.allocator().alloc(u8, 200));

    lease0.resetAfterDrain();
    lease0.resetAfterDrain(); // idempotent

    // Re-checkout gets a freshly reset arena capable of allocating 200 bytes.
    var lease2 = try InternalAccess.checkout(arena_pool);
    const buf2 = try lease2.view().allocator().alloc(u8, 200);
    @memset(buf2, 0xCD);

    lease2.resetAfterDrain();
    lease1.resetAfterDrain();

    arena_pool.close();
    try std.testing.expectError(error.Closed, InternalAccess.checkout(arena_pool));
}
