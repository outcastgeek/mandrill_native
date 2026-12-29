//! Pre-allocated fixed-size-class native allocation domains and atomic reservation pools.
//! Zero ambient heap allocators are used; every slab and slot control table is provisioned
//! once from the caller-supplied allocator during startup preparation.
const std = @import("std");
const types = @import("types.zig");
const pool = @import("pool.zig");
const collection = @import("collection.zig");

/// Startup-configured class of equal-size, equal-alignment native allocation cells.
pub const NativeAllocationClass = struct {
    size: usize,
    alignment: usize,
    count: usize,

    /// Checked payload byte demand for all slots in this class, excluding slot control metadata.
    pub fn payloadBytes(self: NativeAllocationClass) types.MemoryError!usize {
        if (self.alignment == 0 or !std.math.isPowerOfTwo(self.alignment)) {
            return error.InvalidLayout;
        }
        const stride = std.mem.alignForward(usize, self.size, self.alignment);
        return std.math.mul(usize, stride, self.count) catch return error.ArithmeticOverflow;
    }

    /// Exact allocation spec for the class's contiguous aligned slab.
    pub fn slabSpec(self: NativeAllocationClass) types.MemoryError!types.AllocationSpec {
        const total = try self.payloadBytes();
        return .{
            .size = total,
            .alignment = self.alignment,
            .count = 1,
        };
    }
};

/// Single pre-allocated cell descriptor backed by a contiguous class slab.
const Block = struct {
    ptr: [*]u8,
    size: usize,
    alignment: usize,
};

const ClassState = struct {
    spec: NativeAllocationClass,
    stride: usize,
    slab: []u8,
    alignment: std.mem.Alignment,
    slots: pool.SlotPool(Block),
    /// Intrusive occupancy bitmap paired 1:1 with slab slots so `free(ptr, size, alignment)`
    /// validates ownership and returns the exact slot without secondary allocations.
    in_use: []std.atomic.Value(bool),

    fn indexOf(self: *const ClassState, ptr: [*]u8) ?usize {
        if (self.stride == 0 or self.spec.count == 0) return null;
        const base = @intFromPtr(self.slab.ptr);
        const addr = @intFromPtr(ptr);
        if (addr < base) return null;
        const offset = addr - base;
        if (offset >= self.slab.len) return null;
        if (offset % self.stride != 0) return null;
        return offset / self.stride;
    }
};

