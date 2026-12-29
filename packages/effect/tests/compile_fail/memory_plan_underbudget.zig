const fx = @import("effect");

const meta_id = fx.memory.RegionId.named("meta");
const work_id = fx.memory.RegionId.named("work");
const meta_bytes = fx.memory.demand.partitionBytes(true, 2, &.{});
const work_bytes = fx.memory.demand.partitionBytes(false, 2, &.{
    fx.memory.AllocationSpec.of(u64, 8),
});
const total_bytes = fx.memory.demand.sumBytes(&.{ meta_bytes, work_bytes });

const plan = fx.memory.comptimePlan(2, .{
    .total = fx.memory.Bytes.new(total_bytes - 1),
    .alignment = 64,
    .policy = .prepared_reuse,
    .metadata_region = meta_id,
    .partitions = .{
        .{ .id = meta_id, .capacity = fx.memory.Bytes.new(meta_bytes) },
        .{ .id = work_id, .capacity = fx.memory.Bytes.new(work_bytes) },
    },
});

pub fn main() void {
    _ = plan;
}
