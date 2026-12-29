const fx = @import("effect");
const WORK = fx.memory.RegionId.named("work");
const CLEANUP = fx.memory.RegionId.named("cleanup");
const CTRL = fx.io.IoDomainId.named("control");
const io_plan = fx.io.comptimeIoPlan(1, .{ .control = CTRL, .domains = .{.{ .id = CTRL, .kind = .threaded, .capabilities = .{ .threaded = true, .control = true }, .region = CLEANUP, .maximum_owned = 2 }} });
const R = struct { memory: fx.memory.Memory, work_region: fx.memory.RegionId = WORK, cleanup_region: fx.memory.RegionId = CLEANUP, io: fx.io.IoTopology(1, io_plan) };
const Owner = struct {
    pub const effect_owned_payload = true;
    pub fn deinit(_: *@This()) void {}
};
const Services = struct { owner: *Owner };
var owner: Owner = .{};
fn acquire(_: *const R) fx.Exit(Services, void) {
    return .{ .success = .{ .owner = &owner } };
}
pub fn main() void {
    _ = fx.dsl.layer(.{ .acquire = fx.Effect(Services, void, R).fromOutcome(acquire) });
}
