// This bounded TTL cache keeps key values until eviction, expiry or
// invalidation. It supplies no weak-key, GC or ephemeron semantics.
const fx = @import("effect");
const WORK = fx.memory.RegionId.named("work");
const CLEANUP = fx.memory.RegionId.named("cleanup");
const CTRL = fx.io.IoDomainId.named("control");
const io_plan = fx.io.comptimeIoPlan(1, .{ .control = CTRL, .domains = .{.{ .id = CTRL, .kind = .threaded, .capabilities = .{ .threaded = true, .control = true }, .region = CLEANUP, .maximum_owned = 2 }} });
const Env = struct { memory: fx.memory.Memory, work_region: fx.memory.RegionId = WORK, cleanup_region: fx.memory.RegionId = CLEANUP, io: fx.io.IoTopology(1, io_plan) };
fn configure(_: *const void, _: *const Env) fx.CacheConfig(u32, void) {
    return .{
        .capacity = 1,
        .ttl_ns = 30_000_000_000,
        .key_eql = struct {
            fn equal(a: u32, b: u32) bool {
                return a == b;
            }
        }.equal,
    };
}
fn load(_: *const void, key: u32, _: *const Env) fx.Effect(u32, void, Env) {
    return fx.Effect(u32, void, Env).succeed(key);
}
pub fn main() void {
    const env: Env = .{ .memory = undefined, .io = undefined };
    var scope: fx.Scope(void, CTRL) = undefined;
    var described = fx.dsl.makeCache(CTRL, &env, &scope, @as(void, {}), .{ .configure = configure, .load = load });
    described.deinit();
}
