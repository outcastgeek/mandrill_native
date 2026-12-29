const fx = @import("effect");

const meta_id = fx.memory.RegionId.named("meta");
const work_id = fx.memory.RegionId.named("work");
const work_bytes = fx.memory.demand.partitionBytes(false, 1, &.{.{ .size = 64, .alignment = 8 }});

const plan = fx.memory.comptimePlan(1, .{
    .total = fx.memory.Bytes.new(work_bytes),
    .alignment = 64,
    .policy = .prepared_reuse,
    .metadata_region = meta_id,
    .partitions = .{
        .{ .id = work_id, .capacity = fx.memory.Bytes.new(work_bytes) },
    },
});

pub fn main() void {
    _ = plan;
}
