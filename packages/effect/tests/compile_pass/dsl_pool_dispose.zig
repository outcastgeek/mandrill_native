const fx = @import("effect");
const WORK = fx.memory.RegionId.named("work");
const CLEANUP = fx.memory.RegionId.named("cleanup");
const CTRL = fx.io.IoDomainId.named("control");
const io_plan = fx.io.comptimeIoPlan(1, .{ .control = CTRL, .domains = .{.{ .id = CTRL, .kind = .threaded, .capabilities = .{ .threaded = true, .control = true }, .region = CLEANUP, .maximum_owned = 2 }} });
const Env = struct { memory: fx.memory.Memory, work_region: fx.memory.RegionId = WORK, cleanup_region: fx.memory.RegionId = CLEANUP, io: fx.io.IoTopology(1, io_plan) };
fn configure(_: *const void, _: *const Env) fx.PoolConfig {
    return .{ .capacity = 1, .idle_ttl_ns = null };
}
fn create(_: *const void, _: *const Env) fx.Effect(u32, void, Env) {
    return fx.Effect(u32, void, Env).succeed(7);
}
fn validate(_: *const void, _: u32, _: *const Env) fx.Effect(bool, void, Env) {
    return fx.Effect(bool, void, Env).succeed(true);
}
fn dispose(_: *const void, _: u32, _: *const Env) fx.Effect(void, void, Env) {
    return fx.Effect(void, void, Env).succeed({});
}
pub fn main() void {
    const env: Env = .{ .memory = undefined, .io = undefined };
    var scope: fx.Scope(void, CTRL) = undefined;
    var described = fx.dsl.makePool(&env, &scope, @as(void, {}), .{ .configure = configure, .create = create, .validate = validate, .dispose = dispose });
    described.deinit();
}
