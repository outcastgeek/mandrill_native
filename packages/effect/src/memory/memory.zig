//! Regional memory typestate facade separating preparation (`PreparingMemory`) from
//! sealed execution (`Memory`).
//!
//! `PreparingMemory` permits provisioning pools, frames, arenas, buffers, and texts
//! within configured partitions. Calling `seal()` invalidates `PreparingMemory` and
//! returns a sealed `Memory` handle that exposes NO preparation provisioning methods.
const std = @import("std");
pub const types = @import("types.zig");
pub const demand = @import("demand.zig");
pub const configuration = @import("configuration.zig");
pub const storage = @import("storage.zig");
pub const pool = @import("pool.zig");
pub const frame = @import("frame.zig");
pub const run_arena = @import("run_arena.zig");
pub const buffer = @import("buffer.zig");
pub const collection = @import("collection.zig");
pub const native_domain = @import("native_domain.zig");
pub const regional_owner = @import("regional_owner.zig");
pub const admission = @import("admission.zig");

pub const Bytes = types.Bytes;
pub const RegionId = types.RegionId;
pub const MemoryPolicy = types.MemoryPolicy;
pub const Partition = types.Partition;
pub const MemoryError = types.MemoryError;
pub const MemoryReport = types.MemoryReport;
pub const MemoryUsage = types.MemoryUsage;
pub const AllocationSpec = types.AllocationSpec;
pub const Demand = types.Demand;

pub const PlanSpec = configuration.PlanSpec;
pub const comptimePlan = configuration.comptimePlan;
pub const StaticBacking = configuration.StaticBacking;
pub const RegionAllocator = storage.RegionAllocator;
pub const SlotPool = pool.SlotPool;
pub const SharedSlot = pool.SharedSlot;
pub const SlotPoolUsage = pool.SlotPoolUsage;
pub const FrameRole = frame.FrameRole;
pub const FramePool = frame.FramePool;
pub const RunFrames = frame.RunFrames;
pub const RunArenaPool = run_arena.RunArenaPool;
pub const Buffer = buffer.Buffer;
pub const BufferLease = buffer.BufferLease;
pub const BufferView = buffer.BufferView;
pub const BufferPool = buffer.BufferPool;
pub const Text = buffer.Text;
pub const TextLease = buffer.TextLease;
pub const TextPool = buffer.TextPool;
pub const TextFormatError = buffer.TextFormatError;
pub const InitializationError = collection.InitializationError;
pub const FixedVector = collection.FixedVector;
pub const FixedIndex = collection.FixedIndex;
pub const NativeAllocationClass = native_domain.NativeAllocationClass;
pub const NativeAllocationDomain = native_domain.NativeAllocationDomain;
pub const NativeReservation = native_domain.NativeReservation;
pub const NativeReservationPool = native_domain.NativeReservationPool;
pub const RegionalOwner = regional_owner.RegionalOwner;
pub const CapacityUnit = admission.CapacityUnit;
pub const ResourceCapacity = admission.ResourceCapacity;
pub const AdmissionUsage = admission.AdmissionUsage;
pub const Admission = admission.Admission;

fn allocatorFor(
    header: *storage.Header,
    partition_index: usize,
    preparation_authority: bool,
) std.mem.Allocator {
    const part = &header.partitions()[partition_index];
    return if (preparation_authority) part.prep_alloc.allocator() else part.exec_alloc.allocator();
}

