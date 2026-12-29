const fx = @import("effect");
const Env = struct { memory: fx.memory.Memory, work_region: fx.memory.RegionId = fx.memory.RegionId.named("work"), cleanup_region: fx.memory.RegionId = fx.memory.RegionId.named("cleanup") };
pub fn main() void {
    _ = fx.dsl.variant(Env, .{ .discriminator = "type", .payload = "data", .cases = .{
        .first = .{ .tag = "value-v1", .codec = fx.JsonCodec.signed_integer },
        .second = .{ .tag = "value-v1", .codec = fx.JsonCodec.boolean },
    } });
}
