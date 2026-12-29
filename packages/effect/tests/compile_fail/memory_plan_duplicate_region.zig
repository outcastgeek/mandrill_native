const fx = @import("effect");

const meta_id = fx.memory.RegionId.named("meta");
const meta_bytes = fx.memory.demand.partitionBytes(true, 2, &.{});
const total_bytes = fx.memory.demand.sumBytes(&.{ meta_bytes, meta_bytes });

const plan = fx.memory.comptimePlan(2, .{
    .total = fx.memory.Bytes.new(total_bytes),
    .alignment = 64,
    .policy = .prepared_reuse,
    .metadata_region = meta_id,
    .partitions = .{
        .{ .id = meta_id, .capacity = fx.memory.Bytes.new(meta_bytes) },
        .{ .id = meta_id, .capacity = fx.memory.Bytes.new(meta_bytes) },
    },
});

pub fn main() void {
    _ = plan;
}
