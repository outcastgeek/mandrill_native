//! Role-separated fixed-size frame pools (`FramePool(.work)` vs `FramePool(.cleanup)`).
//!
//! Each `FramePool(role)` exposes a distinct type with a private opaque handle so
//! work and cleanup pools cannot alias at compile time (`RunFrames`) and callers
//! cannot construct or copy slab backing storage by value.

const std = @import("std");
const types = @import("types.zig");
const pool = @import("pool.zig");

pub const SlotPoolUsage = pool.SlotPoolUsage;

const NONE_INDEX: usize = std.math.maxInt(usize);

/// Compile-time role tag separating ordinary work frames from cleanup/finalizer frames.
pub const FrameRole = enum {
    work,
    cleanup,
};

const CellState = enum(u8) {
    free,
    reserved,
    initialized,
    retired,
};

const CellHeader = struct {
    state: CellState,
    generation: u64,
    next_free: usize,
};

const FrameSlabLayout = struct {
    headers_offset: usize,
    payloads_offset: usize,
    slot_stride: usize,
    total_bytes: usize,
    slab_align: usize,
};

const StorageLayout = struct {
    gate: std.atomic.Value(bool),
    capacity: usize,
    active: usize,
    high_water_active: usize,
    retired: usize,
    closed: bool,
    attempts: usize,
    refusals: usize,
    free_head: usize,
    slot_size: usize,
    slot_align: usize,
    slot_stride: usize,
    headers_offset: usize,
    payloads_offset: usize,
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

    fn headersSlice(self: *StorageLayout) []CellHeader {
        if (self.capacity == 0) return &.{};
        const raw = self.basePtr() + self.headers_offset;
        const ptr: [*]CellHeader = @ptrCast(@alignCast(raw));
        return ptr[0..self.capacity];
    }

    fn cellBytesPtr(self: *StorageLayout, index: usize) [*]u8 {
        return self.basePtr() + self.payloads_offset + (index * self.slot_stride);
    }

    fn releaseCellLocked(self: *StorageLayout, index: usize) void {
        const headers = self.headersSlice();
        const hdr = &headers[index];
        self.active -= 1;

        if (hdr.generation == std.math.maxInt(u64)) {
            hdr.state = .retired;
            hdr.next_free = NONE_INDEX;
            self.retired += 1;
        } else {
            hdr.generation += 1;
            hdr.state = .free;
            hdr.next_free = self.free_head;
            self.free_head = index;
        }
    }
};

fn checkedAlignForward(offset: usize, alignment: usize) types.MemoryError!usize {
    if (alignment == 0 or !std.math.isPowerOfTwo(alignment)) return error.InvalidLayout;
    const mask = alignment - 1;
    const bumped = std.math.add(usize, offset, mask) catch return error.ArithmeticOverflow;
    return bumped & ~mask;
}

fn computeFrameLayout(count: usize, cell_size: usize, cell_align: usize) types.MemoryError!FrameSlabLayout {
    if (cell_align == 0 or !std.math.isPowerOfTwo(cell_align)) return error.InvalidLayout;

    const slot_stride = if (cell_size == 0) 0 else try checkedAlignForward(cell_size, cell_align);
    const slab_align = @max(@alignOf(StorageLayout), @max(@alignOf(CellHeader), cell_align));

    const headers_offset = try checkedAlignForward(@sizeOf(StorageLayout), @alignOf(CellHeader));
    const headers_bytes = std.math.mul(usize, count, @sizeOf(CellHeader)) catch return error.ArithmeticOverflow;
    const after_headers = std.math.add(usize, headers_offset, headers_bytes) catch return error.ArithmeticOverflow;

    const payloads_offset = try checkedAlignForward(after_headers, cell_align);
    const payloads_bytes = std.math.mul(usize, count, slot_stride) catch return error.ArithmeticOverflow;
    const total_bytes = std.math.add(usize, payloads_offset, payloads_bytes) catch return error.ArithmeticOverflow;

    return .{
        .headers_offset = headers_offset,
        .payloads_offset = payloads_offset,
        .slot_stride = slot_stride,
        .total_bytes = total_bytes,
        .slab_align = slab_align,
    };
}

