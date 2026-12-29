//! Deterministic virtual clock backed by a single pre-allocated waiter slab.
//!
//! Zero heap allocation occurs during `sleep`, `advance`, or cancellation.
//! Waiter slots are generation-guarded so a late cancellation callback can
//! never wake a recycled slot.

const std = @import("std");
const mem_types = @import("../memory/types.zig");
const cancellation = @import("../core/cancellation.zig");
const outcomes = @import("../core/outcome.zig");
const clock_mod = @import("clock.zig");
const deadline = @import("deadline.zig");

const NONE_INDEX: usize = std.math.maxInt(usize);

/// Errors returned by `ManualClock` preparation, advancing, and sleeping.
pub const Error = error{
    InvalidCapacity,
    NegativeDuration,
    Overflow,
    Exhausted,
    Closed,
    Canceled,
};

const Waiter = struct {
    wake_at: i128,
    generation: u64,
    active: bool,
    woken: bool,
    canceled: bool,
    retired: bool,
    event: std.Io.Event,
    next_free: usize,
    cancel_ctx: CancelContext,
};

const CancelContext = struct {
    inner: ?*anyopaque,
    index: usize,
    generation: u64,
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

fn computeSlabLayout(comptime InnerLayoutType: type, max_sleepers: usize) mem_types.MemoryError!SlabLayout {
    const slab_align = @max(@alignOf(InnerLayoutType), @alignOf(Waiter));
    const waiters_offset = try checkedAlignForward(@sizeOf(InnerLayoutType), @alignOf(Waiter));
    const waiters_bytes = std.math.mul(usize, max_sleepers, @sizeOf(Waiter)) catch return error.ArithmeticOverflow;
    const total_bytes = std.math.add(usize, waiters_offset, waiters_bytes) catch return error.ArithmeticOverflow;
    return .{
        .waiters_offset = waiters_offset,
        .total_bytes = total_bytes,
        .slab_align = slab_align,
    };
}

/// Deterministic virtual clock with a fixed-capacity waiter table behind a
/// private opaque handle so callers cannot copy slab storage by value.
pub const ManualClock = struct {
    const Inner = opaque {};

    const InnerLayout = struct {
        alloc_owner: std.mem.Allocator,
        io: std.Io,
        mutex: std.Io.Mutex,
        current_ns: i128,
        capacity: usize,
        active_count: usize,
        free_head: usize,
        closed: bool,
        waiters_offset: usize,
        total_bytes: usize,
        slab_align: usize,

        fn basePtr(self: *InnerLayout) [*]u8 {
            return @ptrCast(self);
        }

        fn waitersSlice(self: *InnerLayout) []Waiter {
            if (self.capacity == 0) return &.{};
            const raw = self.basePtr() + self.waiters_offset;
            const ptr: [*]Waiter = @ptrCast(@alignCast(raw));
            return ptr[0..self.capacity];
        }

        fn releaseSlotLocked(self: *InnerLayout, idx: usize) void {
            const waiter = &self.waitersSlice()[idx];
            std.debug.assert(waiter.active);
            waiter.active = false;
            waiter.woken = false;
            waiter.canceled = false;
            self.active_count -= 1;

            if (waiter.generation == std.math.maxInt(u64)) {
                waiter.retired = true;
                waiter.next_free = NONE_INDEX;
            } else {
                waiter.generation += 1;
                waiter.next_free = self.free_head;
                self.free_head = idx;
            }
        }
    };

    fn onCancel(raw: *anyopaque) void {
        const ctx: *CancelContext = @ptrCast(@alignCast(raw));
        const inner_raw = ctx.inner orelse return;
        const inner: *InnerLayout = @ptrCast(@alignCast(inner_raw));
        inner.mutex.lockUncancelable(inner.io);
        defer inner.mutex.unlock(inner.io);

        const waiter = &inner.waitersSlice()[ctx.index];
        if (!waiter.active or waiter.generation != ctx.generation) return;
        waiter.canceled = true;
        waiter.event.set(inner.io);
    }

    handle: *Inner,

    fn layoutPtr(self: ManualClock) *InnerLayout {
        return @ptrCast(@alignCast(self.handle));
    }

    fn toHandle(inner: *InnerLayout) *Inner {
        return @ptrCast(inner);
    }

    const clock_vtable: clock_mod.Clock.VTable = .{
        .now = clockNowImpl,
        .sleep = clockSleepImpl,
    };

    const wall_vtable: deadline.WallClock.VTable = .{
        .now = wallNowImpl,
    };

    /// Exact single-allocation slab requirement for `max_sleepers` concurrent waiters.
    pub fn storageSpec(max_sleepers: usize) mem_types.MemoryError!mem_types.AllocationSpec {
        const layout = try computeSlabLayout(InnerLayout, max_sleepers);
        return .{
            .size = layout.total_bytes,
            .alignment = layout.slab_align,
            .count = 1,
        };
    }

    /// Allocate and initialize a `ManualClock` with a fixed waiter table of
    /// `max_sleepers` slots inside `alloc`.
    pub fn prepare(
        alloc: std.mem.Allocator,
        io: std.Io,
        max_sleepers: usize,
    ) (mem_types.MemoryError || Error)!ManualClock {
        if (max_sleepers == 0) return error.InvalidCapacity;
        const layout = try computeSlabLayout(InnerLayout, max_sleepers);
        const alignment = std.mem.Alignment.fromByteUnits(layout.slab_align);
        const raw = alloc.rawAlloc(layout.total_bytes, alignment, @returnAddress()) orelse
            return error.CollectionReservationFailed;

        const inner: *InnerLayout = @ptrCast(@alignCast(raw));
        inner.* = .{
            .alloc_owner = alloc,
            .io = io,
            .mutex = .init,
            .current_ns = 0,
            .capacity = max_sleepers,
            .active_count = 0,
            .free_head = 0,
            .closed = false,
            .waiters_offset = layout.waiters_offset,
            .total_bytes = layout.total_bytes,
            .slab_align = layout.slab_align,
        };

        for (inner.waitersSlice(), 0..) |*waiter, idx| {
            waiter.* = .{
                .wake_at = 0,
                .generation = 1,
                .active = false,
                .woken = false,
                .canceled = false,
                .retired = false,
                .event = .unset,
                .next_free = if (idx + 1 < max_sleepers) idx + 1 else NONE_INDEX,
                .cancel_ctx = .{
                    .inner = null,
                    .index = idx,
                    .generation = 1,
                },
            };
        }

        return .{ .handle = toHandle(inner) };
    }

    /// Read the current virtual monotonic timestamp.
    pub fn now(self: ManualClock) std.Io.Timestamp {
        const inner = self.layoutPtr();
        inner.mutex.lockUncancelable(inner.io);
        defer inner.mutex.unlock(inner.io);
        const ns = std.math.cast(i96, inner.current_ns) orelse
            if (inner.current_ns < 0) std.math.minInt(i96) else std.math.maxInt(i96);
        return .{ .nanoseconds = ns };
    }

    /// Read the current virtual time as signed `i128` nanoseconds.
    pub fn nowNanoseconds(self: ManualClock) i128 {
        const inner = self.layoutPtr();
        inner.mutex.lockUncancelable(inner.io);
        defer inner.mutex.unlock(inner.io);
        return inner.current_ns;
    }

    /// Advance the virtual clock by `delta` and wake every waiter whose deadline
    /// has arrived (`wake_at <= current_ns`). Zero allocations occur.
    pub fn advance(self: ManualClock, delta: std.Io.Duration) Error!void {
        if (delta.nanoseconds < 0) return error.NegativeDuration;
        const inner = self.layoutPtr();
        inner.mutex.lockUncancelable(inner.io);
        defer inner.mutex.unlock(inner.io);

        inner.current_ns = std.math.add(i128, inner.current_ns, @as(i128, delta.nanoseconds)) catch
            return error.Overflow;

        for (inner.waitersSlice()) |*waiter| {
            if (waiter.active and !waiter.woken and waiter.wake_at <= inner.current_ns) {
                waiter.woken = true;
                waiter.event.set(inner.io);
            }
        }
    }

    /// Suspend the calling task until the virtual clock advances by `duration`,
    /// the clock closes, or `token` requests cancellation.
    /// Zero per-sleep heap allocation occurs.
    pub fn sleep(
        self: ManualClock,
        duration: std.Io.Duration,
        token: ?*const cancellation.Cancellation,
    ) Error!void {
        if (duration.nanoseconds < 0) return error.NegativeDuration;
        if (token) |tok| {
            if (tok.isRequested()) return error.Canceled;
        }
        if (duration.nanoseconds == 0) return;

        const inner = self.layoutPtr();
        inner.mutex.lockUncancelable(inner.io);

        if (inner.closed) {
            inner.mutex.unlock(inner.io);
            return error.Closed;
        }

        const wake_at = std.math.add(i128, inner.current_ns, @as(i128, duration.nanoseconds)) catch {
            inner.mutex.unlock(inner.io);
            return error.Overflow;
        };

        const idx = inner.free_head;
        if (idx == NONE_INDEX) {
            inner.mutex.unlock(inner.io);
            return error.Exhausted;
        }

        const waiter = &inner.waitersSlice()[idx];
        inner.free_head = waiter.next_free;
        waiter.next_free = NONE_INDEX;
        waiter.wake_at = wake_at;
        waiter.active = true;
        waiter.woken = false;
        waiter.canceled = false;
        waiter.event = .unset;
        const generation = waiter.generation;
        waiter.cancel_ctx = .{
            .inner = @ptrCast(inner),
            .index = idx,
            .generation = generation,
        };
        inner.active_count += 1;
        inner.mutex.unlock(inner.io);

        var reg: cancellation.Cancellation.Registration = .{};
        if (token) |tok| {
            @constCast(tok).register(&reg, @ptrCast(&waiter.cancel_ctx), onCancel);
        }

        waiter.event.waitUncancelable(inner.io);

        if (token != null) {
            reg.unregister();
        }

        inner.mutex.lockUncancelable(inner.io);
        const was_canceled = waiter.canceled;
        const was_closed = inner.closed and !waiter.woken;
        inner.releaseSlotLocked(idx);
        inner.mutex.unlock(inner.io);

        if (was_canceled) return error.Canceled;
        if (was_closed) return error.Closed;
    }

    /// Expose the number of currently parked sleepers.
    pub fn pendingSleepers(self: ManualClock) usize {
        const inner = self.layoutPtr();
        inner.mutex.lockUncancelable(inner.io);
        defer inner.mutex.unlock(inner.io);
        return inner.active_count;
    }

    /// Close the clock to new sleepers and wake all parked waiters so they exit cleanly.
    pub fn close(self: ManualClock) void {
        const inner = self.layoutPtr();
        inner.mutex.lockUncancelable(inner.io);
        defer inner.mutex.unlock(inner.io);
        inner.closed = true;
        for (inner.waitersSlice()) |*waiter| {
            if (waiter.active) {
                waiter.event.set(inner.io);
            }
        }
    }

    /// Expose this `ManualClock` as a `clock.Clock` capability.
    /// Caller keeps the `ManualClock` alive while the capability is used.
    pub fn clock(self: *const ManualClock) clock_mod.Clock {
        return clock_mod.Clock.fromProvider(@ptrCast(self.handle), &clock_vtable);
    }

    /// Expose this `ManualClock` as a `deadline.WallClock` capability.
    /// Caller keeps the `ManualClock` alive while the capability is used.
    pub fn wallClock(self: *const ManualClock) deadline.WallClock {
        return deadline.WallClock.fromProvider(@ptrCast(self.handle), &wall_vtable);
    }

    /// Free the waiter slab. All active sleepers must have woken and exited first.
    pub fn deinit(self: *ManualClock) void {
        const inner = self.layoutPtr();
        std.debug.assert(inner.active_count == 0);
        const alloc = inner.alloc_owner;
        const total_bytes = inner.total_bytes;
        const alignment = std.mem.Alignment.fromByteUnits(inner.slab_align);
        const raw: [*]u8 = @ptrCast(inner);
        alloc.rawFree(raw[0..total_bytes], alignment, @returnAddress());
        self.handle = undefined;
    }

    fn clockNowImpl(raw: ?*anyopaque) std.Io.Timestamp {
        const inner: *InnerLayout = @ptrCast(@alignCast(raw.?));
        const mc: ManualClock = .{ .handle = toHandle(inner) };
        return mc.now();
    }

    fn clockSleepImpl(
        raw: ?*anyopaque,
        delay: std.Io.Duration,
        token: ?*const cancellation.Cancellation,
    ) outcomes.Result(void, clock_mod.ClockError) {
        const inner: *InnerLayout = @ptrCast(@alignCast(raw.?));
        const mc: ManualClock = .{ .handle = toHandle(inner) };
        mc.sleep(delay, token) catch |err| {
            return .{
                .err = switch (err) {
                    error.Canceled => error.Canceled,
                    error.NegativeDuration => error.NegativeDuration,
                    error.Overflow => error.Overflow,
                    error.Closed => error.Closed,
                    error.Exhausted => error.Exhausted,
                    error.InvalidCapacity => error.Exhausted,
                },
            };
        };
        return .{ .ok = {} };
    }

    fn wallNowImpl(raw: ?*anyopaque) deadline.WallInstant {
        const inner: *InnerLayout = @ptrCast(@alignCast(raw.?));
        const mc: ManualClock = .{ .handle = toHandle(inner) };
        return .{ .unix_nanoseconds = mc.nowNanoseconds() };
    }
};
