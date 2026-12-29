const std = @import("std");
const types = @import("types.zig");
const configuration = @import("configuration.zig");
const demand = @import("demand.zig");

pub const Bytes = types.Bytes;
pub const RegionId = types.RegionId;
pub const MemoryPolicy = types.MemoryPolicy;
pub const MemoryError = types.MemoryError;
pub const MemoryReport = types.MemoryReport;
pub const MemoryUsage = types.MemoryUsage;
pub const AllocationSpec = types.AllocationSpec;
pub const PlanSpec = configuration.PlanSpec;

/// Sentinel offset representing an empty free-list link.
pub const NONE: usize = std.math.maxInt(usize);

/// Free-list node stored in-place inside unallocated partition blocks.
pub const FreeBlock = struct {
    length: usize,
    next: usize,
};

/// Canonical alignment granularity for all free-list blocks and partition slices.
pub const BLOCK_ALIGN: usize = @alignOf(FreeBlock);

/// In-band metadata stored immediately preceding every live payload pointer.
pub const AllocationHeader = struct {
    start: usize,
    length: usize,
    retained: bool,
};

/// Mutable per-partition free-list head, accounting state, and stable allocator handles.
pub const PartitionState = struct {
    id: RegionId,
    head: usize,
    base_offset: usize,
    usable_len: usize,
    usage: MemoryUsage,
    prep_alloc: RegionAllocator = undefined,
    exec_alloc: RegionAllocator = undefined,
};

/// Control header carved inside the metadata partition of a borrowed or owned backing.
pub const Header = struct {
    references: std.atomic.Value(usize),
    locked: std.atomic.Value(bool),
    sealed: bool,
    closed: bool,
    policy: MemoryPolicy,
    report: MemoryReport,
    base_ptr: [*]u8,
    total_len: usize,
    partitions_offset: usize,
    partition_count: usize,
    release_fn: ?*const fn (*Header) void,

    pub fn lock(self: *Header) void {
        while (self.locked.cmpxchgWeak(false, true, .acquire, .monotonic) != null) {
            std.atomic.spinLoopHint();
        }
    }

    pub fn unlock(self: *Header) void {
        self.locked.store(false, .release);
    }

    pub fn partitions(self: *Header) []PartitionState {
        const ptr: [*]PartitionState = @ptrCast(@alignCast(self.base_ptr + self.partitions_offset));
        return ptr[0..self.partition_count];
    }

    pub fn partitionsConst(self: *const Header) []const PartitionState {
        const ptr: [*]const PartitionState = @ptrCast(@alignCast(self.base_ptr + self.partitions_offset));
        return ptr[0..self.partition_count];
    }

    pub fn findPartition(self: *const Header, id: RegionId) ?usize {
        const parts = self.partitionsConst();
        for (parts, 0..) |part, idx| {
            if (part.id == id) return idx;
        }
        return null;
    }

    pub fn retain(self: *Header) void {
        const prev = self.references.fetchAdd(1, .acq_rel);
        std.debug.assert(prev > 0);
    }

    pub fn release(self: *Header) void {
        const prev = self.references.fetchSub(1, .acq_rel);
        std.debug.assert(prev > 0);
        if (prev == 1) {
            if (self.release_fn) |release_cb| {
                release_cb(self);
            }
        }
    }

    pub fn seal(self: *Header) MemoryError!void {
        self.lock();
        defer self.unlock();
        if (self.closed) return error.Closed;
        if (self.sealed) return error.Sealed;
        self.sealed = true;
    }

    pub fn close(self: *Header) void {
        self.lock();
        defer self.unlock();
        self.closed = true;
    }

    pub fn isSealed(self: *Header) bool {
        self.lock();
        defer self.unlock();
        return self.sealed;
    }

    pub fn isClosed(self: *Header) bool {
        self.lock();
        defer self.unlock();
        return self.closed;
    }

    pub fn usage(self: *Header, id: RegionId) MemoryError!MemoryUsage {
        self.lock();
        defer self.unlock();
        const idx = self.findPartition(id) orelse return error.UnknownRegion;
        return self.partitionsConst()[idx].usage;
    }
};