/// Typed pinned cell owning an initialized value of type `T` inside a `FramePool`.
pub fn PinnedCell(comptime T: type) type {
    return struct {
        const Self = @This();

        storage: ?*StorageLayout,
        index: usize,
        generation: u64,

        /// Mutable pointer to the pinned value inside the frame slab.
        pub fn getPtr(self: Self) *T {
            const storage = self.storage orelse @panic("PinnedCell used after deinit");
            if (@sizeOf(T) == 0) {
                return @ptrFromInt(@max(@as(usize, 1), @alignOf(T)));
            }
            const raw = storage.cellBytesPtr(self.index);
            return @ptrCast(@alignCast(raw));
        }

        /// Immutable pointer to the pinned value inside the frame slab.
        pub fn getConstPtr(self: Self) *const T {
            return self.getPtr();
        }

        /// Drop the value (if `drop_fn` is provided) and return or retire the frame cell.
        /// Safe to call more than once.
        pub fn deinit(self: *Self, comptime drop_fn: ?*const fn (*T) void) void {
            const storage = self.storage orelse return;
            if (comptime drop_fn != null) {
                const drop = drop_fn.?;
                drop(self.getPtr());
            }
            self.storage = null;

            storage.lock();
            defer storage.unlock();

            const hdr = &storage.headersSlice()[self.index];
            std.debug.assert(hdr.state == .initialized and hdr.generation == self.generation);
            storage.releaseCellLocked(self.index);
        }
    };
}

/// Affine reservation of an uninitialized cell in a `FramePool` that must either be
/// initialized into a `PinnedCell(T)` or abandoned back to the pool.
pub fn FrameReservation(comptime T: type) type {
    return struct {
        const Self = @This();

        storage: ?*StorageLayout,
        index: usize,
        generation: u64,

        /// Emplace `value` into the reserved frame cell and transfer ownership to `PinnedCell(T)`.
        pub fn initialize(self: *Self, value: T) PinnedCell(T) {
            const storage = self.storage orelse @panic("FrameReservation.initialize called after consume");
            self.storage = null;

            if (@sizeOf(T) > 0) {
                const raw = storage.cellBytesPtr(self.index);
                const ptr: *T = @ptrCast(@alignCast(raw));
                ptr.* = value;
            }

            storage.lock();
            defer storage.unlock();

            const hdr = &storage.headersSlice()[self.index];
            std.debug.assert(hdr.state == .reserved and hdr.generation == self.generation);
            hdr.state = .initialized;

            return .{
                .storage = storage,
                .index = self.index,
                .generation = self.generation,
            };
        }

        /// Abandon the reservation without initializing, returning or retiring the cell.
        /// Safe to call more than once.
        pub fn abandon(self: *Self) void {
            const storage = self.storage orelse return;
            self.storage = null;

            storage.lock();
            defer storage.unlock();

            const hdr = &storage.headersSlice()[self.index];
            std.debug.assert(hdr.state == .reserved and hdr.generation == self.generation);
            storage.releaseCellLocked(self.index);
        }
    };
}

