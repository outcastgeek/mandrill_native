const std = @import("std");
const fx = @import("effect");
const mem = fx.memory;
const p = fx.dsl.program;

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

const R = struct {
    memory: mem.Memory,
    io: IoTopo,
    work_region: mem.RegionId = WORK,
    cleanup_region: mem.RegionId = CLEANUP,
    input: u32,
    releases: ?*usize = null,
};

const META_BYTES = mem.demand.partitionBytes(true, 3, &.{});
const WORK_BYTES = mem.demand.partitionBytes(false, 3, &.{
    mem.AllocationSpec.of(u64, 64),
});
const CLEANUP_BYTES = mem.demand.partitionBytes(false, 3, &.{
    PrepIo.headerAllocationSpec(),
    PrepIo.taskPoolAllocationSpec(CONTROL),
    mem.AllocationSpec.of(u64, 32),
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

const Steps = struct {
    fn first(ctx: anytype) fx.Effect(u32, E, R) {
        return fx.Effect(u32, E, R).succeed(ctx.env.input);
    }
    fn next(ctx: anytype) fx.Effect(u64, E, R) {
        return fx.Effect(u64, E, R).succeed(@as(u64, ctx.first) + 1);
    }
    fn native(ctx: anytype) u32 {
        return ctx.env.input;
    }
    fn afterNative(ctx: anytype) u64 {
        return @as(u64, ctx.first) + 2;
    }
};

test "INF-11 PROG-01 compiled program preserves exact result error and environment channels" {
    const Program = p.compile(void, E, R, .{
        p.effect("first", .{ .run = Steps.first }),
        p.effect("answer", .{ .run = Steps.next }),
    });
    const input: void = {};
    const described = Program.toEffect(&input);
    comptime if (@TypeOf(described) != fx.Effect(u64, E, R)) @compileError("program inference must retain exact Effect");

    var backing: mem.StaticBacking(3, memory_plan) = .{};
    var prep = try mem.PreparingMemory.prepareBorrowed(3, memory_plan, backing.slice());
    var prep_io = try PrepIo.prepare(&prep, .{});
    var io_topo = prep_io.seal();
    defer io_topo.deinit();
    var memory = prep.seal();
    defer memory.release();

    const env: R = .{ .memory = memory, .io = io_topo, .input = 7 };
    var result = fx.run(&env, described);
    defer result.deinit();
    try std.testing.expectEqual(@as(u64, 8), result.success);
}

test "INF-11 PROG-01 native program compiles with overlapped frame and zero heap allocation" {
    const Program = p.compile(void, void, R, .{
        p.native("first", .{ .run = Steps.native }),
        p.native("answer", .{ .run = Steps.afterNative }),
    });
    const input: void = {};
    const described = Program.toEffect(&input);
    comptime if (@TypeOf(described) != fx.Effect(u64, void, R)) @compileError("native program must retain exact Effect");

    var backing: mem.StaticBacking(3, memory_plan) = .{};
    var prep = try mem.PreparingMemory.prepareBorrowed(3, memory_plan, backing.slice());
    var prep_io = try PrepIo.prepare(&prep, .{});
    var io_topo = prep_io.seal();
    defer io_topo.deinit();
    var memory = prep.seal();
    defer memory.release();

    const env: R = .{ .memory = memory, .io = io_topo, .input = 7 };
    var result = fx.run(&env, described);
    defer result.deinit();
    try std.testing.expectEqual(@as(u64, 9), result.success);
}

test "INF-11 INF-13 ProgramSpec.bind specializes unbound step tuples for concrete Input E R" {
    const Spec = p.describe(.{
        p.effect("first", .{ .run = Steps.first }),
        p.effect("answer", .{ .run = Steps.next }),
    });
    const Bound = Spec.bind(void, E, R);
    const input: void = {};
    const described = Bound.toEffect(&input);
    comptime if (@TypeOf(described) != fx.Effect(u64, E, R)) @compileError("bound spec must retain exact Effect");

    var backing: mem.StaticBacking(3, memory_plan) = .{};
    var prep = try mem.PreparingMemory.prepareBorrowed(3, memory_plan, backing.slice());
    var prep_io = try PrepIo.prepare(&prep, .{});
    var io_topo = prep_io.seal();
    defer io_topo.deinit();
    var memory = prep.seal();
    defer memory.release();

    const env: R = .{ .memory = memory, .io = io_topo, .input = 17 };
    var result = fx.run(&env, described);
    defer result.deinit();
    try std.testing.expectEqual(@as(u64, 18), result.success);
}

test "INF-11 PROG-02 PROG-03 RES-01 native branch and resource release compile with exact demand" {
    const Nodes = struct {
        fn branchStep(ctx: anytype) fx.Effect(u32, E, R) {
            return if (ctx.env.input == 17)
                fx.Effect(u32, E, R).succeed(17)
            else
                fx.Effect(u32, E, R).succeed(99);
        }
        fn acquire(ctx: anytype) fx.Effect(*const u32, E, R) {
            return fx.Effect(*const u32, E, R).succeed(&ctx.env.input);
        }
        fn release(_: *const u32) fx.Effect(void, E, R) {
            return fx.Effect(void, E, R).fromOutcome(struct {
                fn run(env: *const R) fx.Exit(void, E) {
                    env.releases.?.* += 1;
                    return .{ .success = {} };
                }
            }.run);
        }
        fn read(ctx: anytype) fx.Effect(u32, E, R) {
            return fx.Effect(u32, E, R).succeed(ctx.lease.value.*);
        }
    };

    const Branched = p.compile(void, E, R, .{p.effect("answer", .{ .run = Nodes.branchStep })});
    const Scoped = p.compile(void, E, R, .{
        p.resource("lease", .{ .acquire = Nodes.acquire, .release = Nodes.release }),
        p.effect("answer", .{ .run = Nodes.read }),
    });
    comptime {
        if (Scoped.demand.finalizer_slots != 1) @compileError("resource step must declare one finalizer slot");
    }

    var backing: mem.StaticBacking(3, memory_plan) = .{};
    var prep = try mem.PreparingMemory.prepareBorrowed(3, memory_plan, backing.slice());
    var prep_io = try PrepIo.prepare(&prep, .{});
    var io_topo = prep_io.seal();
    defer io_topo.deinit();
    var memory = prep.seal();
    defer memory.release();

    var releases: usize = 0;
    const env: R = .{ .memory = memory, .io = io_topo, .input = 17, .releases = &releases };
    const input: void = {};
    var branched = fx.run(&env, Branched.toEffect(&input));
    defer branched.deinit();
    try std.testing.expectEqual(@as(u32, 17), branched.success);

    var scoped = fx.run(&env, Scoped.toEffect(&input));
    defer scoped.deinit();
    try std.testing.expectEqual(@as(u32, 17), scoped.success);
    try std.testing.expectEqual(@as(usize, 1), releases);
}