/// Carves `Header`, `PartitionState[N]`, and all aligned partition free-lists strictly
/// inside `backing` with zero secondary allocations, producing an exact `MemoryReport`.
pub fn initBorrowed(
    comptime N: usize,
    comptime plan: PlanSpec(N),
    backing: []u8,
) MemoryError!*Header {
    const validated = comptime configuration.comptimePlan(N, plan);

    if (backing.len > validated.total.get()) {
        return error.BackingExceedsBudget;
    }
    if (@intFromPtr(backing.ptr) % validated.alignment != 0) {
        return error.UnsupportedAlignment;
    }

    const parts_rel_offset = comptime std.mem.alignForward(
        usize,
        @sizeOf(Header),
        @alignOf(PartitionState),
    );
    const control_bytes = comptime std.mem.alignForward(
        usize,
        parts_rel_offset + N * @sizeOf(PartitionState),
        BLOCK_ALIGN,
    );

    var cursor: usize = 0;
    var header_offset: usize = NONE;
    var partitions_offset: usize = NONE;
    var total_partition_capacity: usize = 0;
    var total_usable_capacity: usize = 0;
    var alignment_padding_bytes: usize = 0;
    var part_states: [N]PartitionState = undefined;

    for (validated.partitions, 0..) |part, idx| {
        const cap = part.capacity.get();
        const is_meta = part.id == validated.metadata_region;
        const part_align = if (is_meta) @max(@alignOf(Header), BLOCK_ALIGN) else BLOCK_ALIGN;
        const aligned_start = std.mem.alignForward(usize, cursor, part_align);
        const pad = aligned_start - cursor;

        const part_end = std.math.add(usize, aligned_start, cap) catch return error.ArithmeticOverflow;
        if (part_end > backing.len) {
            return error.BudgetExceeded;
        }

        alignment_padding_bytes += pad;
        total_partition_capacity += cap;

        if (is_meta) {
            if (cap < control_bytes) {
                return error.BudgetExceeded;
            }
            header_offset = aligned_start;
            partitions_offset = aligned_start + parts_rel_offset;

            const usable_start = aligned_start + control_bytes;
            const raw_usable = part_end - usable_start;
            const usable_len = std.mem.alignBackward(usize, raw_usable, BLOCK_ALIGN);
            const head = if (usable_len >= @sizeOf(FreeBlock)) usable_start else NONE;

            part_states[idx] = .{
                .id = part.id,
                .head = head,
                .base_offset = usable_start,
                .usable_len = usable_len,
                .usage = .{
                    .capacity = cap,
                    .usable_capacity = usable_len,
                },
            };
            total_usable_capacity += usable_len;
        } else {
            const usable_start = aligned_start;
            const usable_len = std.mem.alignBackward(usize, cap, BLOCK_ALIGN);
            const head = if (usable_len >= @sizeOf(FreeBlock)) usable_start else NONE;

            part_states[idx] = .{
                .id = part.id,
                .head = head,
                .base_offset = usable_start,
                .usable_len = usable_len,
                .usage = .{
                    .capacity = cap,
                    .usable_capacity = usable_len,
                },
            };
            total_usable_capacity += usable_len;
        }

        cursor = part_end;
    }

    std.debug.assert(header_offset != NONE and partitions_offset != NONE);

    for (part_states) |ps| {
        if (ps.head != NONE) {
            const fb = freeBlockAt(backing.ptr, ps.head);
            fb.* = .{
                .length = ps.usable_len,
                .next = NONE,
            };
        }
    }

    const header: *Header = @ptrCast(@alignCast(backing.ptr + header_offset));
    for (&part_states, 0..) |*ps, idx| {
        ps.prep_alloc = .{ .header = header, .partition_index = idx, .preparation_authority = true };
        ps.exec_alloc = .{ .header = header, .partition_index = idx, .preparation_authority = false };
    }
    header.* = .{
        .references = std.atomic.Value(usize).init(1),
        .locked = std.atomic.Value(bool).init(false),
        .sealed = false,
        .closed = false,
        .policy = validated.policy,
        .report = .{
            .total_budget = validated.total,
            .backing_bytes = backing.len,
            .alignment = validated.alignment,
            .policy = validated.policy,
            .metadata_region = validated.metadata_region,
            .control_header_bytes = control_bytes,
            .partition_count = N,
            .total_partition_capacity = total_partition_capacity,
            .total_usable_capacity = total_usable_capacity,
            .alignment_padding_bytes = alignment_padding_bytes,
        },
        .base_ptr = backing.ptr,
        .total_len = backing.len,
        .partitions_offset = partitions_offset,
        .partition_count = N,
        .release_fn = null,
    };

    @memcpy(header.partitions(), &part_states);

    return header;
}

