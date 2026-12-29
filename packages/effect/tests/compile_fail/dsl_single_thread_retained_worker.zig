const std = @import("std");
const fx = @import("effect");
const E = enum { expected };
const CLEANUP = fx.memory.RegionId.named("cleanup");
const CPU = fx.io.IoDomainId.named("cpu");
const io_plan = fx.io.comptimeIoPlan(1, .{ .control = CPU, .domains = .{.{ .id = CPU, .kind = .threaded, .capabilities = .{ .threaded = true, .control = true, .cpu_parallel = true }, .region = CLEANUP, .maximum_owned = 2 }} });
const Env = struct { memory: fx.memory.Memory, work_region: fx.memory.RegionId = CLEANUP, cleanup_region: fx.memory.RegionId = CLEANUP, io: fx.io.IoTopology(1, io_plan) };
const Shared = struct {
    refs: usize = 1,
    fn retain(self: *@This()) *@This() {
        self.refs += 1;
        return self;
    }
    fn release(self: **@This()) void {
        self.*.refs -= 1;
    }
};
const Worker = struct {
    fn run(value: anytype, _: *const Env) fx.Exit(u32, E) {
        var moved = value;
        fx.dsl.ownership.discard(&moved);
        return .{ .success = 1 };
    }
};
pub fn main() !void {
    var shared: Shared = .{};
    const value = .{ .retained = fx.dsl.ownership.retained(&shared, .{ .retain = Shared.retain, .release = Shared.release, .synchronization = fx.dsl.ownership.Synchronization.single_thread }) };
    const owner = try fx.dsl.captures.OneShot(@TypeOf(value)).create(std.heap.page_allocator, value);
    defer owner.deinit();
    _ = owner.handle().onCpu(CPU, Worker.run);
}
