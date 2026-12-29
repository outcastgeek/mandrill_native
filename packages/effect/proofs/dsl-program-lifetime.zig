const std = @import("std");
const fx = @import("effect");
const mem = fx.memory;
const p = fx.dsl.program;

const E = enum { body };
const META: mem.RegionId = mem.RegionId.named("meta");
const WORK: mem.RegionId = mem.RegionId.named("work");
const CLEANUP: mem.RegionId = mem.RegionId.named("cleanup");
const CONTROL: fx.io.IoDomainId = fx.io.IoDomainId.named("control");

const io_plan = fx.io.comptimeIoPlan(1, .{
    .control = CONTROL,
    .domains = .{.{
        .id = CONTROL,
        .kind = .threaded,
        .capabilities = .{ .threaded = true, .control = true },
        .region = CLEANUP,
        .maximum_owned = 4,
    }},
});
const PrepIo = fx.io.PreparingIo(1, io_plan);
const IoTopo = fx.io.IoTopology(1, io_plan);

const Gate = struct {
    io: std.Io,
    started: std.Io.Event = .unset,
    proceed: std.Io.Event = .unset,
    cancelled: std.atomic.Value(bool) = .init(false),
    joined: std.atomic.Value(bool) = .init(false),
    result: fx.Exit(void, E),

    fn wait(self: *Gate, tok: ?*const fx.Cancellation) fx.Exit(void, E) {
        self.started.set(self.io);
        self.proceed.waitUncancelable(self.io);
        self.joined.store(true, .release);
        if (tok) |t| if (t.isRequested()) {
            self.cancelled.store(true, .release);
            return .interrupted;
        };
        return self.result;
    }
};

const Mode = enum { normal, failure, defect, interrupted, pending };
const Counts = struct {
    acquired: usize = 0,
    released: usize = 0,
    active: usize = 0,
    finished: usize = 0,
    state_tokens: usize = 0,
    state_created: usize = 0,
};

const Env = struct {
    memory: mem.Memory,
    io: IoTopo,
    work_region: mem.RegionId = WORK,
    cleanup_region: mem.RegionId = CLEANUP,
    counts: *Counts,
    mode: Mode = .normal,
    gate: ?*Gate = null,
};

