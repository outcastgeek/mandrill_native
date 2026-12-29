const std = @import("std");

/// Exhaustive error set for regional memory configuration, lifecycle, and allocation.
/// Note: control-pool aliasing is rejected at compile time via `FramePool(role)` and
/// therefore has no runtime error variant.
pub const MemoryError = error{
    ArithmeticOverflow,
    OwnerLimit,
    NoSlot,
    CollectionReservationFailed,
    Busy,
    InvalidUtf8Boundary,
    InvalidRange,
    MissingRuntimeStorage,
    UnsupportedRunContract,
    ValueTooLarge,
    CapacityExceeded,
    InvalidLayout,
    DuplicateRegion,
    UnknownRegion,
    BudgetExceeded,
    BackingAllocationFailed,
    BackingExceedsBudget,
    UnsupportedAlignment,
    Sealed,
    NotSealed,
    PreparedOnly,
    Closed,
    Exhausted,
    ArenaStillActive,
};

/// Strongly typed byte count with overflow-checked arithmetic.
pub const Bytes = struct {
    value: usize,

    pub const zero: Bytes = .{ .value = 0 };

    pub fn new(value: usize) Bytes {
        return .{ .value = value };
    }

    pub fn get(self: Bytes) usize {
        return self.value;
    }

    pub fn kib(n: usize) Bytes {
        return .{
            .value = std.math.mul(usize, n, 1024) catch @panic("Bytes.kib overflow"),
        };
    }

    pub fn mib(n: usize) Bytes {
        return .{
            .value = std.math.mul(usize, n, 1024 * 1024) catch @panic("Bytes.mib overflow"),
        };
    }

    pub fn gib(n: usize) Bytes {
        return .{
            .value = std.math.mul(usize, n, 1024 * 1024 * 1024) catch @panic("Bytes.gib overflow"),
        };
    }

    pub fn kb(n: usize) Bytes {
        return .{
            .value = std.math.mul(usize, n, 1000) catch @panic("Bytes.kb overflow"),
        };
    }

    pub fn mb(n: usize) Bytes {
        return .{
            .value = std.math.mul(usize, n, 1000 * 1000) catch @panic("Bytes.mb overflow"),
        };
    }

    pub fn checkedAdd(self: Bytes, other: Bytes) MemoryError!Bytes {
        const sum = std.math.add(usize, self.value, other.value) catch return error.ArithmeticOverflow;
        return .{ .value = sum };
    }

    pub fn checkedMul(self: Bytes, factor: usize) MemoryError!Bytes {
        const prod = std.math.mul(usize, self.value, factor) catch return error.ArithmeticOverflow;
        return .{ .value = prod };
    }
};

/// Stable 32-bit region identifier derived via comptime FNV-1a hashing.
pub const RegionId = enum(u32) {
    _,

    pub fn named(comptime label: []const u8) RegionId {
        return comptime blk: {
            if (label.len == 0) {
                @compileError("RegionId.named requires a non-empty label");
            }
            var hash: u32 = 0x811c9dc5;
            for (label) |byte| {
                hash ^= byte;
                hash *%= 0x01000193;
            }
            break :blk @fromBackingInt(@intCast(hash));
        };
    }
};

/// Post-seal execution allocation policy for a memory instance.
pub const MemoryPolicy = enum(u8) {
    /// Rejects all new allocations from execution handles after sealing; only pre-allocated
    /// pools and prepared structures may be reused.
    prepared_reuse,
    /// Allows bounded allocations from execution handles after sealing within each partition's
    /// remaining budget.
    bounded_allocation,
};

/// A single named memory partition and its byte capacity.
pub const Partition = struct {
    id: RegionId,
    capacity: Bytes,
};

/// Live accounting snapshot for a single partition.
pub const MemoryUsage = struct {
    capacity: usize = 0,
    usable_capacity: usize = 0,
    active_payload: usize = 0,
    active_backing: usize = 0,
    high_water_backing: usize = 0,
    retained_backing: usize = 0,
    high_water_retained: usize = 0,
    active_allocations: usize = 0,
    rejected_allocations: usize = 0,

    pub fn remainingBacking(self: MemoryUsage) usize {
        return self.usable_capacity -| self.active_backing;
    }
};

/// Immutable layout report produced when a memory backing is initialized.
pub const MemoryReport = struct {
    total_budget: Bytes,
    backing_bytes: usize,
    alignment: usize,
    policy: MemoryPolicy,
    metadata_region: RegionId,
    control_header_bytes: usize,
    partition_count: usize,
    total_partition_capacity: usize,
    total_usable_capacity: usize,
    alignment_padding_bytes: usize,
};

/// Exact compile-time specification of one or more allocations within a partition.
pub const AllocationSpec = struct {
    size: usize,
    alignment: usize,
    count: usize = 1,

    pub fn of(comptime T: type, count: usize) AllocationSpec {
        return .{
            .size = @sizeOf(T),
            .alignment = @alignOf(T),
            .count = count,
        };
    }

    pub fn slice(comptime T: type, len: usize, count: usize) AllocationSpec {
        return .{
            .size = @sizeOf(T) * len,
            .alignment = @alignOf(T),
            .count = count,
        };
    }
};

/// Static execution demand summary for an effect program or workflow.
pub const Demand = struct {
    frame_bytes: usize = 0,
    frame_align: usize = 1,
    cleanup_sites: usize = 0,
    finalizer_slots: usize = 0,
    scratch_bytes_per_run: usize = 0,

    pub fn minFramePartitionBytes(self: Demand, concurrency: usize) usize {
        if (concurrency == 0 or self.frame_bytes == 0) return 0;
        const align_val = @max(self.frame_align, 1);
        if (!std.math.isPowerOfTwo(align_val)) {
            @panic("Demand.frame_align must be a power of two");
        }
        const stride = std.mem.alignForward(usize, self.frame_bytes, align_val);
        return std.math.mul(usize, stride, concurrency) catch @panic("Demand.minFramePartitionBytes overflow");
    }
};
