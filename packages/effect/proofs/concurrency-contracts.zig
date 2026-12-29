const std = @import("std");
const fx = @import("effect");
const mem = fx.memory;

const META: mem.RegionId = mem.RegionId.named("cc_meta");
const WORK: mem.RegionId = mem.RegionId.named("cc_work");
const CLEANUP: mem.RegionId = mem.RegionId.named("cc_cleanup");
const ASYNC_DOMAIN: fx.io.IoDomainId = fx.io.IoDomainId.named("cc_async");
const CPU_DOMAIN: fx.io.IoDomainId = fx.io.IoDomainId.named("cc_cpu");
const CONTROL_DOMAIN: fx.io.IoDomainId = fx.io.IoDomainId.named("cc_control");

const E = enum { expected, cleanup };

const Barrier = struct {
    io: std.Io,
    required: usize,
    mutex: std.Io.Mutex = .init,
    arrived: usize = 0,
    ready: std.Io.Event = .unset,

    fn meet(self: *@This()) bool {
        self.mutex.lockUncancelable(self.io);
        self.arrived += 1;
        if (self.arrived == self.required) self.ready.set(self.io);
        self.mutex.unlock(self.io);
        self.ready.waitTimeout(self.io, .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } }) catch return false;
        return true;
    }
};

const cc_io_plan = fx.io.comptimeIoPlan(3, .{
    .control = CONTROL_DOMAIN,
    .domains = .{
        .{
            .id = ASYNC_DOMAIN,
            .kind = .threaded,
            .capabilities = .{ .threaded = true, .cpu_parallel = true, .blocking_safe = true },
            .region = WORK,
            .maximum_owned = 8,
        },
        .{
            .id = CPU_DOMAIN,
            .kind = .threaded,
            .capabilities = .{ .threaded = true, .cpu_parallel = true, .blocking_safe = true },
            .region = WORK,
            .maximum_owned = 8,
        },
        .{
            .id = CONTROL_DOMAIN,
            .kind = .threaded,
            .capabilities = .{ .threaded = true, .control = true },
            .region = CLEANUP,
            .maximum_owned = 4,
        },
    },
});
const PrepIo = fx.io.PreparingIo(3, cc_io_plan);
const IoTopo = fx.io.IoTopology(3, cc_io_plan);

const Env = struct {
    memory: mem.Memory,
    work_region: mem.RegionId,
    cleanup_region: mem.RegionId,
    io: IoTopo,
    cancellation: *fx.Cancellation,
    barrier: *Barrier,
    calls: *std.atomic.Value(usize),
};

const Id = std.Thread.Id;
const P = fx.Effect(Id, E, Env);
const Unit = fx.Effect(void, E, Env);

const meta_bytes = mem.demand.partitionBytes(true, 3, &.{});
const work_bytes = mem.demand.partitionBytes(false, 3, &.{
    PrepIo.taskPoolAllocationSpec(ASYNC_DOMAIN),
    PrepIo.taskPoolAllocationSpec(CPU_DOMAIN),
    mem.AllocationSpec.of(u64, 4096),
});
const cleanup_bytes = mem.demand.partitionBytes(false, 3, &.{
    PrepIo.headerAllocationSpec(),
    PrepIo.taskPoolAllocationSpec(CONTROL_DOMAIN),
    mem.AllocationSpec.of(u64, 2048),
});
const total_bytes = mem.demand.sumBytes(&.{ meta_bytes, work_bytes, cleanup_bytes });
const cc_mem_plan = mem.comptimePlan(3, .{
    .total = mem.Bytes.new(total_bytes),
    .policy = .bounded_allocation,
    .metadata_region = META,
    .partitions = .{
        .{ .id = META, .capacity = mem.Bytes.new(meta_bytes) },
        .{ .id = WORK, .capacity = mem.Bytes.new(work_bytes) },
        .{ .id = CLEANUP, .capacity = mem.Bytes.new(cleanup_bytes) },
    },
});
var cc_backing: mem.StaticBacking(3, cc_mem_plan) = .{};