/// Partition-scoped `std.mem.Allocator` backed by a sorted first-fit free-list with
/// left+right coalescing, exact backing/payload/retained telemetry, and seal/policy
/// enforcement.
pub const RegionAllocator = struct {
    header: *Header,
    partition_index: usize,
    preparation_authority: bool,

    const vtable: std.mem.Allocator.VTable = .{
        .alloc = allocImpl,
        .resize = resizeImpl,
        .remap = remapImpl,
        .free = freeImpl,
    };

    pub fn allocator(self: *RegionAllocator) std.mem.Allocator {
        return .{
            .ptr = self,
            .vtable = &vtable,
        };
    }

    pub fn regionId(self: *const RegionAllocator) RegionId {
        return self.header.partitionsConst()[self.partition_index].id;
    }

    pub fn usage(self: *const RegionAllocator) MemoryUsage {
        self.header.lock();
        defer self.header.unlock();
        return self.header.partitionsConst()[self.partition_index].usage;
    }

    pub fn markRetained(self: *RegionAllocator, ptr: [*]u8, len: usize, retained: bool) void {
        if (len == 0) return;
        self.header.lock();
        defer self.header.unlock();

        const alloc_hdr = allocationHeaderFromPayload(ptr);
        if (alloc_hdr.retained == retained) return;

        const part = &self.header.partitions()[self.partition_index];
        alloc_hdr.retained = retained;
        if (retained) {
            part.usage.retained_backing += alloc_hdr.length;
            if (part.usage.retained_backing > part.usage.high_water_retained) {
                part.usage.high_water_retained = part.usage.retained_backing;
            }
        } else {
            part.usage.retained_backing -= alloc_hdr.length;
        }
    }

    fn canAllocateLocked(self: *const RegionAllocator) bool {
        if (self.header.closed) return false;
        if (self.header.sealed) {
            if (self.preparation_authority) return false;
            if (self.header.policy == .prepared_reuse) return false;
        }
        return true;
    }

    fn allocImpl(
        ctx: *anyopaque,
        len: usize,
        alignment: std.mem.Alignment,
        ret_addr: usize,
    ) ?[*]u8 {
        _ = ret_addr;
        const self: *RegionAllocator = @ptrCast(@alignCast(ctx));
        self.header.lock();
        defer self.header.unlock();

        const part = &self.header.partitions()[self.partition_index];
        if (!self.canAllocateLocked()) {
            part.usage.rejected_allocations += 1;
            return null;
        }

        const req_align = alignment.toByteUnits();
        const eff_align = @max(req_align, @alignOf(AllocationHeader));
        const min_block = comptime std.mem.alignForward(usize, @sizeOf(FreeBlock), BLOCK_ALIGN);
        const base_addr = @intFromPtr(self.header.base_ptr);

        var prev: usize = NONE;
        var curr: usize = part.head;

        while (curr != NONE) {
            const fb = freeBlockAt(self.header.base_ptr, curr);
            const block_start_addr = base_addr + curr;

            const min_payload_addr = std.math.add(usize, block_start_addr, @sizeOf(AllocationHeader)) catch {
                prev = curr;
                curr = fb.next;
                continue;
            };
            const payload_addr = std.mem.alignForward(usize, min_payload_addr, eff_align);
            const payload_offset = payload_addr - base_addr;

            const raw_end = std.math.add(usize, payload_offset, len) catch {
                prev = curr;
                curr = fb.next;
                continue;
            };
            const aligned_end = std.mem.alignForward(usize, raw_end, BLOCK_ALIGN);
            const needed = @max(aligned_end - curr, min_block);

            if (needed <= fb.length) {
                const remainder = fb.length - needed;
                const actual_len = if (remainder < min_block) fb.length else needed;

                if (actual_len == fb.length) {
                    if (prev == NONE) {
                        part.head = fb.next;
                    } else {
                        freeBlockAt(self.header.base_ptr, prev).next = fb.next;
                    }
                } else {
                    const rem_offset = curr + actual_len;
                    const rem_fb = freeBlockAt(self.header.base_ptr, rem_offset);
                    rem_fb.* = .{
                        .length = remainder,
                        .next = fb.next,
                    };
                    if (prev == NONE) {
                        part.head = rem_offset;
                    } else {
                        freeBlockAt(self.header.base_ptr, prev).next = rem_offset;
                    }
                }

                const alloc_hdr: *AllocationHeader = @ptrFromInt(payload_addr - @sizeOf(AllocationHeader));
                alloc_hdr.* = .{
                    .start = curr,
                    .length = actual_len,
                    .retained = false,
                };

                part.usage.active_payload += len;
                part.usage.active_backing += actual_len;
                if (part.usage.active_backing > part.usage.high_water_backing) {
                    part.usage.high_water_backing = part.usage.active_backing;
                }
                part.usage.active_allocations += 1;

                return @ptrFromInt(payload_addr);
            }

            prev = curr;
            curr = fb.next;
        }

        part.usage.rejected_allocations += 1;
        return null;
    }

    fn resizeImpl(
        ctx: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        new_len: usize,
        ret_addr: usize,
    ) bool {
        _ = alignment;
        _ = ret_addr;
        const self: *RegionAllocator = @ptrCast(@alignCast(ctx));
        self.header.lock();
        defer self.header.unlock();

        if (new_len == memory.len) return true;

        const part = &self.header.partitions()[self.partition_index];
        if (new_len > memory.len and !self.canAllocateLocked()) {
            part.usage.rejected_allocations += 1;
            return false;
        }

        const alloc_hdr = allocationHeaderFromPayload(memory.ptr);
        const block_start = alloc_hdr.start;
        const old_block_len = alloc_hdr.length;
        const payload_offset = @intFromPtr(memory.ptr) - @intFromPtr(self.header.base_ptr);
        const min_block = comptime std.mem.alignForward(usize, @sizeOf(FreeBlock), BLOCK_ALIGN);

        const new_raw_end = std.math.add(usize, payload_offset, new_len) catch return false;
        const new_aligned_end = std.mem.alignForward(usize, new_raw_end, BLOCK_ALIGN);
        const needed = @max(new_aligned_end - block_start, min_block);

        if (needed <= old_block_len) {
            part.usage.active_payload = part.usage.active_payload - memory.len + new_len;
            const tail_slack = old_block_len - needed;
            if (tail_slack >= min_block) {
                alloc_hdr.length = needed;
                part.usage.active_backing -= tail_slack;
                if (alloc_hdr.retained) {
                    part.usage.retained_backing -= tail_slack;
                }
                insertFreeBlock(self.header.base_ptr, part, block_start + needed, tail_slack);
            }
            return true;
        }

        const block_end = block_start + old_block_len;
        const extra_needed = needed - old_block_len;

        var prev: usize = NONE;
        var curr: usize = part.head;
        while (curr != NONE and curr < block_end) {
            prev = curr;
            curr = freeBlockAt(self.header.base_ptr, curr).next;
        }

        if (curr != block_end) return false;

        const next_fb = freeBlockAt(self.header.base_ptr, curr);
        if (next_fb.length < extra_needed) return false;

        const remainder = next_fb.length - extra_needed;
        const consumed_extra = if (remainder < min_block) next_fb.length else extra_needed;

        if (consumed_extra == next_fb.length) {
            if (prev == NONE) {
                part.head = next_fb.next;
            } else {
                freeBlockAt(self.header.base_ptr, prev).next = next_fb.next;
            }
        } else {
            const rem_offset = curr + consumed_extra;
            const rem_fb = freeBlockAt(self.header.base_ptr, rem_offset);
            rem_fb.* = .{
                .length = remainder,
                .next = next_fb.next,
            };
            if (prev == NONE) {
                part.head = rem_offset;
            } else {
                freeBlockAt(self.header.base_ptr, prev).next = rem_offset;
            }
        }

        alloc_hdr.length = old_block_len + consumed_extra;
        part.usage.active_payload = part.usage.active_payload - memory.len + new_len;
        part.usage.active_backing += consumed_extra;
        if (part.usage.active_backing > part.usage.high_water_backing) {
            part.usage.high_water_backing = part.usage.active_backing;
        }
        if (alloc_hdr.retained) {
            part.usage.retained_backing += consumed_extra;
            if (part.usage.retained_backing > part.usage.high_water_retained) {
                part.usage.high_water_retained = part.usage.retained_backing;
            }
        }
        return true;
    }

    fn remapImpl(
        ctx: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        new_len: usize,
        ret_addr: usize,
    ) ?[*]u8 {
        if (resizeImpl(ctx, memory, alignment, new_len, ret_addr)) {
            return memory.ptr;
        }
        return null;
    }

    fn freeImpl(
        ctx: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        ret_addr: usize,
    ) void {
        _ = alignment;
        _ = ret_addr;
        if (memory.len == 0) return;

        const self: *RegionAllocator = @ptrCast(@alignCast(ctx));
        self.header.lock();
        defer self.header.unlock();

        const part = &self.header.partitions()[self.partition_index];
        const alloc_hdr = allocationHeaderFromPayload(memory.ptr);
        const block_start = alloc_hdr.start;
        const block_len = alloc_hdr.length;
        const was_retained = alloc_hdr.retained;

        part.usage.active_payload -= memory.len;
        part.usage.active_backing -= block_len;
        if (was_retained) {
            part.usage.retained_backing -= block_len;
        }
        part.usage.active_allocations -= 1;

        insertFreeBlock(self.header.base_ptr, part, block_start, block_len);
    }
};

