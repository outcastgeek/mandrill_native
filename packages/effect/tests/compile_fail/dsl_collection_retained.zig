const std = @import("std");
const fx = @import("effect");
const WORK = fx.memory.RegionId.named("work");
const CLEANUP = fx.memory.RegionId.named("cleanup");
const CTRL = fx.io.IoDomainId.named("control");
const io_plan = fx.io.comptimeIoPlan(1, .{ .control = CTRL, .domains = .{.{ .id = CTRL, .kind = .threaded, .capabilities = .{ .threaded = true, .control = true }, .region = CLEANUP, .maximum_owned = 2 }} });
const R = struct { memory: fx.memory.Memory, work_region: fx.memory.RegionId = WORK, cleanup_region: fx.memory.RegionId = CLEANUP, io: fx.io.IoTopology(1, io_plan) };
const P = fx.Effect(u32, void, R);
const Shared = struct {
    refs: std.atomic.Value(usize) = .init(1),
    fn retain(self: *@This()) *@This() {
        _ = self.refs.fetchAdd(1, .acq_rel);
        return self;
    }
    fn release(self: **@This()) void {
        _ = self.*.refs.fetchSub(1, .acq_rel);
    }
};
pub fn main() void {
    const env: R = .{ .memory = undefined, .io = undefined };
    var shared: Shared = .{};
    const operations = .{ .retain = Shared.retain, .release = Shared.release, .synchronization = fx.dsl.ownership.Synchronization.single_thread };
    const retained = fx.dsl.ownership.retained(&shared, operations);
    var values = [_]@TypeOf(retained){retained};
    defer fx.dsl.ownership.discard(&values[0]);
    var described = fx.dsl.forEachConcurrentCaptured(CTRL, &env, &values, @as(void, {}), 1, .{ .body = struct {
        fn run(_: *const void, _: anytype, _: *const R) P {
            return P.succeed(1);
        }
    }.run });
    described.deinit();
}