const Harness = struct {
    memory: mem.Memory,
    io_topo: IoTopo,
    cancellation: fx.Cancellation = .{},
    calls: std.atomic.Value(usize) = .init(0),
    barrier: Barrier,

    fn init(required: usize) !Harness {
        var prep = try mem.PreparingMemory.prepareBorrowed(3, cc_mem_plan, cc_backing.slice());
        var prep_io = try PrepIo.prepare(&prep, .{});
        const io_topo = prep_io.seal();
        const memory = prep.seal();
        return .{
            .memory = memory,
            .io_topo = io_topo,
            .barrier = .{ .io = io_topo.controlIo(), .required = required },
        };
    }

    fn deinit(self: *Harness) void {
        self.io_topo.deinit();
        self.memory.release();
    }

    fn env(self: *Harness) Env {
        return .{
            .memory = self.memory,
            .work_region = WORK,
            .cleanup_region = CLEANUP,
            .io = self.io_topo,
            .cancellation = &self.cancellation,
            .barrier = &self.barrier,
            .calls = &self.calls,
        };
    }
};

fn contestant(env: *const Env) fx.Exit(Id, E) {
    return if (env.barrier.meet())
        .{ .success = std.Thread.getCurrentId() }
    else
        .{ .die = fx.Defect.init(.explicit, "synchronous barrier timed out") };
}

test "four synchronous bodies execute on four distinct consumer workers" {
    var harness = try Harness.init(4);
    defer harness.deinit();
    const env = harness.env();
    const leaf = comptime P.fromOutcome(contestant);
    const jobs = [_]P{ leaf, leaf, leaf, leaf };
    var handle = fx.runAsync(CONTROL_DOMAIN, &env, P.allConcurrent(ASYNC_DOMAIN, jobs.len, @as([]const P, &jobs)));
    defer handle.deinit();
    var result = handle.join();
    defer result.deinit();
    try std.testing.expect(result == .success);
    try std.testing.expectEqual(jobs.len, harness.barrier.arrived);
    for (result.success.items, 0..) |id, index| {
        for (result.success.items[0..index]) |other| try std.testing.expect(id != other);
    }
    try std.testing.expectEqual(@as(usize, 0), harness.io_topo.taskPoolUsage(ASYNC_DOMAIN).active);
}

test "two synchronous race competitors both cross the independent worker barrier" {
    var harness = try Harness.init(2);
    defer harness.deinit();
    const env = harness.env();
    const race = comptime P.fromOutcome(contestant).race(ASYNC_DOMAIN, P.fromOutcome(contestant));
    var handle = fx.runAsync(CONTROL_DOMAIN, &env, race);
    defer handle.deinit();
    var result = handle.join();
    defer result.deinit();
    try std.testing.expect(result == .success);
    try std.testing.expectEqual(@as(usize, 2), harness.barrier.arrived);
    try std.testing.expectEqual(@as(usize, 0), harness.io_topo.taskPoolUsage(ASYNC_DOMAIN).active);
}