/// Fixed-size-class native allocation domain backed by pre-allocated contiguous slabs
/// and `SlotPool`-managed slot descriptors. Zero allocations occur during `alloc`/`free`.
pub const NativeAllocationDomain = struct {
    classes: collection.FixedVector(ClassState),
    closed: std.atomic.Value(bool),
    alloc_owner: std.mem.Allocator,

    /// Checked total payload bytes across all configured classes.
    pub fn totalPayloadBytes(classes: []const NativeAllocationClass) types.MemoryError!usize {
        var total: usize = 0;
        for (classes) |c| {
            const bytes = try c.payloadBytes();
            total = std.math.add(usize, total, bytes) catch return error.ArithmeticOverflow;
        }
        return total;
    }

    /// Provision all size-class slabs and occupancy metadata from `allocator`.
    /// On failure, all previously initialized classes are cleanly unwound.
    pub fn prepare(
        allocator: std.mem.Allocator,
        classes: []const NativeAllocationClass,
    ) types.MemoryError!NativeAllocationDomain {
        var states = try collection.FixedVector(ClassState).init(allocator, classes.len);
        errdefer {
            var i = states.len();
            while (i > 0) {
                i -= 1;
                const state = states.getMut(i).?;
                deinitClassState(allocator, state);
            }
            states.deinit(allocator);
        }

        for (classes) |c| {
            const align_enum = std.mem.Alignment.fromByteUnitsOptional(c.alignment) orelse
                return error.InvalidLayout;
            const stride = if (c.size == 0) 0 else std.mem.alignForward(usize, c.size, c.alignment);
            const total_bytes = std.math.mul(usize, stride, c.count) catch
                return error.ArithmeticOverflow;

            var slab: []u8 = &.{};
            if (total_bytes > 0) {
                const raw = allocator.rawAlloc(total_bytes, align_enum, @returnAddress()) orelse
                    return error.Exhausted;
                slab = raw[0..total_bytes];
                @memset(slab, 0);
            }
            errdefer if (slab.len > 0) {
                allocator.rawFree(slab, align_enum, @returnAddress());
            };

            const in_use = if (c.count == 0)
                @as([]std.atomic.Value(bool), &.{})
            else
                allocator.alloc(std.atomic.Value(bool), c.count) catch
                    return error.CollectionReservationFailed;
            errdefer if (in_use.len > 0) allocator.free(in_use);

            for (in_use) |*flag| {
                flag.* = .init(false);
            }

            const InitCtx = struct {
                base: [*]u8,
                stride: usize,
                size: usize,
                alignment: usize,

                fn make(ctx: @This(), idx: usize) types.MemoryError!Block {
                    const offset = std.math.mul(usize, idx, ctx.stride) catch
                        return error.ArithmeticOverflow;
                    return .{
                        .ptr = ctx.base + offset,
                        .size = ctx.size,
                        .alignment = ctx.alignment,
                    };
                }
            };

            const init_ctx: InitCtx = .{
                .base = if (slab.len > 0) slab.ptr else @ptrFromInt(c.alignment),
                .stride = stride,
                .size = c.size,
                .alignment = c.alignment,
            };

            const slot_pool = try pool.SlotPool(Block).prepare(
                allocator,
                c.count,
                init_ctx,
                InitCtx.make,
            );

            try states.push(.{
                .spec = c,
                .stride = stride,
                .slab = slab,
                .alignment = align_enum,
                .slots = slot_pool,
                .in_use = in_use,
            });
        }

        return .{
            .classes = states,
            .closed = .init(false),
            .alloc_owner = allocator,
        };
    }

    /// Close admission for new allocations. Already-allocated blocks may still be freed.
    pub fn close(self: *NativeAllocationDomain) void {
        self.closed.store(true, .release);
        for (self.classes.asMutableSlice()) |*state| {
            state.slots.close();
        }
    }

    /// Acquire a zeroed block matching at least `size` bytes and `alignment`.
    pub fn alloc(self: *NativeAllocationDomain, size: usize, alignment: usize) types.MemoryError![]u8 {
        if (self.closed.load(.acquire)) return error.Closed;
        if (alignment == 0 or !std.math.isPowerOfTwo(alignment)) return error.InvalidLayout;
        if (size == 0) {
            return &.{};
        }

        var found_class = false;
        for (self.classes.asMutableSlice()) |*state| {
            if (state.spec.size < size or state.spec.alignment < alignment) continue;
            found_class = true;
            for (state.in_use, 0..) |*flag, idx| {
                if (flag.cmpxchgStrong(false, true, .acq_rel, .monotonic) == null) {
                    if (self.closed.load(.acquire)) {
                        flag.store(false, .release);
                        return error.Closed;
                    }
                    const start = idx * state.stride;
                    const slice = state.slab[start .. start + size];
                    @memset(slice, 0);
                    return slice;
                }
            }
        }
        return if (found_class) error.NoSlot else error.InvalidLayout;
    }

    /// Return a previously acquired block to its owning size class.
    pub fn free(self: *NativeAllocationDomain, ptr: [*]u8, size: usize, alignment: usize) types.MemoryError!void {
        if (size == 0) return;
        if (alignment == 0 or !std.math.isPowerOfTwo(alignment)) return error.InvalidLayout;

        for (self.classes.asMutableSlice()) |*state| {
            if (state.spec.size < size or state.spec.alignment < alignment) continue;
            if (state.indexOf(ptr)) |idx| {
                const prev = state.in_use[idx].swap(false, .acq_rel);
                if (!prev) return error.InvalidRange;
                return;
            }
        }
        return error.InvalidRange;
    }

    /// Release all class slabs, occupancy tables, and slot pools.
    pub fn deinit(self: *NativeAllocationDomain) void {
        self.close();
        var i = self.classes.len();
        while (i > 0) {
            i -= 1;
            deinitClassState(self.alloc_owner, self.classes.getMut(i).?);
        }
        self.classes.deinit(self.alloc_owner);
    }
};

fn deinitClassState(allocator: std.mem.Allocator, state: *ClassState) void {
    state.slots.deinit(allocator, null);
    if (state.in_use.len > 0) {
        allocator.free(state.in_use);
        state.in_use = &.{};
    }
    if (state.slab.len > 0) {
        allocator.rawFree(state.slab, state.alignment, @returnAddress());
        state.slab = &.{};
    }
}

/// Complete vector of pre-admitted native allocations checked atomically before
/// consumer construction begins. If any entry fails, every earlier allocation is rolled back.
pub const NativeReservation = struct {
    entries: []Entry,
    released: bool,

    pub const Entry = struct {
        bytes: []u8,
        alignment: usize,
    };

    /// Release every admitted allocation back to `domain`. Idempotent.
    pub fn release(self: *NativeReservation, domain: *NativeAllocationDomain) void {
        if (self.released) return;
        self.released = true;
        var i = self.entries.len;
        while (i > 0) {
            i -= 1;
            const entry = self.entries[i];
            if (entry.bytes.len > 0) {
                domain.free(entry.bytes.ptr, entry.bytes.len, entry.alignment) catch {};
            }
        }
    }
};

