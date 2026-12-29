const std = @import("std");
const fx = @import("effect");
const mem = fx.memory;

const META: mem.RegionId = mem.RegionId.named("metadata");
const WORK: mem.RegionId = mem.RegionId.named("work");
const CLEANUP: mem.RegionId = mem.RegionId.named("cleanup");
const CONTROL: fx.io.IoDomainId = fx.io.IoDomainId.named("control");
const WORKER: fx.io.IoDomainId = fx.io.IoDomainId.named("worker");

const io_plan = fx.io.comptimeIoPlan(2, .{
    .control = CONTROL,
    .domains = .{
        .{
            .id = CONTROL,
            .kind = .threaded,
            .capabilities = .{ .threaded = true, .control = true },
            .region = CLEANUP,
            .maximum_owned = 4,
        },
        .{
            .id = WORKER,
            .kind = .threaded,
            .capabilities = .{ .threaded = true, .cpu_parallel = true, .blocking_safe = true },
            .region = WORK,
            .maximum_owned = 4,
        },
    },
});
const PrepIo = fx.io.PreparingIo(2, io_plan);
const IoTopo = fx.io.IoTopology(2, io_plan);

const E = enum { expected, cleanup };
const C = fx.dsl.streams.Control;

const META_BYTES = mem.demand.partitionBytes(true, 3, &.{});
const WORK_FRAME_SLOT_BYTES: usize = 1024;
const WORK_BYTES = mem.demand.partitionBytes(false, 3, &.{
    PrepIo.taskPoolAllocationSpec(WORKER),
    mem.FramePool(.work).storageSpec(2, WORK_FRAME_SLOT_BYTES, 16),
    mem.AllocationSpec.slice(u8, 8192, 16),
});
const CLEANUP_BYTES = mem.demand.partitionBytes(false, 3, &.{
    PrepIo.headerAllocationSpec(),
    PrepIo.taskPoolAllocationSpec(CONTROL),
    mem.FramePool(.cleanup).storageSpec(2, 256, 16),
    mem.AllocationSpec.slice(u8, 4096, 16),
});
const TOTAL_BYTES = mem.demand.sumBytes(&.{ META_BYTES, WORK_BYTES, CLEANUP_BYTES });

const memory_plan = mem.comptimePlan(3, .{
    .total = mem.Bytes.new(TOTAL_BYTES),
    .policy = .bounded_allocation,
    .metadata_region = META,
    .partitions = .{
        .{ .id = META, .capacity = mem.Bytes.new(META_BYTES) },
        .{ .id = WORK, .capacity = mem.Bytes.new(WORK_BYTES) },
        .{ .id = CLEANUP, .capacity = mem.Bytes.new(CLEANUP_BYTES) },
    },
});

const Env = struct {
    memory: mem.Memory,
    work_region: mem.RegionId = WORK,
    cleanup_region: mem.RegionId = CLEANUP,
    io: IoTopo,
    frames: mem.RunFrames,
    step_started: *std.Io.Event,
    step_proceed: *std.Io.Event,
    finish_started: *std.Io.Event,
    finish_proceed: *std.Io.Event,
    cleaned: *std.atomic.Value(usize),
};

const Harness = struct {
    backing: mem.StaticBacking(3, memory_plan) = .{},
    io_topo: IoTopo = undefined,
    memory: mem.Memory = undefined,
    frames: mem.RunFrames = undefined,

    fn init(self: *Harness) !void {
        var prep = try mem.PreparingMemory.prepareBorrowed(3, memory_plan, self.backing.slice());
        var prep_io = try PrepIo.prepare(&prep, .{});
        const work_frames = try prep.workFrames(WORK, 2, WORK_FRAME_SLOT_BYTES, 16);
        const cleanup_frames = try prep.cleanupFrames(CLEANUP, 2, 256, 16);
        self.frames = .{ .work = work_frames, .cleanup = cleanup_frames };
        self.io_topo = prep_io.seal();
        self.memory = prep.seal();
    }

    fn deinit(self: *Harness) void {
        self.io_topo.deinit();
        self.memory.release();
    }
};