test "nested saturated CPU admission rejects without starting a child or deadlocking" {
    const single_io_plan = comptime fx.io.comptimeIoPlan(2, .{
        .control = CONTROL_DOMAIN,
        .domains = .{
            .{
                .id = CPU_DOMAIN,
                .kind = .threaded,
                .capabilities = .{ .threaded = true, .cpu_parallel = true },
                .region = WORK,
                .maximum_owned = 1,
            },
            .{
                .id = CONTROL_DOMAIN,
                .kind = .threaded,
                .capabilities = .{ .threaded = true, .control = true },
                .region = CLEANUP,
                .maximum_owned = 1,
            },
        },
    });
    const SinglePrepIo = fx.io.PreparingIo(2, single_io_plan);
    const SingleTopo = fx.io.IoTopology(2, single_io_plan);
    const SingleEnv = struct {
        memory: mem.Memory,
        work_region: mem.RegionId,
        cleanup_region: mem.RegionId,
        io: SingleTopo,
        calls: *std.atomic.Value(usize),
    };
    const SingleP = fx.Effect(Id, E, SingleEnv);

    const s_meta = comptime mem.demand.partitionBytes(true, 3, &.{});
    const s_work = comptime mem.demand.partitionBytes(false, 3, &.{
        SinglePrepIo.taskPoolAllocationSpec(CPU_DOMAIN),
    });
    const s_cleanup = comptime mem.demand.partitionBytes(false, 3, &.{
        SinglePrepIo.headerAllocationSpec(),
        SinglePrepIo.taskPoolAllocationSpec(CONTROL_DOMAIN),
    });
    const s_plan = comptime mem.comptimePlan(3, .{
        .total = mem.Bytes.new(mem.demand.sumBytes(&.{ s_meta, s_work, s_cleanup })),
        .policy = .bounded_allocation,
        .metadata_region = META,
        .partitions = .{
            .{ .id = META, .capacity = mem.Bytes.new(s_meta) },
            .{ .id = WORK, .capacity = mem.Bytes.new(s_work) },
            .{ .id = CLEANUP, .capacity = mem.Bytes.new(s_cleanup) },
        },
    });
    var s_backing: mem.StaticBacking(3, s_plan) = .{};
    var prep = try mem.PreparingMemory.prepareBorrowed(3, s_plan, s_backing.slice());
    var prep_io = try SinglePrepIo.prepare(&prep, .{});
    var topo = prep_io.seal();
    defer topo.deinit();
    var memory = prep.seal();
    defer memory.release();

    var calls: std.atomic.Value(usize) = .init(0);
    const env: SingleEnv = .{
        .memory = memory,
        .work_region = WORK,
        .cleanup_region = CLEANUP,
        .io = topo,
        .calls = &calls,
    };
    const F = struct {
        fn inner(environment: *const SingleEnv, _: ?*const fx.Cancellation) fx.Exit(Id, E) {
            _ = environment.calls.fetchAdd(1, .monotonic);
            return .{ .success = std.Thread.getCurrentId() };
        }
        fn outer(environment: *const SingleEnv, _: ?*const fx.Cancellation) fx.Exit(Id, E) {
            const nested = comptime SingleP.onCpu(CPU_DOMAIN, inner);
            return fx.run(environment, nested);
        }
    };
    const root = comptime SingleP.onCpu(CPU_DOMAIN, F.outer);
    var result = fx.run(&env, root);
    defer result.deinit();
    try std.testing.expect(result == .die);
    try std.testing.expectEqual(fx.Defect.Kind.provider_unavailable, result.die.kind);
    try std.testing.expectEqual(@as(usize, 0), calls.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), topo.taskPoolUsage(CPU_DOMAIN).active);
}

fn failAfterBarrier(environment: *const Env) fx.Exit(Id, E) {
    if (!environment.barrier.meet()) return .{ .die = fx.Defect.init(.explicit, "failing racer did not reach barrier") };
    return .{ .fail = .expected };
}

fn waitForCancellation(_: *const void, environment: *const Env, token: ?*const fx.Cancellation) fx.Exit(Id, E) {
    if (!environment.barrier.meet()) return .{ .die = fx.Defect.init(.explicit, "losing racer did not reach barrier") };
    const Wait = struct {
        io: std.Io,
        event: std.Io.Event = .unset,
        fn wake(data: *anyopaque) void {
            const wait: *@This() = @ptrCast(@alignCast(data));
            wait.event.set(wait.io);
        }
    };
    var wait: Wait = .{ .io = environment.io.controlIo() };
    var registration: fx.Cancellation.Registration = undefined;
    @constCast(token.?).register(&registration, @ptrCast(&wait), Wait.wake);
    defer registration.unregister();
    wait.event.waitUncancelable(environment.io.controlIo());
    _ = environment.calls.fetchAdd(1, .monotonic);
    return .interrupted;
}

