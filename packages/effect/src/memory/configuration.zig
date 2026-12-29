const std = @import("std");
const types = @import("types.zig");
const storage = @import("storage.zig");
const demand = @import("demand.zig");

pub const Bytes = types.Bytes;
pub const RegionId = types.RegionId;
pub const MemoryPolicy = types.MemoryPolicy;
pub const Partition = types.Partition;

/// Compile-time memory layout specification for `N` named partitions.
pub fn PlanSpec(comptime N: usize) type {
    return struct {
        total: Bytes,
        alignment: usize = @max(storage.BLOCK_ALIGN, @alignOf(storage.Header)),
        policy: MemoryPolicy = .prepared_reuse,
        metadata_region: RegionId,
        partitions: [N]Partition,
    };
}

/// Validates a `PlanSpec(N)` completely at compile time, rejecting invalid
/// alignments, duplicate `RegionId`s, capacity overflows, partition sums exceeding
/// `total`, missing `metadata_region`, or under-budgeted metadata partitions via
/// `@compileError`.
pub fn comptimePlan(comptime N: usize, comptime spec: PlanSpec(N)) PlanSpec(N) {
    comptime {
        @setEvalBranchQuota(20_000);
        if (N == 0) {
            @compileError("comptimePlan: PlanSpec requires at least one partition");
        }
        if (spec.alignment == 0 or (spec.alignment & (spec.alignment - 1)) != 0) {
            @compileError("comptimePlan: PlanSpec.alignment must be a power of two");
        }
        const min_align = @max(storage.BLOCK_ALIGN, @alignOf(storage.Header));
        if (spec.alignment < min_align) {
            @compileError("comptimePlan: PlanSpec.alignment must be at least @max(BLOCK_ALIGN, @alignOf(Header))");
        }
        if (spec.total.get() == 0) {
            @compileError("comptimePlan: PlanSpec.total must be greater than zero");
        }

        var sum: usize = 0;
        var metadata_found = false;
        var metadata_capacity: usize = 0;

        for (spec.partitions, 0..) |part, i| {
            for (spec.partitions[i + 1 ..]) |other| {
                if (part.id == other.id) {
                    @compileError("comptimePlan: duplicate RegionId in PlanSpec.partitions");
                }
            }

            sum = std.math.add(usize, sum, part.capacity.get()) catch {
                @compileError("comptimePlan: partition capacity sum overflow");
            };

            if (part.id == spec.metadata_region) {
                metadata_found = true;
                metadata_capacity = part.capacity.get();
            }
        }

        if (sum > spec.total.get()) {
            @compileError("comptimePlan: sum of partition capacities exceeds PlanSpec.total");
        }
        if (!metadata_found) {
            @compileError("comptimePlan: PlanSpec.metadata_region does not match any partition");
        }

        const min_meta = demand.partitionBytes(true, N, &.{});
        if (metadata_capacity < min_meta) {
            @compileError("comptimePlan: metadata_region capacity is smaller than control header requirements");
        }

        return spec;
    }
}

/// Statically aligned backing storage sized exactly to a validated `PlanSpec(N)`.
/// Zero heap allocations; suitable for stack, static, or embedded struct ownership.
pub fn StaticBacking(comptime N: usize, comptime plan: PlanSpec(N)) type {
    const validated = comptimePlan(N, plan);
    return struct {
        const Self = @This();

        bytes: [validated.total.get()]u8 align(validated.alignment) = undefined,

        pub fn slice(self: *Self) []u8 {
            return self.bytes[0..];
        }
    };
}

test "comptimePlan validates legal plan and StaticBacking preserves exact alignment and size" {
    const meta_id = comptime RegionId.named("meta");
    const work_id = comptime RegionId.named("work");

    const meta_bytes = comptime demand.partitionBytes(true, 2, &.{});
    const work_bytes = comptime demand.partitionBytes(false, 2, &.{
        types.AllocationSpec.of(u64, 8),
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
    const buf = backing.slice();
    try std.testing.expectEqual(total_bytes, buf.len);
    try std.testing.expectEqual(@as(usize, 0), @intFromPtr(buf.ptr) % 64);
}
