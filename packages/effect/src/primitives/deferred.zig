//! Domain-tagged single-assignment `Deferred(A, E, domain)` outcome cell.
//!
//! Stores a single terminal `Exit(A, E)` and a fixed-capacity waiter table in
//! one contiguous slab behind a private opaque handle. Zero runtime allocation
//! occurs on `complete`, `tryGet`, or `awaitExit`.

const std = @import("std");
const mem_types = @import("../memory/types.zig");
const io_types = @import("../io/types.zig");
const outcome = @import("../core/outcome.zig");
const cancellation = @import("../core/cancellation.zig");

const WaiterSlot = struct {
    active: bool,
    notified: bool,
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

fn computeLayout(comptime InnerLayoutType: type, max_waiters: usize) mem_types.MemoryError!SlabLayout {
    const slab_align = @max(@alignOf(InnerLayoutType), @alignOf(WaiterSlot));
    const waiters_offset = try checkedAlignForward(@sizeOf(InnerLayoutType), @alignOf(WaiterSlot));
    const waiters_bytes = std.math.mul(usize, max_waiters, @sizeOf(WaiterSlot)) catch return error.ArithmeticOverflow;
    const total_bytes = std.math.add(usize, waiters_offset, waiters_bytes) catch return error.ArithmeticOverflow;

    return .{
        .waiters_offset = waiters_offset,
        .total_bytes = total_bytes,
        .slab_align = slab_align,
    };
}

/// Domain-tagged one-shot outcome cell for `Exit(A, E)` with a fixed waiter table.
pub fn Deferred(
    comptime A: type,
    comptime E: type,
    comptime domain: io_types.IoDomainId,
) type {
    const ExitType = outcome.Exit(A, E);

    return struct {
        const Self = @This();

        /// Compile-time I/O domain tag preventing accidental cross-domain mixing.
        pub const io_domain: io_types.IoDomainId = domain;

        /// Private opaque handle preventing callers from constructing or copying slab storage.
        const Storage = opaque {};

        const InnerLayout = struct {
            io: std.Io,
            mutex: std.Io.Mutex,
            cond: std.Io.Condition,
            result: ?ExitType,
            max_waiters: usize,
            active_waiters: usize,
            waiters_offset: usize,
            total_bytes: usize,
            slab_align: usize,

            fn basePtr(self: *InnerLayout) [*]u8 {
                return @ptrCast(self);
            }

            fn waitersSlice(self: *InnerLayout) []WaiterSlot {
                if (self.max_waiters == 0) return &.{};
                const raw = self.basePtr() + self.waiters_offset;
                const ptr: [*]WaiterSlot = @ptrCast(@alignCast(raw));
                return ptr[0..self.max_waiters];
            }

            fn acquireWaiterSlotLocked(self: *InnerLayout) ?usize {
                const slots = self.waitersSlice();
                for (slots, 0..) |*slot, idx| {
                    if (!slot.active) {
                        slot.* = .{ .active = true, .notified = false };
                        self.active_waiters += 1;
                        return idx;
                    }
                }
                return null;
            }

            fn releaseWaiterSlotLocked(self: *InnerLayout, idx: usize) void {
                const slot = &self.waitersSlice()[idx];
                std.debug.assert(slot.active);
                slot.* = .{ .active = false, .notified = false };
                self.active_waiters -= 1;
            }
        };

        handle: *Storage,

        fn layoutPtr(handle: *Storage) *InnerLayout {
            return @ptrCast(@alignCast(handle));
        }

        fn toHandle(inner: *InnerLayout) *Storage {
            return @ptrCast(inner);
        }

        /// Exact single-allocation specification for a `Deferred` supporting up to
        /// `max_waiters` concurrent `awaitExit` callers.
        pub fn storageSpec(comptime max_waiters: usize) mem_types.AllocationSpec {
            const layout = computeLayout(InnerLayout, max_waiters) catch {
                @compileError("Deferred.storageSpec overflowed usize");
            };
            return .{
                .size = layout.total_bytes,
                .alignment = layout.slab_align,
            };
        }

        /// Allocates and initializes the `Deferred` cell and its fixed listener table.
        pub fn prepare(
            alloc: std.mem.Allocator,
            io: std.Io,
            max_waiters: usize,
        ) mem_types.MemoryError!Self {
            const layout = try computeLayout(InnerLayout, max_waiters);
            const alignment = std.mem.Alignment.fromByteUnits(layout.slab_align);
            const raw = alloc.rawAlloc(layout.total_bytes, alignment, @returnAddress()) orelse
                return error.CollectionReservationFailed;

            const inner: *InnerLayout = @ptrCast(@alignCast(raw));
            inner.* = .{
                .io = io,
                .mutex = .init,
                .cond = .init,
                .result = null,
                .max_waiters = max_waiters,
                .active_waiters = 0,
                .waiters_offset = layout.waiters_offset,
                .total_bytes = layout.total_bytes,
                .slab_align = layout.slab_align,
            };

            for (inner.waitersSlice()) |*slot| {
                slot.* = .{ .active = false, .notified = false };
            }

            return .{ .handle = toHandle(inner) };
        }

        /// Completes the deferred cell with `exit` if not already completed and wakes
        /// all waiting listeners. Returns `true` on first completion; discards `exit`
        /// and returns `false` if already completed.
        pub fn complete(self: Self, exit: ExitType) bool {
            const inner = layoutPtr(self.handle);
            inner.mutex.lockUncancelable(inner.io);

            if (inner.result != null) {
                inner.mutex.unlock(inner.io);
                var duplicate = exit;
                duplicate.deinit();
                return false;
            }

            inner.result = exit;
            for (inner.waitersSlice()) |*slot| {
                if (slot.active) {
                    slot.notified = true;
                }
            }
            inner.cond.broadcast(inner.io);
            inner.mutex.unlock(inner.io);
            return true;
        }

        /// Non-blocking observation of the completed outcome, cloning owned payloads.
        /// Returns `null` if not yet completed.
        pub fn tryGet(self: Self) ?ExitType {
            const inner = layoutPtr(self.handle);
            inner.mutex.lockUncancelable(inner.io);
            defer inner.mutex.unlock(inner.io);

            const res = inner.result orelse return null;
            return res.clone() catch .{
                .die = outcome.Defect.out_of_memory("deferred exit clone failed"),
            };
        }

        /// Blocks on the domain's `std.Io` until completed or `cancel` is requested.
        pub fn awaitExit(
            self: Self,
            cancel: ?*const cancellation.Cancellation,
        ) ExitType {
            if (cancel) |c| {
                if (c.isRequested()) return .interrupted;
            }

            const inner = layoutPtr(self.handle);
            inner.mutex.lockUncancelable(inner.io);
            defer inner.mutex.unlock(inner.io);

            if (inner.result) |res| {
                return res.clone() catch .{
                    .die = outcome.Defect.out_of_memory("deferred exit clone failed"),
                };
            }

            if (cancel) |c| {
                if (c.isRequested()) return .interrupted;
            }

            const slot_idx = inner.acquireWaiterSlotLocked() orelse return .{
                .die = outcome.Defect.out_of_memory("deferred waiter capacity exceeded"),
            };
            defer inner.releaseWaiterSlotLocked(slot_idx);

            while (inner.result == null) {
                if (cancel) |c| {
                    if (c.isRequested()) return .interrupted;
                }
                inner.cond.wait(inner.io, &inner.mutex) catch return .interrupted;
            }

            const res = inner.result.?;
            return res.clone() catch .{
                .die = outcome.Defect.out_of_memory("deferred exit clone failed"),
            };
        }

        /// Releases any stored outcome payload, frees the backing slab, and invalidates `self`.
        /// All waiters must have exited before `deinit`.
        pub fn deinit(self: *Self, alloc: std.mem.Allocator) void {
            const inner = layoutPtr(self.handle);
            inner.mutex.lockUncancelable(inner.io);
            std.debug.assert(inner.active_waiters == 0);
            if (inner.result) |*res| {
                res.deinit();
                inner.result = null;
            }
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

test "Deferred complete, duplicate rejection, tryGet, and cancelled awaitExit" {
    const dom = comptime io_types.IoDomainId.named("deferred_test");
    const Def = Deferred(u64, u32, dom);
    try std.testing.expectEqual(dom, Def.io_domain);

    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const spec = Def.storageSpec(4);
    var backing: [spec.size + spec.alignment]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&backing);

    var def = try Def.prepare(fba.allocator(), io, 4);
    defer def.deinit(fba.allocator());

    try std.testing.expect(def.tryGet() == null);

    var cancel = cancellation.Cancellation.init();
    cancel.request();
    const interrupted = def.awaitExit(&cancel);
    try std.testing.expect(interrupted == .interrupted);

    try std.testing.expect(def.complete(.{ .success = 42 }));
    try std.testing.expect(!def.complete(.{ .fail = 9 }));

    var got = def.tryGet().?;
    defer got.deinit();
    try std.testing.expectEqual(@as(u64, 42), got.success);

    var awaited = def.awaitExit(null);
    defer awaited.deinit();
    try std.testing.expectEqual(@as(u64, 42), awaited.success);
}
