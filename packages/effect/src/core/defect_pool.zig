//! Fixed-capacity diagnostic defect pool backed by `SlotPool` and a contiguous
//! byte slab for bounded messages with zero heap allocation at capture time.

const std = @import("std");
const mem_types = @import("../memory/types.zig");
const pool = @import("../memory/pool.zig");
const outcome = @import("outcome.zig");

const DefectSlot = struct {
    ptr: [*]u8,
    capacity: usize,
    len: usize,
    truncated: bool,

    fn slice(self: DefectSlot) []const u8 {
        if (self.len == 0) return &.{};
        return self.ptr[0..self.len];
    }

    fn reset(self: *DefectSlot) void {
        self.len = 0;
        self.truncated = false;
    }
};

const BackingPool = pool.SlotPool(DefectSlot);

const InnerLayout = struct {
    slot_pool: BackingPool,
    slab_offset: usize,
    total_bytes: usize,
    slab_align: usize,
    msg_bytes: usize,
    capacity: usize,

    fn basePtr(self: *InnerLayout) [*]u8 {
        return @ptrCast(self);
    }

    fn msgPtrAt(self: *InnerLayout, index: usize) [*]u8 {
        if (self.msg_bytes == 0) {
            return @ptrFromInt(1);
        }
        return self.basePtr() + self.slab_offset + (index * self.msg_bytes);
    }
};

const ControlSlabLayout = struct {
    slab_offset: usize,
    total_bytes: usize,
    slab_align: usize,
};

fn computeControlSlabLayout(count: usize, msg_bytes: usize) mem_types.MemoryError!ControlSlabLayout {
    const slab_align = @alignOf(InnerLayout);
    const slab_offset = @sizeOf(InnerLayout);
    const message_slab_bytes = std.math.mul(usize, count, msg_bytes) catch return error.ArithmeticOverflow;
    const total_bytes = std.math.add(usize, slab_offset, message_slab_bytes) catch return error.ArithmeticOverflow;
    return .{
        .slab_offset = slab_offset,
        .total_bytes = total_bytes,
        .slab_align = slab_align,
    };
}

/// Exclusive lease owning a bounded defect diagnostic message slot.
pub const DefectLease = struct {
    pub const effect_output_owner_witness = true;
    pub const effect_owned_payload = true;

    inner: BackingPool.Lease,

    /// Borrow the captured diagnostic message slice while this lease is live.
    pub fn message(self: DefectLease) []const u8 {
        return self.inner.valueConstPtr().slice();
    }

    /// Report whether the captured message exceeded the slot's `msg_bytes` bound.
    pub fn isTruncated(self: DefectLease) bool {
        return self.inner.valueConstPtr().truncated;
    }

    /// Build a `Defect` value pointing into this lease's bounded message buffer.
    pub fn asDefect(self: DefectLease, kind: outcome.Defect.Kind) outcome.Defect {
        return outcome.Defect.init(kind, self.message());
    }

    /// Clear the slot and return it to the `DefectPool`. Safe to call more than once.
    pub fn release(self: *DefectLease) void {
        if (self.inner.inner == null) return;
        self.inner.valuePtr().reset();
        self.inner.release();
    }

    /// Alias for `release` for uniform `outcome.discardPayload` integration.
    pub fn deinit(self: *DefectLease) void {
        self.release();
    }
};

