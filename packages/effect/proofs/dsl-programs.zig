const std = @import("std");
const fx = @import("effect");
const mem = fx.memory;
const program = fx.dsl.program;

const E = enum { expected };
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

const Env = struct {
    memory: mem.Memory,
    io: IoTopo,
    work_region: mem.RegionId = WORK,
    cleanup_region: mem.RegionId = CLEANUP,
    input: u32,
    releases: *usize,
};

const META_BYTES = mem.demand.partitionBytes(true, 3, &.{});
const WORK_BYTES = mem.demand.partitionBytes(false, 3, &.{
    mem.AllocationSpec.of(u64, 128),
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

const A = struct {
    fn first(ctx: anytype) fx.Effect(u32, E, Env) {
        return fx.Effect(u32, E, Env).succeed(ctx.env.input);
    }
    fn second(ctx: anytype) fx.Effect(u64, E, Env) {
        return fx.Effect(u64, E, Env).succeed(@as(u64, ctx.a) + 1);
    }
    fn last(ctx: anytype) fx.Effect(u64, E, Env) {
        return fx.Effect(u64, E, Env).succeed(@as(u64, ctx.a) + ctx.b);
    }
};

const BasicProgram = program.compile(void, E, Env, .{
    program.effect("a", .{ .run = A.first }),
    program.effect("b", .{ .run = A.second }),
    program.effect("answer", .{ .run = A.last }),
});

test "PROG-01 PROG-05 PROG-08 INF-11 COMP-01 named bindings generate overlapped per-run frame" {
    var backing: mem.StaticBacking(3, memory_plan) = .{};
    var prep = try mem.PreparingMemory.prepareBorrowed(3, memory_plan, backing.slice());
    var prep_io = try PrepIo.prepare(&prep, .{});
    var io_topo = prep_io.seal();
    defer io_topo.deinit();
    var memory = prep.seal();
    defer memory.release();

    var releases: usize = 0;
    var env: Env = .{ .memory = memory, .io = io_topo, .input = 7, .releases = &releases };
    const input: void = {};
    const described = BasicProgram.toEffect(&input);
    comptime {
        if (@TypeOf(described) != fx.Effect(u64, E, Env)) @compileError("program must be exact Effect");
    }
    try std.testing.expectEqual(@as(u64, 15), fx.run(&env, described).success);
    env.input = 11;
    try std.testing.expectEqual(@as(u64, 23), fx.run(&env, described).success);
}

const Resource = struct { allocator: std.mem.Allocator, value: u32, releases: *usize };
const ResourceSteps = struct {
    fn acquire(ctx: anytype) fx.Effect(*Resource, E, Env) {
        return fx.Dsl(E, Env).outcomeBorrowed(&ctx.a, struct {
            fn allocate(input: *const u32, current: *const Env) fx.Exit(*Resource, E) {
                const alloc = current.memory.allocator(WORK) catch return .{ .die = fx.Defect.out_of_memory("work region unavailable") };
                const resource = alloc.create(Resource) catch return .{ .die = fx.Defect.out_of_memory("resource allocation failed") };
                resource.* = .{ .allocator = alloc, .value = input.* * 2, .releases = current.releases };
                return .{ .success = resource };
            }
        }.allocate);
    }

    fn release(resource: *Resource) fx.Effect(void, E, Env) {
        return fx.Effect(void, E, Env).fromBorrowed(Resource, resource, struct {
            fn finish(input: *const Resource, _: *const Env) fx.Exit(void, E) {
                input.releases.* += 1;
                input.allocator.destroy(@constCast(input));
                return .{ .success = {} };
            }
        }.finish);
    }

    fn choose(ctx: anytype) fx.Effect(u64, E, Env) {
        if (ctx.env.input % 2 == 1) {
            return fx.Effect(u64, E, Env).succeed(@as(u64, ctx.a) + ctx.b + ctx.resource.value.value);
        }
        return fx.Effect(u64, E, Env).fail(.expected);
    }
};

const ScopedProgram = program.compile(void, E, Env, .{
    program.effect("a", .{ .run = A.first }),
    program.effect("b", .{ .run = A.second }),
    program.resource("resource", .{ .acquire = ResourceSteps.acquire, .release = ResourceSteps.release }),
    program.effect("answer", .{ .run = ResourceSteps.choose }),
});

test "PROG-01 PROG-02 RES-01 lexical resource runs release on both success and failure paths" {
    var backing: mem.StaticBacking(3, memory_plan) = .{};
    var prep = try mem.PreparingMemory.prepareBorrowed(3, memory_plan, backing.slice());
    var prep_io = try PrepIo.prepare(&prep, .{});
    var io_topo = prep_io.seal();
    defer io_topo.deinit();
    var memory = prep.seal();
    defer memory.release();

    var releases: usize = 0;
    var env: Env = .{ .memory = memory, .io = io_topo, .input = 7, .releases = &releases };
    const input: void = {};
    try std.testing.expectEqual(@as(usize, 0), releases);
    try std.testing.expectEqual(@as(u64, 29), ScopedProgram.run(&env, &input).success);
    try std.testing.expectEqual(@as(usize, 1), releases);
    env.input = 8;
    try std.testing.expect(ScopedProgram.run(&env, &input) == .fail);
    try std.testing.expectEqual(@as(usize, 2), releases);
    try std.testing.expectEqual(@as(usize, 0), (try memory.usage(WORK)).active_allocations);
}

const CancelEnv = struct {
    memory: mem.Memory,
    io: IoTopo,
    work_region: mem.RegionId = WORK,
    cleanup_region: mem.RegionId = CLEANUP,
    cancellation: *fx.Cancellation,
    called: *usize,
    released: *usize,
};
const NativeOwned = struct {
    pub const effect_owned_payload = true;
    released: *usize,
    pub fn deinit(self: *@This()) void {
        self.released.* += 1;
    }
};

test "PROG-03 LIFE-01 native binding cancellation skips later work and releases initialized owning slots" {
    const N = struct {
        fn first(ctx: anytype) NativeOwned {
            ctx.env.cancellation.request();
            return .{ .released = ctx.env.released };
        }
        fn later(ctx: anytype) u32 {
            ctx.env.called.* += 1;
            return 1;
        }
    };
    const CancelProgram = program.compile(void, E, CancelEnv, .{
        program.native("first", .{ .run = N.first }),
        program.native("later", .{ .run = N.later }),
    });

    var backing: mem.StaticBacking(3, memory_plan) = .{};
    var prep = try mem.PreparingMemory.prepareBorrowed(3, memory_plan, backing.slice());
    var prep_io = try PrepIo.prepare(&prep, .{});
    var io_topo = prep_io.seal();
    defer io_topo.deinit();
    var memory = prep.seal();
    defer memory.release();

    var cancellation: fx.Cancellation = .{};
    var called: usize = 0;
    var released: usize = 0;
    const env: CancelEnv = .{ .memory = memory, .io = io_topo, .cancellation = &cancellation, .called = &called, .released = &released };
    const input: void = {};
    try std.testing.expect(CancelProgram.run(&env, &input) == .interrupted);
    try std.testing.expectEqual(@as(usize, 0), called);
    try std.testing.expectEqual(@as(usize, 1), released);
}

const Gate = struct {
    io: std.Io,
    started: std.Io.Event = .unset,
    proceed: std.Io.Event = .unset,
    joined: std.atomic.Value(bool) = .init(false),
    result: fx.Exit(u32, E),

    fn wait(self: *Gate, tok: ?*const fx.Cancellation) fx.Exit(u32, E) {
        self.started.set(self.io);
        self.proceed.waitUncancelable(self.io);
        self.joined.store(true, .release);
        if (tok) |t| if (t.isRequested()) return .interrupted;
        return self.result;
    }
};

const PendingInput = struct {
    bytes: []const u8,
};

const PendingEnv = struct {
    memory: mem.Memory,
    io: IoTopo,
    work_region: mem.RegionId = WORK,
    cleanup_region: mem.RegionId = CLEANUP,
    gate: *Gate,
    disposed: *usize,
};

const PendingProgram = program.compile(PendingInput, E, PendingEnv, .{
    program.effect("pending", .{ .run = struct {
        fn run(ctx: anytype) fx.Effect(u32, E, PendingEnv) {
            std.debug.assert(ctx.env.disposed.* == 0 and std.mem.eql(u8, ctx.inputs.bytes, "stable"));
            return fx.Effect(u32, E, PendingEnv).fromAsync(struct {
                fn start(current: *const PendingEnv, tok: ?*const fx.Cancellation) fx.Exit(u32, E) {
                    return current.gate.wait(tok);
                }
            }.start);
        }
    }.run }),
    program.effect("result", .{ .run = struct {
        fn run(ctx: anytype) fx.Effect(u32, E, PendingEnv) {
            std.debug.assert(std.mem.eql(u8, ctx.inputs.bytes, "stable"));
            return fx.Effect(u32, E, PendingEnv).succeed(ctx.pending + @as(u32, @intCast(ctx.inputs.bytes.len)));
        }
    }.run }),
});

test "CAP-01 CAP-02 LIFE-05 PROG-05 compiled program inputs remain live through pending resume and cancellation" {
    for ([_]bool{ false, true }) |cancel| {
        var backing: mem.StaticBacking(3, memory_plan) = .{};
        var prep = try mem.PreparingMemory.prepareBorrowed(3, memory_plan, backing.slice());
        var prep_io = try PrepIo.prepare(&prep, .{});
        var io_topo = prep_io.seal();
        defer io_topo.deinit();
        var memory = prep.seal();
        defer memory.release();

        var gate: Gate = .{ .io = io_topo.controlIo(), .result = .{ .success = 10 } };
        var disposed: usize = 0;
        const env: PendingEnv = .{ .memory = memory, .io = io_topo, .gate = &gate, .disposed = &disposed };
        const input: PendingInput = .{ .bytes = "stable" };
        var pending = fx.runAsync(CONTROL, &env, PendingProgram.toEffect(&input));
        gate.started.waitUncancelable(io_topo.controlIo());
        try std.testing.expectEqual(@as(usize, 0), disposed);
        if (cancel) pending.request();
        gate.proceed.set(io_topo.controlIo());
        var result = pending.join();
        defer result.deinit();
        if (cancel) try std.testing.expect(result == .interrupted) else try std.testing.expectEqual(@as(u32, 16), result.success);
        pending.deinit();
        try std.testing.expect(gate.joined.load(.acquire));
    }
}

test "CAP-02 PROG-08 runFramed executes compiled program over role-separated FramePools" {
    const FrameT = ScopedProgram.Frame;

    const framed_work_bytes = comptime mem.demand.partitionBytes(false, 3, &.{
        mem.FramePool(.work).storageSpec(1, @sizeOf(FrameT), @alignOf(FrameT)),
        mem.AllocationSpec.of(Resource, 2),
    });
    const framed_cleanup_bytes = comptime mem.demand.partitionBytes(false, 3, &.{
        mem.FramePool(.cleanup).storageSpec(1, @sizeOf(fx.Exit(u64, E)) + 64, @alignOf(u64)),
        PrepIo.headerAllocationSpec(),
        PrepIo.taskPoolAllocationSpec(CONTROL),
    });
    const framed_total = comptime mem.demand.sumBytes(&.{ META_BYTES, framed_work_bytes, framed_cleanup_bytes });
    const framed_plan = comptime mem.comptimePlan(3, .{
        .total = mem.Bytes.new(framed_total),
        .policy = .bounded_allocation,
        .metadata_region = META,
        .partitions = .{
            .{ .id = META, .capacity = mem.Bytes.new(META_BYTES) },
            .{ .id = WORK, .capacity = mem.Bytes.new(framed_work_bytes) },
            .{ .id = CLEANUP, .capacity = mem.Bytes.new(framed_cleanup_bytes) },
        },
    });

    var backing: mem.StaticBacking(3, framed_plan) = .{};
    var prep = try mem.PreparingMemory.prepareBorrowed(3, framed_plan, backing.slice());
    var prep_io = try PrepIo.prepare(&prep, .{});
    const work_frames = try prep.workFrames(WORK, 1, @sizeOf(FrameT), @alignOf(FrameT));
    const cleanup_frames = try prep.cleanupFrames(CLEANUP, 1, @sizeOf(fx.Exit(u64, E)) + 64, @alignOf(u64));
    var io_topo = prep_io.seal();
    defer io_topo.deinit();
    var memory = prep.seal();
    defer memory.release();

    var releases: usize = 0;
    const env: Env = .{ .memory = memory, .io = io_topo, .input = 7, .releases = &releases };
    const input: void = {};
    var result = ScopedProgram.runFramed(&env, &input, .{ .work = work_frames, .cleanup = cleanup_frames });
    defer result.deinit();
    try std.testing.expectEqual(@as(u64, 29), result.success);
    try std.testing.expectEqual(@as(usize, 1), releases);
    try std.testing.expectEqual(@as(usize, 0), work_frames.usage().active);
    try std.testing.expectEqual(@as(usize, 0), cleanup_frames.usage().active);
}
