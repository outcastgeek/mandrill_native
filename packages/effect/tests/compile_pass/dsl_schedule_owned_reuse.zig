const fx = @import("effect");
const std = @import("std");
const E = enum { expected };
const R = struct { memory: fx.memory.Memory, work_region: fx.memory.RegionId = fx.memory.RegionId.named("work") };
const State = struct {
    pub const effect_owned_payload = true;
    pub fn deinit(_: *@This()) void {}
};
fn initialize(_: *const R) State {
    return .{};
}
fn step(_: *State, _: E, _: std.Io.Duration, _: f64) fx.Schedule.Decision(void) {
    return .{ .stop = {} };
}
pub fn main() void {
    _ = fx.dsl.retry(fx.Effect(u32, E, R).succeed(1), .{ .initialize = initialize, .step = step, .random = false });
}