/// Fixed-capacity defect message pool behind a private opaque handle.
pub const DefectPool = struct {
    const Inner = opaque {};

    handle: *Inner,

    fn layoutPtr(handle: *Inner) *InnerLayout {
        return @ptrCast(@alignCast(handle));
    }

    fn toHandle(layout: *InnerLayout) *Inner {
        return @ptrCast(layout);
    }

    /// Exact allocation specifications required for `count` defect slots of
    /// `msg_bytes` bytes each: `[0]` is the control header + contiguous message
    /// byte slab, `[1]` is the backing `SlotPool`.
    pub fn storageSpec(comptime count: usize, comptime msg_bytes: usize) [2]mem_types.AllocationSpec {
        const ctrl = computeControlSlabLayout(count, msg_bytes) catch {
            @compileError("DefectPool.storageSpec overflowed usize");
        };
        return .{
            .{
                .size = ctrl.total_bytes,
                .alignment = ctrl.slab_align,
            },
            BackingPool.storageSpec(count),
        };
    }

    /// Prepare a fixed-capacity defect pool with `count` slots and `msg_bytes`
    /// per message in pre-allocated storage. Zero heap allocation occurs at capture time.
    pub fn prepare(
        alloc: std.mem.Allocator,
        count: usize,
        msg_bytes: usize,
    ) mem_types.MemoryError!DefectPool {
        const ctrl_layout = try computeControlSlabLayout(count, msg_bytes);
        const alignment = std.mem.Alignment.fromByteUnits(ctrl_layout.slab_align);
        const raw = alloc.rawAlloc(ctrl_layout.total_bytes, alignment, @returnAddress()) orelse
            return error.CollectionReservationFailed;
        const slab = raw[0..ctrl_layout.total_bytes];
        errdefer alloc.rawFree(slab, alignment, @returnAddress());

        const ctrl: *InnerLayout = @ptrCast(@alignCast(raw));
        ctrl.* = .{
            .slot_pool = undefined,
            .slab_offset = ctrl_layout.slab_offset,
            .total_bytes = ctrl_layout.total_bytes,
            .slab_align = ctrl_layout.slab_align,
            .msg_bytes = msg_bytes,
            .capacity = count,
        };

        const InitCtx = struct {
            layout: *InnerLayout,
            msg_bytes: usize,
        };
        const initFn = struct {
            fn call(ctx: InitCtx, idx: usize) mem_types.MemoryError!DefectSlot {
                return .{
                    .ptr = ctx.layout.msgPtrAt(idx),
                    .capacity = ctx.msg_bytes,
                    .len = 0,
                    .truncated = false,
                };
            }
        }.call;

        ctrl.slot_pool = try BackingPool.prepare(
            alloc,
            count,
            InitCtx{ .layout = ctrl, .msg_bytes = msg_bytes },
            initFn,
        );

        return .{ .handle = toHandle(ctrl) };
    }

    /// Capture a diagnostic message into a pre-allocated slot without allocating.
    /// Returns `null` if the pool is closed or all slots are currently leased.
    pub fn capture(self: DefectPool, msg: []const u8) ?DefectLease {
        const ctrl = layoutPtr(self.handle);
        const lease = ctrl.slot_pool.tryCheckout() catch return null;
        const slot = lease.valuePtr();
        const copy_len = @min(msg.len, slot.capacity);
        if (copy_len > 0) {
            @memcpy(slot.ptr[0..copy_len], msg[0..copy_len]);
        }
        slot.len = copy_len;
        slot.truncated = msg.len > slot.capacity;
        return .{ .inner = lease };
    }

    /// Close the pool to new captures while permitting active leases to release cleanly.
    pub fn close(self: DefectPool) void {
        layoutPtr(self.handle).slot_pool.close();
    }

    /// Snapshot pool capacity, utilization, and admission counters.
    pub fn usage(self: DefectPool) pool.SlotPoolUsage {
        return layoutPtr(self.handle).slot_pool.usage();
    }

    /// Tear down the backing slot pool and free the contiguous message slab.
    /// All active `DefectLease` handles must have been released first.
    pub fn deinit(self: *DefectPool, alloc: std.mem.Allocator) void {
        const ctrl = layoutPtr(self.handle);
        ctrl.slot_pool.deinit(alloc, null);
        const total_bytes = ctrl.total_bytes;
        const alignment = std.mem.Alignment.fromByteUnits(ctrl.slab_align);
        const raw: [*]u8 = @ptrCast(ctrl);
        alloc.rawFree(raw[0..total_bytes], alignment, @returnAddress());
        self.handle = undefined;
    }
};

test "DefectPool captures bounded messages with zero allocation and truncates cleanly" {
    const specs = DefectPool.storageSpec(2, 8);
    var backing: [specs[0].size + specs[0].alignment + specs[1].size + specs[1].alignment]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&backing);

    var dp = try DefectPool.prepare(fba.allocator(), 2, 8);
    defer dp.deinit(fba.allocator());

    var l0 = dp.capture("boom").?;
    try std.testing.expectEqualStrings("boom", l0.message());
    try std.testing.expect(!l0.isTruncated());
    const d0 = l0.asDefect(.explicit);
    try std.testing.expectEqual(outcome.Defect.Kind.explicit, d0.kind);
    try std.testing.expectEqualStrings("boom", d0.message);

    var l1 = dp.capture("0123456789abcdef").?;
    try std.testing.expectEqualStrings("01234567", l1.message());
    try std.testing.expect(l1.isTruncated());

    // Exhausted pool returns null cleanly without allocating.
    try std.testing.expect(dp.capture("third") == null);

    l0.release();
    l1.release();

    dp.close();
    try std.testing.expect(dp.capture("after close") == null);
}