const META_BYTES = mem.demand.partitionBytes(true, 3, &.{});
const WORK_BYTES = mem.demand.partitionBytes(false, 3, &.{
    mem.AllocationSpec.of(u64, 256),
});
const CLEANUP_BYTES = mem.demand.partitionBytes(false, 3, &.{
    PrepIo.headerAllocationSpec(),
    PrepIo.taskPoolAllocationSpec(CONTROL),
    mem.AllocationSpec.of(u64, 64),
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

const Lease = struct { iteration: u32, allocator: std.mem.Allocator };
const Unit = fx.Effect(void, E, Env);

const IterationSteps = struct {
    fn acquire(ctx: anytype) fx.Effect(*Lease, E, Env) {
        return fx.Effect(*Lease, E, Env).fromBorrowed(u32, ctx.inputs, struct {
            fn run(iter: *const u32, env: *const Env) fx.Exit(*Lease, E) {
                std.debug.assert(env.counts.active == 0);
                const alloc = env.memory.allocator(WORK) catch return .{ .die = fx.Defect.out_of_memory("work region unavailable") };
                const lease = alloc.create(Lease) catch return .{ .die = fx.Defect.out_of_memory("lease allocation failed") };
                lease.* = .{ .iteration = iter.*, .allocator = alloc };
                std.debug.assert(lease.iteration == env.counts.acquired);
                env.counts.acquired += 1;
                env.counts.active += 1;
                return .{ .success = lease };
            }
        }.run);
    }

    fn use(ctx: anytype) Unit {
        const lease = ctx.lease.value;
        std.debug.assert(lease.iteration == ctx.inputs.* and ctx.env.counts.active == 1);
        if (lease.iteration != 1) return Unit.succeed({});
        return switch (ctx.env.mode) {
            .normal => Unit.succeed({}),
            .failure => Unit.fail(.body),
            .defect => Unit.die(fx.Defect.init(.explicit, "loop iteration")),
            .interrupted => Unit.interrupted(),
            .pending => Unit.fromAsync(struct {
                fn wait(current: *const Env, tok: ?*const fx.Cancellation) fx.Exit(void, E) {
                    return current.gate.?.wait(tok);
                }
            }.wait),
        };
    }

    fn release(lease: *Lease) Unit {
        return Unit.fromBorrowed(Lease, lease, struct {
            fn close(current: *const Lease, env: *const Env) fx.Exit(void, E) {
                std.debug.assert(env.counts.active == 1 and current.iteration == env.counts.released);
                if (env.mode == .pending and current.iteration == 1) {
                    std.debug.assert(env.gate.?.joined.load(.acquire));
                }
                env.counts.active -= 1;
                env.counts.released += 1;
                current.allocator.destroy(@constCast(current));
                return .{ .success = {} };
            }
        }.close);
    }
};

const IterationProgram = p.compile(u32, E, Env, .{
    p.resource("lease", .{ .acquire = IterationSteps.acquire, .release = IterationSteps.release }),
    p.effect("body", .{ .run = IterationSteps.use }),
});

fn runIterations(env: *const Env) fx.Exit(u32, E) {
    var i: u32 = 0;
    while (i < 3) : (i += 1) {
        std.debug.assert(env.counts.active == 0 and env.counts.acquired == env.counts.released);
        var exit = IterationProgram.run(env, &i);
        switch (exit) {
            .success => exit.deinit(),
            .fail => |err| return .{ .fail = err },
            .die => |defect| return .{ .die = defect },
            .interrupted => return .interrupted,
            .finalization_failed => |fin| return .{ .finalization_failed = fin },
        }
    }
    std.debug.assert(env.counts.active == 0);
    env.counts.finished += 1;
    return .{ .success = i };
}

test "PROG-03 LIFE-10 each structured iteration owns a fresh lexical resource and releases it before the next" {
    inline for (.{ Mode.normal, Mode.failure, Mode.defect, Mode.interrupted }) |mode| {
        var backing: mem.StaticBacking(3, memory_plan) = .{};
        var prep = try mem.PreparingMemory.prepareBorrowed(3, memory_plan, backing.slice());
        var prep_io = try PrepIo.prepare(&prep, .{});
        var io_topo = prep_io.seal();
        defer io_topo.deinit();
        var memory = prep.seal();
        defer memory.release();

        var counts: Counts = .{};
        const env: Env = .{ .memory = memory, .io = io_topo, .counts = &counts, .mode = mode };
        var result = runIterations(&env);
        defer result.deinit();
        switch (mode) {
            .normal => try std.testing.expectEqual(@as(u32, 3), result.success),
            .failure => try std.testing.expectEqual(E.body, result.fail),
            .defect => try std.testing.expect(result == .die),
            .interrupted => try std.testing.expect(result == .interrupted),
            else => unreachable,
        }
        try std.testing.expectEqual(@as(usize, if (mode == .normal) 3 else 2), counts.acquired);
        try std.testing.expectEqual(counts.acquired, counts.released);
        try std.testing.expectEqual(@as(usize, 0), counts.active);
        try std.testing.expectEqual(@as(usize, if (mode == .normal) 1 else 0), counts.finished);
        try std.testing.expectEqual(@as(usize, 0), (try memory.usage(WORK)).active_allocations);
    }
}

test "PROG-03 LIFE-12 async owner destruction joins a suspended iteration before releasing its acquired resource" {
    var backing: mem.StaticBacking(3, memory_plan) = .{};
    var prep = try mem.PreparingMemory.prepareBorrowed(3, memory_plan, backing.slice());
    var prep_io = try PrepIo.prepare(&prep, .{});
    var io_topo = prep_io.seal();
    defer io_topo.deinit();
    var memory = prep.seal();
    defer memory.release();

    var counts: Counts = .{};
    var gate: Gate = .{ .io = io_topo.controlIo(), .result = .{ .success = {} } };
    const env: Env = .{ .memory = memory, .io = io_topo, .counts = &counts, .mode = .pending, .gate = &gate };

    const iter0: u32 = 0;
    var exit0 = IterationProgram.run(&env, &iter0);
    try std.testing.expect(exit0 == .success);
    exit0.deinit();

    const iter1: u32 = 1;
    var pending = fx.runAsync(CONTROL, &env, IterationProgram.toEffect(&iter1));
    gate.started.waitUncancelable(io_topo.controlIo());
    try std.testing.expectEqual(@as(usize, 2), counts.acquired);
    try std.testing.expectEqual(@as(usize, 1), counts.released);
    try std.testing.expectEqual(@as(usize, 1), counts.active);
    pending.request();
    gate.proceed.set(io_topo.controlIo());
    pending.deinit();
    try std.testing.expect(gate.joined.load(.acquire));
    try std.testing.expectEqual(@as(usize, 2), counts.released);
    try std.testing.expectEqual(@as(usize, 0), counts.active);
    try std.testing.expectEqual(@as(usize, 0), counts.finished);
}

test "PROG-01 PROG-03 CAP-08 compiled programs transfer owning native and Effect results cleanly" {
    const Token = struct {
        pub const effect_owned_payload = true;
        pub const effect_output_owner_witness = true;
        counts: *Counts,
        pub fn deinit(self: *@This()) void {
            self.counts.state_tokens -= 1;
        }
    };
    const State = struct { token: Token, number: u32 };
    const Ops = struct {
        fn initNative(ctx: anytype) State {
            ctx.env.counts.state_tokens += 1;
            ctx.env.counts.state_created += 1;
            return .{ .token = .{ .counts = ctx.env.counts }, .number = 41 };
        }
        fn initEffect(_: anytype) fx.Effect(State, E, Env) {
            return fx.Effect(State, E, Env).fromOutcome(struct {
                fn create(current: *const Env) fx.Exit(State, E) {
                    current.counts.state_tokens += 1;
                    current.counts.state_created += 1;
                    return .{ .success = .{ .token = .{ .counts = current.counts }, .number = 41 } };
                }
            }.create);
        }
        fn plainNumber(ctx: anytype) u32 {
            return ctx.owned.number;
        }
        fn effectNumber(ctx: anytype) fx.Effect(u32, E, Env) {
            return fx.Effect(u32, E, Env).succeed(ctx.owned.number);
        }
    };

    const NativeOwned = p.compile(void, E, Env, .{p.native("owned", .{ .run = Ops.initNative })});
    const NativeProjected = p.compile(void, E, Env, .{
        p.native("owned", .{ .run = Ops.initNative }),
        p.native("number", .{ .run = Ops.plainNumber }),
    });
    const EffectOwned = p.compile(void, E, Env, .{p.effect("owned", .{ .run = Ops.initEffect })});
    const EffectProjected = p.compile(void, E, Env, .{
        p.effect("owned", .{ .run = Ops.initEffect }),
        p.effect("number", .{ .run = Ops.effectNumber }),
    });

    var backing: mem.StaticBacking(3, memory_plan) = .{};
    var prep = try mem.PreparingMemory.prepareBorrowed(3, memory_plan, backing.slice());
    var prep_io = try PrepIo.prepare(&prep, .{});
    var io_topo = prep_io.seal();
    defer io_topo.deinit();
    var memory = prep.seal();
    defer memory.release();

    var counts: Counts = .{};
    const env: Env = .{ .memory = memory, .io = io_topo, .counts = &counts };
    const input: void = {};

    var r1 = NativeOwned.run(&env, &input);
    try std.testing.expectEqual(@as(u32, 41), r1.success.number);
    try std.testing.expectEqual(@as(usize, 1), counts.state_tokens);
    r1.deinit();
    try std.testing.expectEqual(@as(usize, 0), counts.state_tokens);

    var r2 = NativeProjected.run(&env, &input);
    try std.testing.expectEqual(@as(u32, 41), r2.success);
    r2.deinit();
    try std.testing.expectEqual(@as(usize, 0), counts.state_tokens);

    var r3 = EffectOwned.run(&env, &input);
    try std.testing.expectEqual(@as(u32, 41), r3.success.number);
    try std.testing.expectEqual(@as(usize, 1), counts.state_tokens);
    r3.deinit();
    try std.testing.expectEqual(@as(usize, 0), counts.state_tokens);

    var r4 = EffectProjected.run(&env, &input);
    try std.testing.expectEqual(@as(u32, 41), r4.success);
    r4.deinit();
    try std.testing.expectEqual(@as(usize, 0), counts.state_tokens);
}

test "PROG-01 PROG-04 LIFE-01 ordinary owning Effect binding cancellation cleans initialized slots before later work" {
    const R = struct {
        memory: mem.Memory,
        io: IoTopo,
        work_region: mem.RegionId = WORK,
        cleanup_region: mem.RegionId = CLEANUP,
        cancellation: *fx.Cancellation,
        live: *usize,
        later: *usize,
    };
    const Token = struct {
        pub const effect_owned_payload = true;
        pub const effect_output_owner_witness = true;
        live: *usize,
        pub fn deinit(self: *@This()) void {
            self.live.* -= 1;
        }
    };
    const S = struct { token: Token, number: u32 };
    const Functions = struct {
        fn source(_: anytype) fx.Effect(S, E, R) {
            return fx.Effect(S, E, R).fromOutcome(struct {
                fn create(env: *const R) fx.Exit(S, E) {
                    env.live.* += 1;
                    env.cancellation.request();
                    return .{ .success = .{ .token = .{ .live = env.live }, .number = 41 } };
                }
            }.create);
        }
        fn later(ctx: anytype) fx.Effect(u32, E, R) {
            ctx.env.later.* += 1;
            return fx.Effect(u32, E, R).succeed(99);
        }
    };
    const Final = p.compile(void, E, R, .{p.effect("owned", .{ .run = Functions.source })});
    const Projected = p.compile(void, E, R, .{
        p.effect("owned", .{ .run = Functions.source }),
        p.effect("later", .{ .run = Functions.later }),
    });

    var backing: mem.StaticBacking(3, memory_plan) = .{};
    var prep = try mem.PreparingMemory.prepareBorrowed(3, memory_plan, backing.slice());
    var prep_io = try PrepIo.prepare(&prep, .{});
    var io_topo = prep_io.seal();
    defer io_topo.deinit();
    var memory = prep.seal();
    defer memory.release();

    const input: void = {};
    inline for (.{ Final, Projected }) |Program| {
        var live: usize = 0;
        var later: usize = 0;
        var cancellation: fx.Cancellation = .{};
        const env: R = .{ .memory = memory, .io = io_topo, .cancellation = &cancellation, .live = &live, .later = &later };
        var result = Program.run(&env, &input);
        try std.testing.expect(result == .interrupted);
        result.deinit();
        try std.testing.expectEqual(@as(usize, 0), live);
        try std.testing.expectEqual(@as(usize, 0), later);
    }
}
