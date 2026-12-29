const std = @import("std");
const fx = @import("effect");
const mem = fx.memory;

const META: mem.RegionId = mem.RegionId.named("metadata");
const WORK: mem.RegionId = mem.RegionId.named("work");
const CLEANUP: mem.RegionId = mem.RegionId.named("cleanup");
const CONTROL: fx.io.IoDomainId = fx.io.IoDomainId.named("control");

const io_plan = fx.io.comptimeIoPlan(1, .{
    .control = CONTROL,
    .domains = .{
        .{
            .id = CONTROL,
            .kind = .threaded,
            .capabilities = .{ .threaded = true, .control = true },
            .region = CLEANUP,
            .maximum_owned = 4,
        },
    },
});
const PrepIo = fx.io.PreparingIo(1, io_plan);
const IoTopo = fx.io.IoTopology(1, io_plan);

const E = enum { expected, cleanup };
const C = fx.dsl.streams.Control;

const META_BYTES = mem.demand.partitionBytes(true, 3, &.{});
const WORK_BYTES = mem.demand.partitionBytes(false, 3, &.{
    mem.FramePool(.work).storageSpec(2, @sizeOf(u64) * 4, @alignOf(u64)),
    mem.AllocationSpec.slice(u8, 8192, 16),
});
const CLEANUP_BYTES = mem.demand.partitionBytes(false, 3, &.{
    mem.FramePool(.cleanup).storageSpec(2, @sizeOf(fx.CleanupPool(E, 4)) + 128, 16),
    PrepIo.headerAllocationSpec(),
    PrepIo.taskPoolAllocationSpec(CONTROL),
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

const R = struct {
    memory: mem.Memory,
    work_region: mem.RegionId = WORK,
    cleanup_region: mem.RegionId = CLEANUP,
    io: IoTopo,
    frames: mem.RunFrames,
    count: u32,
    pulls: *usize,
    released: *usize,
};

const Harness = struct {
    backing: mem.StaticBacking(3, memory_plan) = .{},
    io_topo: IoTopo = undefined,
    memory: mem.Memory = undefined,
    frames: mem.RunFrames = undefined,

    fn init(self: *Harness) !void {
        var prep = try mem.PreparingMemory.prepareBorrowed(3, memory_plan, self.backing.slice());
        var prep_io = try PrepIo.prepare(&prep, .{});
        const work_frames = try prep.workFrames(WORK, 2, @sizeOf(u64) * 4, @alignOf(u64));
        const cleanup_frames = try prep.cleanupFrames(CLEANUP, 2, @sizeOf(fx.CleanupPool(E, 4)) + 128, 16);
        self.frames = .{ .work = work_frames, .cleanup = cleanup_frames };
        self.io_topo = prep_io.seal();
        self.memory = prep.seal();
    }

    fn deinit(self: *Harness) void {
        self.io_topo.deinit();
        self.memory.release();
    }

    fn env(self: *const Harness, count: u32, pulls: *usize, released: *usize) R {
        return .{
            .memory = self.memory,
            .work_region = WORK,
            .cleanup_region = CLEANUP,
            .io = self.io_topo,
            .frames = self.frames,
            .count = count,
            .pulls = pulls,
            .released = released,
        };
    }
};

const CountingRange = struct {
    current: u32,
    limit: u32,
    pulls: *usize,

    pub fn next(self: *CountingRange) ?u32 {
        self.pulls.* += 1;
        if (self.current >= self.limit) return null;
        self.current += 1;
        return self.current;
    }
};

const Fold = struct {
    fn initialize(_: *const R) u64 {
        return 0;
    }
    fn step(state: *u64, item: u32, _: *const R) C {
        state.* += item;
        return .proceed;
    }
    fn finish(state: *u64, _: *const R) u64 {
        return state.*;
    }
    fn cleanup(_: *u64, env: *const R) void {
        env.released.* += 1;
    }
};

test "SINK-01 SINK-04 SINK-05 COMP-03 inferred pure fold has fresh state and empty semantics" {
    var h: Harness = .{};
    try h.init();
    defer h.deinit();

    var pulls: usize = 0;
    var released: usize = 0;
    const env = h.env(4, &pulls, &released);
    const seed: CountingRange = .{ .current = 0, .limit = 4, .pulls = &pulls };
    const source = fx.dsl.streams.from(u32, E, R, CountingRange, &seed);
    const program = fx.dsl.streams.fold(&source, .{
        .initialize = Fold.initialize,
        .step = Fold.step,
        .finish = Fold.finish,
        .cleanup = Fold.cleanup,
    });
    comptime {
        if (@TypeOf(program) != fx.Effect(u64, E, R)) @compileError("fold must expose exact Effect");
    }
    for (0..2) |_| try std.testing.expectEqual(@as(u64, 10), fx.run(&env, program).success);

    const empty_src = fx.dsl.streams.empty(u32, E, R);
    const empty_prog = fx.dsl.streams.fold(&empty_src, .{
        .initialize = Fold.initialize,
        .step = Fold.step,
        .finish = Fold.finish,
        .cleanup = Fold.cleanup,
    });
    try std.testing.expectEqual(@as(u64, 0), fx.run(&env, empty_prog).success);
    try std.testing.expectEqual(@as(usize, 3), released);
}

test "SINK-04 fold early stop issues no additional pull" {
    var h: Harness = .{};
    try h.init();
    defer h.deinit();

    const Early = struct {
        fn step(state: *u64, item: u32, _: *const R) C {
            state.* += item;
            return .stop;
        }
    };
    var pulls: usize = 0;
    var released: usize = 0;
    const env = h.env(10, &pulls, &released);
    const seed: CountingRange = .{ .current = 0, .limit = 10, .pulls = &pulls };
    const source = fx.dsl.streams.from(u32, E, R, CountingRange, &seed);
    const program = fx.dsl.streams.fold(&source, .{
        .initialize = Fold.initialize,
        .step = Early.step,
        .finish = Fold.finish,
        .cleanup = Fold.cleanup,
    });
    try std.testing.expectEqual(@as(u64, 1), fx.run(&env, program).success);
    try std.testing.expectEqual(@as(usize, 1), pulls);
    try std.testing.expectEqual(@as(usize, 1), released);
}

test "SINK-06 LIFE-07 fold allocation rollback closes initialized state" {
    const Check = struct {
        fn run(allocator: std.mem.Allocator) !void {
            const backing = try allocator.alloc(u8, TOTAL_BYTES);
            defer allocator.free(backing);
            var prep = try mem.PreparingMemory.prepareBorrowed(3, memory_plan, backing);
            var prep_io = try PrepIo.prepare(&prep, .{});
            const work_frames = try prep.workFrames(WORK, 2, @sizeOf(u64) * 4, @alignOf(u64));
            const cleanup_frames = try prep.cleanupFrames(CLEANUP, 2, @sizeOf(fx.CleanupPool(E, 4)) + 128, 16);
            var io_topo = prep_io.seal();
            defer io_topo.deinit();
            var memory = prep.seal();
            defer memory.release();

            var pulls: usize = 0;
            var released: usize = 0;
            const env: R = .{
                .memory = memory,
                .work_region = WORK,
                .cleanup_region = CLEANUP,
                .io = io_topo,
                .frames = .{ .work = work_frames, .cleanup = cleanup_frames },
                .count = 3,
                .pulls = &pulls,
                .released = &released,
            };
            const seed: CountingRange = .{ .current = 0, .limit = 3, .pulls = &pulls };
            const source = fx.dsl.streams.from(u32, E, R, CountingRange, &seed);
            const program = fx.dsl.streams.fold(&source, .{
                .initialize = Fold.initialize,
                .step = Fold.step,
                .finish = Fold.finish,
                .cleanup = Fold.cleanup,
            });
            var result = fx.run(&env, program);
            defer result.deinit();
            if (result == .die and result.die.kind == .out_of_memory) return error.OutOfMemory;
            try std.testing.expectEqual(@as(u64, 6), result.success);
            try std.testing.expectEqual(@as(usize, 1), released);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Check.run, .{});
}

test "SINK-02 LIFE-11 effectful fold initialize step finish and cleanup run over sealed frames" {
    var h: Harness = .{};
    try h.init();
    defer h.deinit();

    const EffectFold = struct {
        fn initialize(_: *const R) fx.Effect(u64, E, R) {
            return fx.Effect(u64, E, R).succeed(100);
        }
        fn step(state: *u64, item: u32, _: *const R) fx.Effect(C, E, R) {
            state.* += item;
            return fx.Effect(C, E, R).succeed(.proceed);
        }
        fn finish(state: *u64, _: *const R) fx.Effect(u64, E, R) {
            return fx.Effect(u64, E, R).succeed(state.*);
        }
        fn cleanup(_: *u64, env: *const R) void {
            env.released.* += 1;
        }
    };
    var pulls: usize = 0;
    var released: usize = 0;
    const env = h.env(2, &pulls, &released);
    const seed: CountingRange = .{ .current = 0, .limit = 2, .pulls = &pulls };
    const source = fx.dsl.streams.from(u32, E, R, CountingRange, &seed);
    const program = fx.dsl.streams.fold(&source, .{
        .initialize = EffectFold.initialize,
        .step = EffectFold.step,
        .finish = EffectFold.finish,
        .cleanup = EffectFold.cleanup,
    });
    var result = fx.run(&env, program);
    defer result.deinit();
    try std.testing.expect(result == .success);
    try std.testing.expectEqual(@as(u64, 103), result.success);
    try std.testing.expectEqual(@as(usize, 1), released);
}

test "SINK-03 owning fold cleanup runs when finish callback fails" {
    var h: Harness = .{};
    try h.init();
    defer h.deinit();

    const FailingFinish = struct {
        fn initialize(_: *const R) fx.Effect(u64, E, R) {
            return fx.Effect(u64, E, R).succeed(1);
        }
        fn step(state: *u64, item: u32, _: *const R) fx.Effect(C, E, R) {
            state.* += item;
            return fx.Effect(C, E, R).succeed(.proceed);
        }
        fn finish(_: *u64, _: *const R) fx.Effect(u64, E, R) {
            return fx.Effect(u64, E, R).fail(.expected);
        }
        fn cleanup(_: *u64, env: *const R) void {
            env.released.* += 1;
        }
    };
    var pulls: usize = 0;
    var released: usize = 0;
    const env = h.env(2, &pulls, &released);
    const seed: CountingRange = .{ .current = 0, .limit = 2, .pulls = &pulls };
    const source = fx.dsl.streams.from(u32, E, R, CountingRange, &seed);
    const program = fx.dsl.streams.fold(&source, .{
        .initialize = FailingFinish.initialize,
        .step = FailingFinish.step,
        .finish = FailingFinish.finish,
        .cleanup = FailingFinish.cleanup,
    });
    var result = fx.run(&env, program);
    defer result.deinit();
    try std.testing.expect(result == .fail and result.fail == .expected);
    try std.testing.expectEqual(@as(usize, 1), released);
}
