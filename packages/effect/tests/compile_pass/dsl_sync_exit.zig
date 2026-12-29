const fx = @import("effect");
const E = enum { expected };
const R = struct { memory: fx.memory.Memory, work_region: fx.memory.RegionId = fx.memory.RegionId.named("work"), cleanup_region: fx.memory.RegionId = fx.memory.RegionId.named("cleanup") };
const P = fx.Effect(u32, E, R);
fn run(_: *const R) fx.Exit(u32, E) {
    return .{ .success = 1 };
}
pub fn main() void {
    _ = fx.Dsl(E, R).outcome(.{ .run = run });
}