/// Pre-admits complete allocation vectors atomically from a `NativeAllocationDomain`
/// using pre-allocated entry-table storage (zero runtime heap allocations).
pub const NativeReservationPool = struct {
    requests: []NativeAllocationClass,
    table_slab: []NativeReservation.Entry,
    in_use: []std.atomic.Value(bool),
    slots_per_reservation: usize,
    capacity: usize,
    closed: std.atomic.Value(bool),
    alloc_owner: std.mem.Allocator,

    /// Prepare metadata for `capacity` concurrent reservations, each holding the exact
    /// expanded allocation vector described by `requests`.
    pub fn prepare(
        allocator: std.mem.Allocator,
        capacity: usize,
        requests: []const NativeAllocationClass,
    ) types.MemoryError!NativeReservationPool {
        var total_entries_per_res: usize = 0;
        for (requests) |req| {
            _ = try req.payloadBytes();
            total_entries_per_res = std.math.add(usize, total_entries_per_res, req.count) catch
                return error.ArithmeticOverflow;
        }
        const total_table_entries = std.math.mul(usize, capacity, total_entries_per_res) catch
            return error.ArithmeticOverflow;

        const req_copy = if (requests.len == 0)
            @as([]NativeAllocationClass, &.{})
        else
            allocator.dupe(NativeAllocationClass, requests) catch
                return error.CollectionReservationFailed;
        errdefer if (req_copy.len > 0) allocator.free(req_copy);

        const table_slab = if (total_table_entries == 0)
            @as([]NativeReservation.Entry, &.{})
        else
            allocator.alloc(NativeReservation.Entry, total_table_entries) catch
                return error.CollectionReservationFailed;
        errdefer if (table_slab.len > 0) allocator.free(table_slab);

        const in_use = if (capacity == 0)
            @as([]std.atomic.Value(bool), &.{})
        else
            allocator.alloc(std.atomic.Value(bool), capacity) catch
                return error.CollectionReservationFailed;
        for (in_use) |*flag| {
            flag.* = .init(false);
        }

        return .{
            .requests = req_copy,
            .table_slab = table_slab,
            .in_use = in_use,
            .slots_per_reservation = total_entries_per_res,
            .capacity = capacity,
            .closed = .init(false),
            .alloc_owner = allocator,
        };
    }

    /// Atomically acquire every allocation in the configured request vector from `domain`.
    /// On any failure, all partially acquired blocks and the reservation slot are rolled back.
    pub fn reserve(
        self: *NativeReservationPool,
        domain: *NativeAllocationDomain,
    ) types.MemoryError!NativeReservation {
        if (self.closed.load(.acquire)) return error.Closed;

        const slot_idx = blk: {
            for (self.in_use, 0..) |*flag, idx| {
                if (flag.cmpxchgStrong(false, true, .acq_rel, .monotonic) == null) {
                    break :blk idx;
                }
            }
            return error.NoSlot;
        };
        errdefer self.in_use[slot_idx].store(false, .release);

        if (self.closed.load(.acquire)) return error.Closed;

        const start = slot_idx * self.slots_per_reservation;
        const entries = self.table_slab[start .. start + self.slots_per_reservation];
        var filled: usize = 0;
        errdefer {
            while (filled > 0) {
                filled -= 1;
                const entry = entries[filled];
                if (entry.bytes.len > 0) {
                    domain.free(entry.bytes.ptr, entry.bytes.len, entry.alignment) catch {};
                }
            }
        }

        for (self.requests) |req| {
            var i: usize = 0;
            while (i < req.count) : (i += 1) {
                const bytes = try domain.alloc(req.size, req.alignment);
                entries[filled] = .{
                    .bytes = bytes,
                    .alignment = req.alignment,
                };
                filled += 1;
            }
        }

        return .{
            .entries = entries,
            .released = false,
        };
    }

    /// Return a reservation and all of its backing allocations back to `domain` and this pool.
    pub fn release(
        self: *NativeReservationPool,
        reservation: *NativeReservation,
        domain: *NativeAllocationDomain,
    ) void {
        if (reservation.released) return;
        reservation.release(domain);
        if (self.slots_per_reservation == 0 or self.capacity == 0) return;
        const base = @intFromPtr(self.table_slab.ptr);
        const addr = @intFromPtr(reservation.entries.ptr);
        if (addr >= base) {
            const offset = addr - base;
            const elem_size = @sizeOf(NativeReservation.Entry);
            if (elem_size > 0 and offset % (self.slots_per_reservation * elem_size) == 0) {
                const idx = offset / (self.slots_per_reservation * elem_size);
                if (idx < self.capacity) {
                    self.in_use[idx].store(false, .release);
                }
            }
        }
    }

    /// Close admission for new reservations. Existing reservations remain valid until released.
    pub fn close(self: *NativeReservationPool) void {
        self.closed.store(true, .release);
    }

    /// Free reservation pool metadata tables.
    pub fn deinit(self: *NativeReservationPool) void {
        self.close();
        if (self.in_use.len > 0) {
            self.alloc_owner.free(self.in_use);
            self.in_use = &.{};
        }
        if (self.table_slab.len > 0) {
            self.alloc_owner.free(self.table_slab);
            self.table_slab = &.{};
        }
        if (self.requests.len > 0) {
            self.alloc_owner.free(self.requests);
            self.requests = &.{};
        }
    }
};