fn freeBlockAt(base_ptr: [*]u8, offset: usize) *FreeBlock {
    return @ptrCast(@alignCast(base_ptr + offset));
}

fn allocationHeaderFromPayload(payload_ptr: [*]u8) *AllocationHeader {
    return @ptrFromInt(@intFromPtr(payload_ptr) - @sizeOf(AllocationHeader));
}

fn insertFreeBlock(
    base_ptr: [*]u8,
    part: *PartitionState,
    block_start: usize,
    block_len: usize,
) void {
    var prev: usize = NONE;
    var curr: usize = part.head;

    while (curr != NONE and curr < block_start) {
        prev = curr;
        curr = freeBlockAt(base_ptr, curr).next;
    }

    var merged_len = block_len;
    var merged_next = curr;

    if (curr != NONE and block_start + block_len == curr) {
        const right_fb = freeBlockAt(base_ptr, curr);
        merged_len += right_fb.length;
        merged_next = right_fb.next;
    }

    if (prev != NONE) {
        const left_fb = freeBlockAt(base_ptr, prev);
        if (prev + left_fb.length == block_start) {
            left_fb.length += merged_len;
            left_fb.next = merged_next;
            return;
        }
    }

    const fb = freeBlockAt(base_ptr, block_start);
    fb.* = .{
        .length = merged_len,
        .next = merged_next,
    };

    if (prev == NONE) {
        part.head = block_start;
    } else {
        freeBlockAt(base_ptr, prev).next = block_start;
    }
}