/// Fixed-capacity, role-typed frame pool backed by a single contiguous slab allocation.
pub fn FramePool(comptime role: FrameRole) type {
    return struct {
        const Self = @This();

        pub const pool_role: FrameRole = role;

        /// Private opaque handle so callers cannot construct, alias across roles, or copy slab storage.
        const Storage = opaque {};

        handle: *Storage,
        slot_size: usize,
        slot_align: usize,

        fn layoutPtr(handle: *Storage) *StorageLayout {
            return @ptrCast(@alignCast(handle));
        }

        fn toHandle(storage: *StorageLayout) *Storage {
            return @ptrCast(storage);
        }

        /// Exact single-allocation byte size and alignment required for `count` cells.
        pub fn storageSpec(
            comptime count: usize,
            comptime cell_size: usize,
            comptime cell_align: usize,
        ) types.AllocationSpec {
            return comptime blk: {
                const layout = computeFrameLayout(count, cell_size, cell_align) catch {
                    @compileError("FramePool.storageSpec invalid layout or usize overflow");
                };
                break :blk .{
                    .size = layout.total_bytes,
                    .alignment = layout.slab_align,
                };
            };
        }

        /// Prepare a role-typed frame pool in a single contiguous allocation.
        pub fn prepare(
            alloc: std.mem.Allocator,
            count: usize,
            cell_size: usize,
            cell_align: usize,
        ) types.MemoryError!Self {
            const layout = try computeFrameLayout(count, cell_size, cell_align);
            const alignment = std.mem.Alignment.fromByteUnits(layout.slab_align);
            const raw = alloc.rawAlloc(layout.total_bytes, alignment, @returnAddress()) orelse
                return error.CollectionReservationFailed;

            const storage: *StorageLayout = @ptrCast(@alignCast(raw));
            storage.* = .{
                .gate = .init(false),
                .capacity = count,
                .active = 0,
                .high_water_active = 0,
                .retired = 0,
                .closed = false,
                .attempts = 0,
                .refusals = 0,
                .free_head = if (count > 0) 0 else NONE_INDEX,
                .slot_size = cell_size,
                .slot_align = cell_align,
                .slot_stride = layout.slot_stride,
                .headers_offset = layout.headers_offset,
                .payloads_offset = layout.payloads_offset,
                .total_bytes = layout.total_bytes,
                .slab_align = layout.slab_align,
            };

            const headers = storage.headersSlice();
            for (headers, 0..) |*hdr, idx| {
                hdr.* = .{
                    .state = .free,
                    .generation = 1,
                    .next_free = if (idx + 1 < count) idx + 1 else NONE_INDEX,
                };
            }

            return .{
                .handle = toHandle(storage),
                .slot_size = cell_size,
                .slot_align = cell_align,
            };
        }

        /// Reserve a frame cell capable of holding `T`. Rejects incompatible alignment
        /// (`error.InvalidLayout`) or oversized types (`error.ValueTooLarge`).
        pub fn reserve(self: Self, comptime T: type) types.MemoryError!FrameReservation(T) {
            const storage = layoutPtr(self.handle);
            storage.lock();
            defer storage.unlock();

            storage.attempts += 1;

            if (@alignOf(T) > self.slot_align) {
                storage.refusals += 1;
                return error.InvalidLayout;
            }
            if (@sizeOf(T) > self.slot_size) {
                storage.refusals += 1;
                return error.ValueTooLarge;
            }
            if (storage.closed) {
                storage.refusals += 1;
                return error.Closed;
            }

            const index = storage.free_head;
            if (index == NONE_INDEX) {
                storage.refusals += 1;
                return error.NoSlot;
            }

            const hdr = &storage.headersSlice()[index];
            storage.free_head = hdr.next_free;
            hdr.next_free = NONE_INDEX;
            hdr.state = .reserved;

            storage.active += 1;
            if (storage.active > storage.high_water_active) {
                storage.high_water_active = storage.active;
            }

            return .{
                .storage = storage,
                .index = index,
                .generation = hdr.generation,
            };
        }

        /// Close the pool to new reservations while permitting active cells to complete and release.
        pub fn close(self: Self) void {
            const storage = layoutPtr(self.handle);
            storage.lock();
            defer storage.unlock();
            storage.closed = true;
        }

        /// Snapshot pool capacity, active usage, retirements, and admission counters.
        pub fn usage(self: Self) SlotPoolUsage {
            const storage = layoutPtr(self.handle);
            storage.lock();
            defer storage.unlock();
            return .{
                .capacity = storage.capacity,
                .active = storage.active,
                .high_water_active = storage.high_water_active,
                .retired = storage.retired,
                .closed = storage.closed,
                .attempts = storage.attempts,
                .refusals = storage.refusals,
            };
        }

        /// Free the backing slab allocation. All active cells must have been released first.
        pub fn deinit(self: *Self, alloc: std.mem.Allocator) void {
            const storage = layoutPtr(self.handle);
            std.debug.assert(storage.active == 0);
            const total_bytes = storage.total_bytes;
            const alignment = std.mem.Alignment.fromByteUnits(storage.slab_align);
            const raw: [*]u8 = @ptrCast(storage);
            alloc.rawFree(raw[0..total_bytes], alignment, @returnAddress());
            self.handle = undefined;
        }
    };
}

