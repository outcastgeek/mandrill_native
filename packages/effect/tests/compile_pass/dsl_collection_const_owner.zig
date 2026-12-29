const fx = @import("effect");
const R = struct { memory: fx.memory.Memory, work_region: fx.memory.RegionId = fx.memory.RegionId.named("work"), cleanup_region: fx.memory.RegionId = fx.memory.RegionId.named("cleanup") };
const P = fx.Effect(u32, void, R);
pub fn main() !void {
    const env: R = .{ .memory = undefined };
    const alloc = env.memory.allocator(env.work_region) catch return;
    var source = fx.OwnedSlice(P){ .allocator = alloc, .items = try alloc.alloc(P, 0) };
    var described = fx.dsl.allOwned(&env, &source);
    described.deinit();
}