fn losingBody(_: void) P {
    return P.fromCancellableBorrowed(void, &{}, waitForCancellation);
}

fn losingRelease(_: void, _: fx.PrimaryOutcome(E)) Unit {
    return Unit.fail(.cleanup);
}

test "race failure wins and publishes only after retaining loser cleanup" {
    var harness = try Harness.init(2);
    defer harness.deinit();
    const env = harness.env();
    const loser = comptime Unit.succeed({}).acquireRelease(losingBody, losingRelease);
    const race = comptime P.fromOutcome(failAfterBarrier).race(ASYNC_DOMAIN, loser);
    var handle = fx.runAsync(CONTROL_DOMAIN, &env, race);
    defer handle.deinit();
    var result = handle.join();
    defer result.deinit();
    try std.testing.expect(result == .finalization_failed);
    try std.testing.expectEqual(E.expected, result.finalization_failed.primary.failed);
    try std.testing.expectEqual(E.cleanup, result.finalization_failed.first.release_failure);
    try std.testing.expect(result.finalization_failed.rest == null);
    try std.testing.expectEqual(@as(usize, 1), harness.calls.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), harness.io_topo.taskPoolUsage(ASYNC_DOMAIN).active);
}

test "bounded traversal claims the next item when either worker completes and preserves fifty input positions" {
    var harness = try Harness.init(2);
    defer harness.deinit();
    const env = harness.env();
    const Traversal = struct {
        callbacks: std.atomic.Value(usize) = .init(0),
        active: std.atomic.Value(usize) = .init(0),
        peak: std.atomic.Value(usize) = .init(0),
        third: std.Io.Event = .unset,
    };
    const Work = struct { index: usize, state: *Traversal };
    const Number = fx.Effect(usize, E, Env);
    const F = struct {
        fn transform(work: *const Work) Number {
            _ = work.state.callbacks.fetchAdd(1, .acq_rel);
            return Number.fromCancellableBorrowed(Work, work, execute);
        }
        fn execute(work: *const Work, environment: *const Env, _: ?*const fx.Cancellation) fx.Exit(usize, E) {
            const state = work.state;
            const active = state.active.fetchAdd(1, .acq_rel) + 1;
            defer _ = state.active.fetchSub(1, .acq_rel);
            var peak = state.peak.load(.acquire);
            while (peak < active) {
                if (state.peak.cmpxchgWeak(peak, active, .acq_rel, .acquire)) |changed| peak = changed else break;
            }
            const io = environment.io.io(CPU_DOMAIN);
            if (work.index == 0) state.third.waitTimeout(io, .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } }) catch return .{ .die = fx.Defect.init(.explicit, "traversal waited for a whole batch before advancing") };
            if (work.index == 2) state.third.set(io);
            return .{ .success = work.index };
        }
    };
    var state: Traversal = .{};
    var work: [50]Work = undefined;
    var pointers: [work.len]*const Work = undefined;
    for (&work, &pointers, 0..) |*item, *pointer, index| {
        item.* = .{ .index = index, .state = &state };
        pointer.* = item;
    }
    const program = Number.forEachConcurrent(CPU_DOMAIN, *const Work, 2, &pointers, F.transform);
    try std.testing.expectEqual(@as(usize, 0), state.callbacks.load(.acquire));
    var running = fx.runAsync(CONTROL_DOMAIN, &env, program);
    defer running.deinit();
    var result = running.join();
    defer result.deinit();
    try std.testing.expect(result == .success);
    for (result.success.items, 0..) |value, expected| try std.testing.expectEqual(expected, value);
    try std.testing.expectEqual(work.len, state.callbacks.load(.acquire));
    try std.testing.expectEqual(@as(usize, 2), state.peak.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), state.active.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), harness.io_topo.taskPoolUsage(CPU_DOMAIN).active);
}
