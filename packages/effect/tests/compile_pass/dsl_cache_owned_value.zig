const fx = @import("effect");
const WORK = fx.memory.RegionId.named("work");
const CLEANUP = fx.memory.RegionId.named("cleanup");
const CTRL = fx.io.IoDomainId.named("control");
const io_plan = fx.io.comptimeIoPlan(1, .{ .control = CTRL, .domains = .{.{ .id = CTRL, .kind = .threaded, .capabilities = .{ .threaded = true, .control = true }, .region = CLEANUP, .maximum_owned = 2 }} });
const Env = struct { memory: fx.memory.Memory, work_region: fx.memory.RegionId = WORK, cleanup_region: fx.memory.RegionId = CLEANUP, io: fx.io.IoTopology(1, io_plan) };
const Owner = struct {
    pub const effect_owned_payload = true;
    pub fn deinit(_: *@This()) void {}
    pub fn clone(self: *const @This()) error{OutOfMemory}!@This() {
        return self.*;
    }
};
const Payload = fx.dsl.ownership.Capture(struct { token: Owner });
fn configure(_: *const void, _: *const Env) fx.CacheConfig(u32, void) {
    return .{
        .capacity = 1,
        .ttl_ns = null,
        .key_eql = struct {
            fn equal(a: u32, b: u32) bool {
                return a == b;
            }
        }.equal,
    };
}
fn create(_: *const Env) fx.Exit(Payload, void) {
    return .{ .success = .{ .value = .{ .token = .{} } } };
}
fn load(_: *const void, _: u32, _: *const Env) fx.Effect(Payload, void, Env) {
    return fx.Effect(Payload, void, Env).fromOutcome(create);
}
pub fn main() void {
    const env: Env = .{ .memory = undefined, .io = undefined };
    var scope: fx.Scope(void, CTRL) = undefined;
    var described = fx.dsl.makeCache(CTRL, &env, &scope, @as(void, {}), .{ .configure = configure, .load = load });
    described.deinit();
}