test "initBorrowed carves exact partitions and supports alloc, coalesce, resize, and retained tracking" {
    const meta_id = comptime RegionId.named("meta");
    const work_id = comptime RegionId.named("work");

    const meta_bytes = comptime demand.partitionBytes(true, 2, &.{});
    const work_bytes = comptime demand.partitionBytes(false, 2, &.{
        AllocationSpec.slice(u8, 64, 3),
    });
    const total_bytes = comptime demand.sumBytes(&.{ meta_bytes, work_bytes });

    const plan = comptime configuration.comptimePlan(2, .{
        .total = Bytes.new(total_bytes),
        .alignment = 64,
        .policy = .bounded_allocation,
        .metadata_region = meta_id,
        .partitions = .{
            .{ .id = meta_id, .capacity = Bytes.new(meta_bytes) },
            .{ .id = work_id, .capacity = Bytes.new(work_bytes) },
        },
    });

    var backing: configuration.StaticBacking(2, plan) = .{};
    const header = try initBorrowed(2, plan, backing.slice());
    try std.testing.expectEqual(@as(usize, 2), header.report.partition_count);
    try std.testing.expectEqual(work_bytes, header.report.total_usable_capacity);

    const work_idx = header.findPartition(work_id).?;
    var region: RegionAllocator = .{
        .header = header,
        .partition_index = work_idx,
        .preparation_authority = true,
    };
    const alloc = region.allocator();

    const a = try alloc.alloc(u8, 64);
    const b = try alloc.alloc(u8, 64);
    const c = try alloc.alloc(u8, 64);
    try std.testing.expectEqual(@as(usize, 3), region.usage().active_allocations);
    try std.testing.expectEqual(@as(usize, 192), region.usage().active_payload);

    region.markRetained(a.ptr, a.len, true);
    try std.testing.expect(region.usage().retained_backing > 0);
    try std.testing.expectEqual(region.usage().retained_backing, region.usage().high_water_retained);

    // Free middle, then left, then right to exercise both right and left coalescing.
    alloc.free(b);
    alloc.free(a);
    alloc.free(c);

    const after_free = region.usage();
    try std.testing.expectEqual(@as(usize, 0), after_free.active_allocations);
    try std.testing.expectEqual(@as(usize, 0), after_free.active_backing);
    try std.testing.expectEqual(@as(usize, 0), after_free.retained_backing);

    // Coalesced partition should now fit a single large allocation and support in-place shrink + grow.
    const big = try alloc.alloc(u8, 128);
    try std.testing.expect(alloc.resize(big, 32));
    try std.testing.expectEqual(@as(usize, 32), region.usage().active_payload);
    try std.testing.expect(alloc.resize(big[0..32], 128));
    try std.testing.expectEqual(@as(usize, 128), region.usage().active_payload);
    alloc.free(big);
}