/// Startup preparation capability. Allows provisioning pools, frames, arenas, buffers,
/// and texts within configured partitions. Transitioned irreversibly to sealed `Memory`
/// via `seal()`.
pub const PreparingMemory = struct {
    header: *storage.Header,
    plan_partitions: usize,

    /// Initialize control headers and partition free-lists strictly inside caller-supplied `backing`.
    pub fn prepareBorrowed(
        comptime N: usize,
        comptime plan: configuration.PlanSpec(N),
        backing: []u8,
    ) types.MemoryError!PreparingMemory {
        const header = try storage.initBorrowed(N, plan, backing);
        return .{
            .header = header,
            .plan_partitions = N,
        };
    }

    /// Return a `std.mem.Allocator` for `region` with `preparation_authority = true`.
    pub fn allocator(self: *const PreparingMemory, region: types.RegionId) types.MemoryError!std.mem.Allocator {
        const idx = self.header.findPartition(region) orelse return error.UnknownRegion;
        return allocatorFor(self.header, idx, true);
    }

    /// Return a `std.mem.Allocator` for `region` with `preparation_authority = false`.
    /// Use this when initializing runtime backends (e.g., `std.Io.Threaded`, `std.Io.Evented`)
    /// during startup so their post-seal runtime allocations honor the sealed `MemoryPolicy`.
    pub fn executionAllocator(self: *const PreparingMemory, region: types.RegionId) types.MemoryError!std.mem.Allocator {
        const idx = self.header.findPartition(region) orelse return error.UnknownRegion;
        return allocatorFor(self.header, idx, false);
    }

    /// Return a typed `RegionAllocator` for `region` with `preparation_authority = true`.
    pub fn regionAllocator(self: *const PreparingMemory, region: types.RegionId) types.MemoryError!storage.RegionAllocator {
        const idx = self.header.findPartition(region) orelse return error.UnknownRegion;
        return .{
            .header = self.header,
            .partition_index = idx,
            .preparation_authority = true,
        };
    }

    /// Provision a fixed-capacity `SlotPool(T)` inside `region`.
    pub fn slots(
        self: *const PreparingMemory,
        comptime T: type,
        region: types.RegionId,
        count: usize,
        init_ctx: anytype,
        comptime init_fn: fn (@TypeOf(init_ctx), usize) types.MemoryError!T,
    ) types.MemoryError!pool.SlotPool(T) {
        const alloc = try self.allocator(region);
        return pool.SlotPool(T).prepare(alloc, count, init_ctx, init_fn);
    }

    /// Provision a role-typed `FramePool(.work)` inside `region`.
    pub fn workFrames(
        self: *const PreparingMemory,
        region: types.RegionId,
        count: usize,
        cell_size: usize,
        cell_align: usize,
    ) types.MemoryError!frame.FramePool(.work) {
        const alloc = try self.allocator(region);
        return frame.FramePool(.work).prepare(alloc, count, cell_size, cell_align);
    }

    /// Provision a role-typed `FramePool(.cleanup)` inside `region`.
    pub fn cleanupFrames(
        self: *const PreparingMemory,
        region: types.RegionId,
        count: usize,
        cell_size: usize,
        cell_align: usize,
    ) types.MemoryError!frame.FramePool(.cleanup) {
        const alloc = try self.allocator(region);
        return frame.FramePool(.cleanup).prepare(alloc, count, cell_size, cell_align);
    }

    /// Provision a `RunArenaPool` of fixed-buffer scratch arenas inside `region`.
    pub fn runArenas(
        self: *const PreparingMemory,
        region: types.RegionId,
        count: usize,
        scratch_bytes: usize,
    ) types.MemoryError!run_arena.RunArenaPool {
        const alloc = try self.allocator(region);
        return run_arena.RunArenaPool.prepare(alloc, count, scratch_bytes);
    }

    /// Provision a `BufferPool` of `count` fixed-capacity byte buffers inside `region`.
    pub fn buffers(
        self: *const PreparingMemory,
        region: types.RegionId,
        count: usize,
        cap: usize,
    ) types.MemoryError!buffer.BufferPool {
        const alloc = try self.allocator(region);
        return buffer.prepareBuffers(alloc, count, cap);
    }

    /// Provision a `TextPool` of `count` fixed-capacity UTF-8 text buffers inside `region`.
    pub fn texts(
        self: *const PreparingMemory,
        region: types.RegionId,
        count: usize,
        cap: usize,
    ) types.MemoryError!buffer.TextPool {
        const alloc = try self.allocator(region);
        return buffer.prepareTexts(alloc, count, cap);
    }

    /// Return the immutable startup layout report for this backing.
    pub fn report(self: *const PreparingMemory) types.MemoryReport {
        return self.header.report;
    }

    /// Return a synchronized usage snapshot for `region`.
    pub fn usage(self: *const PreparingMemory, region: types.RegionId) types.MemoryError!types.MemoryUsage {
        return self.header.usage(region);
    }

    /// Irreversibly seal preparation, invalidate `self`, and return the execution `Memory` handle.
    pub fn seal(self: *PreparingMemory) Memory {
        const header = self.header;
        header.seal() catch unreachable;
        self.* = undefined;
        return .{ .header = header };
    }
};

