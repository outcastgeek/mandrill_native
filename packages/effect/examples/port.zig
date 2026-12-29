//! Standalone consumer showing typed Effect composition over strictly budgeted
//! `R.memory` (`comptimePlan` + `StaticBacking`) and segmented `R.io` (`IoTopology`),
//! inspecting every `Exit` variant and verifying baseline allocation counts on exit.
const std = @import("std");
const fx = @import("effect");
const mem = fx.memory;

const META: mem.RegionId = mem.RegionId.named("metadata");
const WORK: mem.RegionId = mem.RegionId.named("work");
const CLEANUP: mem.RegionId = mem.RegionId.named("cleanup");
const CONTROL: fx.io.IoDomainId = fx.io.IoDomainId.named("control");

const PARTITION_COUNT: usize = 3;
const MAX_CONCURRENCY: usize = 1;
// Application configuration chosen by this consumer, never a library default.
const configured_port: u16 = 8080;

const AppError = union(enum) { invalid_port: u16 };

const io_plan = fx.io.plan(1, .{
    .control = CONTROL,
    .domains = .{
        .{
            .id = CONTROL,
            .kind = .threaded,
            .capabilities = .{ .threaded = true, .control = true },
            .region = CLEANUP,
            .maximum_owned = MAX_CONCURRENCY,
        },
    },
});
const PrepIo = fx.io.PreparingIo(1, io_plan);
const IoTopo = fx.io.IoTopology(1, io_plan);

const Env = struct {
    memory: mem.Memory,
    io: IoTopo,
    work_region: mem.RegionId,
    cleanup_region: mem.RegionId,
    port: u16,
};

const Port = fx.Effect(u16, AppError, Env);
const Build = fx.EffectBuilder(AppError, Env);

const WorkFrame = struct {
    port: u16,
};

const META_BYTES = mem.demand.partitionBytes(true, PARTITION_COUNT, &.{});
const WORK_BYTES = mem.demand.partitionBytes(false, PARTITION_COUNT, &.{
    mem.FramePool(.work).storageSpec(MAX_CONCURRENCY, @sizeOf(WorkFrame), @alignOf(WorkFrame)),
});
const CLEANUP_BYTES = mem.demand.partitionBytes(false, PARTITION_COUNT, &.{
    mem.FramePool(.cleanup).storageSpec(MAX_CONCURRENCY, @sizeOf(WorkFrame), @alignOf(WorkFrame)),
    PrepIo.headerAllocationSpec(),
    PrepIo.taskPoolAllocationSpec(CONTROL),
});
const TOTAL_BYTES = mem.demand.sumBytes(&.{ META_BYTES, WORK_BYTES, CLEANUP_BYTES });

const memory_plan = mem.comptimePlan(PARTITION_COUNT, .{
    .total = mem.Bytes.new(TOTAL_BYTES),
    .policy = .prepared_reuse,
    .metadata_region = META,
    .partitions = .{
        .{ .id = META, .capacity = mem.Bytes.new(META_BYTES) },
        .{ .id = WORK, .capacity = mem.Bytes.new(WORK_BYTES) },
        .{ .id = CLEANUP, .capacity = mem.Bytes.new(CLEANUP_BYTES) },
    },
});

var static_backing: mem.StaticBacking(PARTITION_COUNT, memory_plan) = .{};

fn readPort(env: *const Env) u16 {
    return env.port;
}

fn validatePort(port: u16) Port {
    return if (port == 0) Build.fail(u16, .{ .invalid_port = port }) else Build.succeed(port);
}

fn check() !void {
    var preparing = try mem.PreparingMemory.prepareBorrowed(PARTITION_COUNT, memory_plan, static_backing.slice());
    var preparing_io = try PrepIo.prepare(&preparing, .{});

    const work_frames = try preparing.workFrames(WORK, MAX_CONCURRENCY, @sizeOf(WorkFrame), @alignOf(WorkFrame));
    const cleanup_frames = try preparing.cleanupFrames(CLEANUP, MAX_CONCURRENCY, @sizeOf(WorkFrame), @alignOf(WorkFrame));
    const run_frames: mem.RunFrames = .{ .work = work_frames, .cleanup = cleanup_frames };

    var io_topology = preparing_io.seal();
    defer io_topology.deinit();
    var memory = preparing.seal();
    defer memory.release();

    const baseline_work = (try memory.usage(WORK)).active_allocations;
    const baseline_cleanup = (try memory.usage(CLEANUP)).active_allocations;

    const env: Env = .{
        .memory = memory,
        .io = io_topology,
        .work_region = WORK,
        .cleanup_region = CLEANUP,
        .port = configured_port,
    };

    const program = comptime Build.bind(Port.service(readPort), validatePort);
    var exit = fx.runFramed(&env, program, run_frames, null);
    defer exit.deinit();

    switch (exit) {
        .success => |port| std.debug.assert(port == configured_port),
        .fail => |problem| std.debug.print("Invalid port: {d}\n", .{problem.invalid_port}),
        .interrupted => std.debug.print("Application interrupted\n", .{}),
        .die => |defect| std.debug.print("Application defect: {s}\n", .{defect.message}),
        .finalization_failed => std.debug.print("Cleanup failed\n", .{}),
    }

    try std.testing.expectEqual(baseline_work, (try memory.usage(WORK)).active_allocations);
    try std.testing.expectEqual(baseline_cleanup, (try memory.usage(CLEANUP)).active_allocations);
}

/// Run the example with a statically budgeted `R.memory` and `R.io` topology;
/// inspect every `Exit` variant and confirm active allocations return to baseline.
pub fn main() !void {
    try check();
}

test "port example executes within StaticBacking and returns to baseline allocations" {
    try check();
}
