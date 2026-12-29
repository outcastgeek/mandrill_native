const std = @import("std");
const fx = @import("effect");
const CLEANUP = fx.memory.RegionId.named("cleanup");
const CTRL = fx.io.IoDomainId.named("control");
const io_plan = fx.io.comptimeIoPlan(1, .{ .control = CTRL, .domains = .{.{ .id = CTRL, .kind = .threaded, .capabilities = .{ .threaded = true, .control = true }, .region = CLEANUP, .maximum_owned = 2 }} });
const R = struct { io: fx.io.IoTopology(1, io_plan) };
fn timedOut() void {}
pub fn main() void {
    _ = fx.dsl.timeout(fx.Effect(u32, void, R).succeed(1), .{ .duration = std.Io.Duration{ .nanoseconds = -1 }, .on_timeout = timedOut });
}