/// Pair of distinct work and cleanup frame pools. Compile-time role tags make
/// aliasing work and cleanup pools impossible to compile.
pub const RunFrames = struct {
    work: FramePool(.work),
    cleanup: FramePool(.cleanup),
};

test "FramePool reserve, initialize, abandon, size/align checks, and RunFrames role separation" {
    const SmallFrame = struct { a: u64, b: u32 };
    const OversizedFrame = struct { bytes: [128]u8 };
    const OverAlignedFrame = struct { x: u64 align(64) };

    const work_spec = comptime FramePool(.work).storageSpec(2, @sizeOf(SmallFrame), @alignOf(SmallFrame));
    const cleanup_spec = comptime FramePool(.cleanup).storageSpec(1, @sizeOf(SmallFrame), @alignOf(SmallFrame));

    var backing: [work_spec.size + work_spec.alignment + cleanup_spec.size + cleanup_spec.alignment]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&backing);

    var frames = RunFrames{
        .work = try FramePool(.work).prepare(fba.allocator(), 2, @sizeOf(SmallFrame), @alignOf(SmallFrame)),
        .cleanup = try FramePool(.cleanup).prepare(fba.allocator(), 1, @sizeOf(SmallFrame), @alignOf(SmallFrame)),
    };
    defer frames.cleanup.deinit(fba.allocator());
    defer frames.work.deinit(fba.allocator());

    try std.testing.expectEqual(FrameRole.work, @TypeOf(frames.work).pool_role);
    try std.testing.expectEqual(FrameRole.cleanup, @TypeOf(frames.cleanup).pool_role);
    try std.testing.expect(@TypeOf(frames.work) != @TypeOf(frames.cleanup));

    try std.testing.expectError(error.ValueTooLarge, frames.work.reserve(OversizedFrame));
    try std.testing.expectError(error.InvalidLayout, frames.work.reserve(OverAlignedFrame));

    var r0 = try frames.work.reserve(SmallFrame);
    var r1 = try frames.work.reserve(SmallFrame);
    try std.testing.expectError(error.NoSlot, frames.work.reserve(SmallFrame));

    r1.abandon();
    try std.testing.expectEqual(@as(usize, 1), frames.work.usage().active);

    var cell = r0.initialize(.{ .a = 42, .b = 7 });
    try std.testing.expectEqual(@as(u64, 42), cell.getConstPtr().a);
    cell.getPtr().b = 9;
    try std.testing.expectEqual(@as(u32, 9), cell.getConstPtr().b);

    const DropTracker = struct {
        var dropped: usize = 0;
        fn drop(val: *SmallFrame) void {
            if (val.a == 42) dropped += 1;
        }
    };
    DropTracker.dropped = 0;
    cell.deinit(DropTracker.drop);
    try std.testing.expectEqual(@as(usize, 1), DropTracker.dropped);

    frames.work.close();
    try std.testing.expectError(error.Closed, frames.work.reserve(SmallFrame));
}
