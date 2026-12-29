const fx = @import("effect");

const meta_id = fx.memory.RegionId.named("meta");
const meta_bytes = fx.memory.demand.partitionBytes(true, 1, &.{});

const plan = fx.memory.comptimePlan(1, .{
    .total = fx.memory.Bytes.new(meta_bytes),
    .alignment = 48,
    .policy = .prepared_reuse,
    .metadata_region = meta_id,
    .partitions = .{
        .{ .id = meta_id, .capacity = fx.memory.Bytes.new(meta_bytes) },
    },
});

pub fn main() void {
    _ = plan;
}