const Adapter = struct {
    fn initialize(_: *const Env) u32 {
        return 0;
    }
    fn step(state: *u32, item: u32, _: *const Env) fx.Effect(C, E, Env) {
        state.* += item;
        return fx.Effect(C, E, Env).fromAsync(struct {
            fn run(current: *const Env, token: ?*const fx.Cancellation) fx.Exit(C, E) {
                const io = current.io.controlIo();
                current.step_started.set(io);
                current.step_proceed.waitUncancelable(io);
                if (token) |t| if (t.isRequested()) return .interrupted;
                return .{ .success = .proceed };
            }
        }.run);
    }
    fn finish(state: *u32, env: *const Env) fx.Effect(u32, E, Env) {
        const value = state.*;
        return fx.Effect(u32, E, Env).fromOwned(env, value, struct {
            fn run(saved: *const u32, current: *const Env) fx.Exit(u32, E) {
                const io = current.io.controlIo();
                current.finish_started.set(io);
                current.finish_proceed.waitUncancelable(io);
                return .{ .success = saved.* };
            }
        }.run);
    }
    fn cleanup(_: *u32, env: *const Env) void {
        _ = env.cleaned.fetchAdd(1, .acq_rel);
    }
};

const one_item = fx.dsl.streams.Range(u32).init(1, 2);
const source = fx.dsl.streams.range(u32, E, Env, &one_item);
const program = fx.dsl.streams.fold(&source, .{
    .initialize = Adapter.initialize,
    .step = Adapter.step,
    .finish = Adapter.finish,
    .cleanup = Adapter.cleanup,
});

test "SINK-02 LIFE-11 pending transitions and final result retain owners through controlled resume" {
    var h: Harness = .{};
    try h.init();
    defer h.deinit();

    const ctrl_io = h.io_topo.controlIo();
    var step_started: std.Io.Event = .unset;
    var step_proceed: std.Io.Event = .unset;
    var finish_started: std.Io.Event = .unset;
    var finish_proceed: std.Io.Event = .unset;
    var cleaned: std.atomic.Value(usize) = .init(0);

    const env: Env = .{
        .memory = h.memory,
        .work_region = WORK,
        .cleanup_region = CLEANUP,
        .io = h.io_topo,
        .frames = h.frames,
        .step_started = &step_started,
        .step_proceed = &step_proceed,
        .finish_started = &finish_started,
        .finish_proceed = &finish_proceed,
        .cleaned = &cleaned,
    };

    var pending = fx.runAsync(WORKER, &env, program);
    defer pending.deinit();
    step_started.waitUncancelable(ctrl_io);
    try std.testing.expectEqual(@as(usize, 0), cleaned.load(.acquire));
    step_proceed.set(ctrl_io);
    finish_started.waitUncancelable(ctrl_io);
    try std.testing.expectEqual(@as(usize, 0), cleaned.load(.acquire));
    finish_proceed.set(ctrl_io);
    var result = pending.join();
    defer result.deinit();
    try std.testing.expectEqual(@as(u32, 1), result.success);
    try std.testing.expectEqual(@as(usize, 1), cleaned.load(.acquire));
}

test "SINK-03 LIFE-12 cancellation joins pending transition before state cleanup" {
    var h: Harness = .{};
    try h.init();
    defer h.deinit();

    const ctrl_io = h.io_topo.controlIo();
    var step_started: std.Io.Event = .unset;
    var step_proceed: std.Io.Event = .unset;
    var finish_started: std.Io.Event = .unset;
    var finish_proceed: std.Io.Event = .unset;
    var cleaned: std.atomic.Value(usize) = .init(0);

    const env: Env = .{
        .memory = h.memory,
        .work_region = WORK,
        .cleanup_region = CLEANUP,
        .io = h.io_topo,
        .frames = h.frames,
        .step_started = &step_started,
        .step_proceed = &step_proceed,
        .finish_started = &finish_started,
        .finish_proceed = &finish_proceed,
        .cleaned = &cleaned,
    };

    var pending = fx.runAsync(WORKER, &env, program);
    defer pending.deinit();
    step_started.waitUncancelable(ctrl_io);
    pending.request();
    step_proceed.set(ctrl_io);
    var result = pending.join();
    defer result.deinit();
    try std.testing.expect(result == .interrupted);
    try std.testing.expect(!finish_started.isSet());
    try std.testing.expectEqual(@as(usize, 1), cleaned.load(.acquire));
}