test "sealing rejects preparation handles and enforces prepared_reuse on execution handles" {
    const meta_id = comptime RegionId.named("meta");
    const work_id = comptime RegionId.named("work");

    const meta_bytes = comptime demand.partitionBytes(true, 2, &.{});
    const work_bytes = comptime demand.partitionBytes(false, 2, &.{
        AllocationSpec.of(u64, 4),
    });
    const total_bytes = comptime demand.sumBytes(&.{ meta_bytes, work_bytes });

    const plan = comptime configuration.comptimePlan(2, .{
        .total = Bytes.new(total_bytes),
        .alignment = BLOCK_ALIGN,
        .policy = .prepared_reuse,
        .metadata_region = meta_id,
        .partitions = .{
            .{ .id = meta_id, .capacity = Bytes.new(meta_bytes) },
            .{ .id = work_id, .capacity = Bytes.new(work_bytes) },
        },
    });

    var backing: configuration.StaticBacking(2, plan) = .{};
    const header = try initBorrowed(2, plan, backing.slice());
    const work_idx = header.findPartition(work_id).?;

    var prep_region: RegionAllocator = .{
        .header = header,
        .partition_index = work_idx,
        .preparation_authority = true,
    };
    var exec_region: RegionAllocator = .{
        .header = header,
        .partition_index = work_idx,
        .preparation_authority = false,
    };

    const pre = try prep_region.allocator().create(u64);
    try header.seal();
    try std.testing.expect(header.isSealed());
    try std.testing.expectError(error.Sealed, header.seal());

    // Sealed preparation handle rejects new allocations.
    try std.testing.expectError(error.OutOfMemory, prep_region.allocator().create(u64));
    // Sealed execution handle rejects new allocations under .prepared_reuse.
    try std.testing.expectError(error.OutOfMemory, exec_region.allocator().create(u64));
    try std.testing.expectEqual(@as(usize, 2), (try header.usage(work_id)).rejected_allocations);

    prep_region.allocator().destroy(pre);
    header.close();
    try std.testing.expect(header.isClosed());
}