/// Sealed execution capability. Intentionally exposes NO preparation provisioning methods
/// (`slots`, `workFrames`, `cleanupFrames`, `runArenas`, `buffers`, `texts`).
pub const Memory = struct {
    header: *storage.Header,

    /// Convenience alias for `PreparingMemory.prepareBorrowed`.
    pub fn prepareBorrowed(
        comptime N: usize,
        comptime plan: configuration.PlanSpec(N),
        backing: []u8,
    ) types.MemoryError!PreparingMemory {
        return PreparingMemory.prepareBorrowed(N, plan, backing);
    }

    /// Return a `std.mem.Allocator` for `region` with `preparation_authority = false`.
    pub fn allocator(self: Memory, region: types.RegionId) types.MemoryError!std.mem.Allocator {
        const idx = self.header.findPartition(region) orelse return error.UnknownRegion;
        return allocatorFor(self.header, idx, false);
    }

    /// Return a typed `RegionAllocator` for `region` with `preparation_authority = false`.
    pub fn regionAllocator(self: Memory, region: types.RegionId) types.MemoryError!storage.RegionAllocator {
        const idx = self.header.findPartition(region) orelse return error.UnknownRegion;
        return .{
            .header = self.header,
            .partition_index = idx,
            .preparation_authority = false,
        };
    }

    /// Return the immutable startup layout report for this backing.
    pub fn report(self: Memory) types.MemoryReport {
        return self.header.report;
    }

    /// Return a synchronized usage snapshot for `region`.
    pub fn usage(self: Memory, region: types.RegionId) types.MemoryError!types.MemoryUsage {
        return self.header.usage(region);
    }

    /// Close admission across all aliases. Existing allocations remain valid until freed.
    pub fn close(self: Memory) void {
        self.header.close();
    }

    /// Increment the shared header reference count without allocating.
    pub fn retain(self: Memory) types.MemoryError!Memory {
        const current = self.header.references.load(.monotonic);
        if (current == 0) return error.Closed;
        if (current >= @as(usize, std.math.maxInt(isize))) return error.OwnerLimit;
        self.header.retain();
        return .{ .header = self.header };
    }

    /// Release one reference to the backing header and invalidate `self`.
    pub fn release(self: *Memory) void {
        const header = self.header;
        self.* = undefined;
        header.release();
    }
};

test "PreparingMemory seals into Memory and hides provisioning methods" {
    const meta_id = comptime RegionId.named("meta");
    const work_id = comptime RegionId.named("work");

    const meta_bytes = comptime demand.partitionBytes(true, 2, &.{});
    const work_bytes = comptime demand.partitionBytes(false, 2, &.{
        AllocationSpec.of(u64, 16),
    });
    const total_bytes = comptime demand.sumBytes(&.{ meta_bytes, work_bytes });

    const plan = comptime comptimePlan(2, .{
        .total = Bytes.new(total_bytes),
        .alignment = 64,
        .policy = .prepared_reuse,
        .metadata_region = meta_id,
        .partitions = .{
            .{ .id = meta_id, .capacity = Bytes.new(meta_bytes) },
            .{ .id = work_id, .capacity = Bytes.new(work_bytes) },
        },
    });

    var backing: StaticBacking(2, plan) = .{};
    var prep = try PreparingMemory.prepareBorrowed(2, plan, backing.slice());
    var reg = try prep.regionAllocator(work_id);
    const alloc = reg.allocator();
    const item = try alloc.create(u64);
    item.* = 42;
    alloc.destroy(item);

    const rep = prep.report();
    try std.testing.expectEqual(@as(usize, 2), rep.partition_count);
    try std.testing.expectEqual(meta_id, rep.metadata_region);

    var mem = prep.seal();
    defer mem.release();

    try std.testing.expect(!@hasDecl(Memory, "workFrames"));
    try std.testing.expect(!@hasDecl(Memory, "cleanupFrames"));
    try std.testing.expect(!@hasDecl(Memory, "slots"));
    try std.testing.expect(!@hasDecl(Memory, "runArenas"));
    try std.testing.expect(!@hasDecl(Memory, "buffers"));
    try std.testing.expect(!@hasDecl(Memory, "texts"));

    const sealed_alloc = try mem.allocator(work_id);
    try std.testing.expectError(error.OutOfMemory, sealed_alloc.create(u64));
}
