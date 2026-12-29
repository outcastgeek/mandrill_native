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
    releases: *usize,
    calls: *usize,
};

const META_BYTES = mem.demand.partitionBytes(true, 3, &.{});
const WORK_BYTES = mem.demand.partitionBytes(false, 3, &.{
    mem.AllocationSpec.of(u64, 32),
});
const CLEANUP_BYTES = mem.demand.partitionBytes(false, 3, &.{
    PrepIo.headerAllocationSpec(),
    PrepIo.taskPoolAllocationSpec(CONTROL),
    mem.AllocationSpec.of(u64, 16),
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

test "INF-03 INF-12 INF-13 compiled native and effect steps infer context without ambient allocators" {
    const Roles = struct {
        fn countStep(ctx: anytype) fx.Effect(u32, E, R) {
            ctx.env.calls.* += 1;
            var acc: u32 = 0;
            while (acc < ctx.env.input) : (acc += 1) {
                ctx.env.calls.* += 1;
            }
            return fx.Effect(u32, E, R).succeed(acc);
        }
        fn finish(ctx: anytype) u32 {
            ctx.env.calls.* += 1;
            return ctx.count;
        }
    };

    const Program = p.compile(void, E, R, .{
        p.effect("count", .{ .run = Roles.countStep }),
        p.native("answer", .{ .run = Roles.finish }),
    });

    var backing: mem.StaticBacking(3, memory_plan) = .{};
    var prep = try mem.PreparingMemory.prepareBorrowed(3, memory_plan, backing.slice());
    var prep_io = try PrepIo.prepare(&prep, .{});
    var io_topo = prep_io.seal();
    defer io_topo.deinit();
    var memory = prep.seal();
    defer memory.release();

    var releases: usize = 0;
    var calls: usize = 0;
    const env: R = .{ .memory = memory, .io = io_topo, .input = 4, .releases = &releases, .calls = &calls };
    const input: void = {};
    const described = Program.toEffect(&input);
    comptime if (@TypeOf(described) != fx.Effect(u32, E, R)) @compileError("compiled program must retain exact Effect");
    var result = fx.run(&env, described);
    defer result.deinit();
    try std.testing.expectEqual(@as(u32, 4), result.success);
    try std.testing.expectEqual(@as(usize, 6), calls);
}

test "INF-03 INF-12 INF-13 resource release runs under LIFO protection and extracts owned value" {
    const Roles = struct {
        fn acquire(ctx: anytype) fx.Effect(*const u32, E, R) {
            ctx.env.calls.* += 1;
            return fx.Effect(*const u32, E, R).succeed(&ctx.env.input);
        }
        fn release(_: *const u32) fx.Effect(void, E, R) {
            return fx.Effect(void, E, R).fromOutcome(struct {
                fn close(env: *const R) fx.Exit(void, E) {
                    env.releases.* += 1;
                    return .{ .success = {} };
                }
            }.close);
        }
        fn read(ctx: anytype) fx.Effect(u32, E, R) {
            ctx.env.calls.* += 1;
            return fx.Effect(u32, E, R).succeed(ctx.lease.value.*);
        }
    };

    const Program = p.compile(void, E, R, .{
        p.resource("lease", .{ .acquire = Roles.acquire, .release = Roles.release }),
        p.effect("answer", .{ .run = Roles.read }),
    });

    var backing: mem.StaticBacking(3, memory_plan) = .{};
    var prep = try mem.PreparingMemory.prepareBorrowed(3, memory_plan, backing.slice());
    var prep_io = try PrepIo.prepare(&prep, .{});
    var io_topo = prep_io.seal();
    defer io_topo.deinit();
    var memory = prep.seal();
    defer memory.release();

    var releases: usize = 0;
    var calls: usize = 0;
    const env: R = .{ .memory = memory, .io = io_topo, .input = 4, .releases = &releases, .calls = &calls };
    const input: void = {};
    const described = Program.toEffect(&input);
    comptime if (@TypeOf(described) != fx.Effect(u32, E, R)) @compileError("resource release must retain exact Effect");
    var result = fx.run(&env, described);
    defer result.deinit();
    try std.testing.expectEqual(@as(u32, 4), result.success);
    try std.testing.expectEqual(@as(usize, 1), releases);
    try std.testing.expectEqual(@as(usize, 2), calls);
}
