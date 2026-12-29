const fx = @import("effect");
const std = @import("std");
const E = enum { expected };
const R = struct { memory: fx.memory.Memory, work_region: fx.memory.RegionId = fx.memory.RegionId.named("work") };
const State = struct {
    pub const effect_owned_payload = true;
    pub fn deinit(_: *@This()) void {}
};
fn step(_: State, _: std.Io.Duration, _: f64) fx.Schedule.Decision(State) {
    return .{ .stop = .{} };
}
pub fn main() void {
    const sched = fx.Schedule.Schedule.unfold(State, .{}, step);
    _ = (comptime fx.Effect(u32, E, R).succeed(1)).retry(sched);
}
