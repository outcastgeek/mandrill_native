const fx = @import("effect");
const WORK = fx.memory.RegionId.named("work");
const CLEANUP = fx.memory.RegionId.named("cleanup");
const CTRL = fx.io.IoDomainId.named("control");
const io_plan = fx.io.comptimeIoPlan(1, .{ .control = CTRL, .domains = .{.{ .id = CTRL, .kind = .threaded, .capabilities = .{ .threaded = true, .control = true }, .region = CLEANUP, .maximum_owned = 2 }} });
const R = struct { memory: fx.memory.Memory, work_region: fx.memory.RegionId = WORK, cleanup_region: fx.memory.RegionId = CLEANUP, io: fx.io.IoTopology(1, io_plan) };
fn acquire(_: *const u32, _: *const R) fx.Effect(u32, void, R) {
    return fx.Effect(u32, void, R).succeed(3);
}
fn release(_: *const u32, _: u32, _: *const R) fx.Effect(void, void, R) {
    return fx.Effect(void, void, R).succeed({});
}
pub fn main() void {
    const env: R = .{ .memory = undefined, .io = undefined };
    var scope: fx.Scope(void, CTRL) = undefined;
    var described = fx.dsl.scopeAcquire(&env, &scope, @as(u32, 1), .{ .acquire = acquire, .release = release });
    described.deinit();
}
