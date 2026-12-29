const std = @import("std");
const fx = @import("effect");
const mem = fx.memory;

const META: mem.RegionId = mem.RegionId.named("dfac_meta");
const WORK: mem.RegionId = mem.RegionId.named("dfac_work");
const CLEANUP: mem.RegionId = mem.RegionId.named("dfac_cleanup");
const CONTROL_DOMAIN: fx.io.IoDomainId = fx.io.IoDomainId.named("dfac_control");
const WORK_DOMAIN: fx.io.IoDomainId = fx.io.IoDomainId.named("dfac_work");

const dfac_io_plan = fx.io.comptimeIoPlan(2, .{
    .control = CONTROL_DOMAIN,
    .domains = .{
        .{
            .id = WORK_DOMAIN,
            .kind = .threaded,
            .capabilities = .{ .threaded = true, .cpu_parallel = true, .blocking_safe = true },
            .region = WORK,
            .maximum_owned = 4,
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
const PrepIo = fx.io.PreparingIo(2, dfac_io_plan);
const IoTopo = fx.io.IoTopology(2, dfac_io_plan);

const dfac_meta_bytes = mem.demand.partitionBytes(true, 3, &.{});
const dfac_work_bytes = mem.demand.partitionBytes(false, 3, &.{
    PrepIo.taskPoolAllocationSpec(WORK_DOMAIN),
    mem.AllocationSpec.of(u64, 8192),
});
const dfac_cleanup_bytes = mem.demand.partitionBytes(false, 3, &.{
    PrepIo.headerAllocationSpec(),
    PrepIo.taskPoolAllocationSpec(CONTROL_DOMAIN),
    mem.AllocationSpec.of(u64, 4096),
});
const dfac_plan = mem.comptimePlan(3, .{
    .total = mem.Bytes.new(mem.demand.sumBytes(&.{ dfac_meta_bytes, dfac_work_bytes, dfac_cleanup_bytes })),
    .policy = .bounded_allocation,
    .metadata_region = META,
    .partitions = .{
        .{ .id = META, .capacity = mem.Bytes.new(dfac_meta_bytes) },
        .{ .id = WORK, .capacity = mem.Bytes.new(dfac_work_bytes) },
        .{ .id = CLEANUP, .capacity = mem.Bytes.new(dfac_cleanup_bytes) },
    },
});
var dfac_backing: mem.StaticBacking(3, dfac_plan) = .{};

const E = enum { expected };
const Mode = enum { success, retry_once, fail, die, interrupted };
const Env = struct {
    memory: mem.Memory,
    work_region: mem.RegionId,
    cleanup_region: mem.RegionId,
    io: IoTopo,
    attempts: *usize,
    initialized: *usize,
    live: *usize,
    cancellation: *fx.Cancellation,
    recurrences: usize = 1,
    mode: Mode = .success,
    fail_initialization: bool = false,
    cancel_initialization: bool = false,
};
const P = fx.Effect(u32, E, Env);
const Leaf = struct {
    fn run(env: *const Env) fx.Exit(u32, E) {
        env.attempts.* += 1;
        return switch (env.mode) {
            .success => .{ .success = @intCast(env.attempts.*) },
            .retry_once => if (env.attempts.* == 1) .{ .fail = .expected } else .{ .success = @intCast(env.attempts.*) },
            .fail => .{ .fail = .expected },
            .die => .{ .die = fx.Defect.init(.explicit, "scheduled body defect") },
            .interrupted => .interrupted,
        };
    }
};
const CounterPolicy = struct {
    fn initialize(env: anytype) usize {
        env.initialized.* += 1;
        return 0;
    }
    fn step(state: *usize, _: anytype, _: std.Io.Duration, _: f64, env: anytype) fx.Schedule.Decision(void) {
        if (state.* == env.recurrences) return .{ .stop = {} };
        state.* += 1;
        return .{ .continue_with = .{ .output = {}, .delay = .zero } };
    }
};
const counter_roles = .{ .initialize = CounterPolicy.initialize, .step = CounterPolicy.step, .random = false };

test "FAC-01 INF-10 named retry and repeat infer selected input channels with fresh native state" {
    var prep = try mem.PreparingMemory.prepareBorrowed(3, dfac_plan, dfac_backing.slice());
    var prep_io = try PrepIo.prepare(&prep, .{});
    var topo = prep_io.seal();
    defer topo.deinit();
    var memory = prep.seal();
    defer memory.release();

    const retry = comptime fx.dsl.retry(P.fromOutcome(Leaf.run), counter_roles);
    const repeat = comptime fx.dsl.repeat(P.fromOutcome(Leaf.run), counter_roles);
    comptime if (@TypeOf(retry) != P or @TypeOf(repeat) != P) @compileError("scheduled operations must return exact Effect");
    var attempts: usize = 0;
    var initialized: usize = 0;
    var live: usize = 0;
    var cancellation: fx.Cancellation = .{};
    var env: Env = .{
        .memory = memory,
        .work_region = WORK,
        .cleanup_region = CLEANUP,
        .io = topo,
        .attempts = &attempts,
        .initialized = &initialized,
        .live = &live,
        .cancellation = &cancellation,
        .mode = .retry_once,
    };
    try std.testing.expectEqual(@as(usize, 0), initialized);
    for (0..2) |_| {
        attempts = 0;
        try std.testing.expectEqual(@as(u32, 2), fx.run(&env, retry).success);
    }
    env.mode = .success;
    attempts = 0;
    try std.testing.expectEqual(@as(u32, 2), fx.run(&env, repeat).success);
    try std.testing.expectEqual(@as(usize, 3), initialized);
}

const Owned = struct {
    pub const effect_owned_payload = true;
    allocator: std.mem.Allocator,
    bytes: []u8,
    live: *usize,
    pub fn deinit(self: *@This()) void {
        self.allocator.free(self.bytes);
        self.live.* -= 1;
    }
};
const State = struct { owned: Owned, index: usize = 0 };
const OwningPolicy = struct {
    fn initialize(env: *const Env) fx.Exit(State, E) {
        env.initialized.* += 1;
        if (env.fail_initialization) return .{ .fail = .expected };
        const alloc = env.memory.allocator(env.work_region) catch
            return .{ .die = fx.Defect.out_of_memory("schedule work region unavailable") };
        const bytes = alloc.dupe(u8, "policy state") catch
            return .{ .die = fx.Defect.out_of_memory("schedule policy bytes allocation failed") };
        env.live.* += 1;
        if (env.cancel_initialization) env.cancellation.request();
        return .{ .success = .{ .owned = .{ .allocator = alloc, .bytes = bytes, .live = env.live } } };
    }
    fn effectful(_: *const Env) fx.Effect(State, E, Env) {
        return fx.Effect(State, E, Env).fromOutcome(initialize);
    }
    fn step(state: *State, _: anytype, _: std.Io.Duration, _: f64, env: *const Env) fx.Schedule.Decision(void) {
        if (env.live.* != 1) return .{ .invalid = fx.Defect.init(.explicit, "schedule state ended before its transition") };
        if (!std.mem.eql(u8, state.owned.bytes, "policy state")) return .{ .invalid = fx.Defect.init(.explicit, "schedule state corrupted") };
        if (state.index == env.recurrences) return .{ .stop = {} };
        state.index += 1;
        return .{ .continue_with = .{ .output = {}, .delay = .zero } };
    }
};

test "FAC-01 LIFE-02 initialization failure and late cancellation skip source work and release installed state" {
    inline for (.{ false, true }) |effectful| {
        inline for (.{ false, true }) |cancel| {
            var prep = try mem.PreparingMemory.prepareBorrowed(3, dfac_plan, dfac_backing.slice());
            var prep_io = try PrepIo.prepare(&prep, .{});
            var topo = prep_io.seal();
            defer topo.deinit();
            var memory = prep.seal();
            defer memory.release();

            var attempts: usize = 0;
            var initialized: usize = 0;
            var live: usize = 0;
            var cancellation: fx.Cancellation = .{};
            const env: Env = .{
                .memory = memory,
                .work_region = WORK,
                .cleanup_region = CLEANUP,
                .io = topo,
                .attempts = &attempts,
                .initialized = &initialized,
                .live = &live,
                .cancellation = &cancellation,
                .fail_initialization = !cancel,
                .cancel_initialization = cancel,
            };
            var result = fx.run(&env, comptime fx.dsl.retry(P.fromOutcome(Leaf.run), .{ .initialize = if (effectful) OwningPolicy.effectful else OwningPolicy.initialize, .step = OwningPolicy.step, .random = false }));
            defer result.deinit();
            try std.testing.expect(if (cancel) result == .interrupted else result == .fail and result.fail == .expected);
            try std.testing.expectEqual(@as(usize, 0), attempts);
            try std.testing.expectEqual(@as(usize, 0), live);
        }
    }
}

test "FAC-01 explicit randomness uses only the selected provider and repeat success channel" {
    var prep = try mem.PreparingMemory.prepareBorrowed(3, dfac_plan, dfac_backing.slice());
    var prep_io = try PrepIo.prepare(&prep, .{});
    var topo = prep_io.seal();
    defer topo.deinit();
    var memory = prep.seal();
    defer memory.release();

    const Runtime = struct { memory: mem.Memory, work_region: mem.RegionId, io: IoTopo, base: Env, random: fx.Random };
    const Program = fx.Effect(u32, E, Runtime);
    const Roles = struct {
        fn initialize(env: *const Runtime) usize {
            return CounterPolicy.initialize(&env.base);
        }
        fn step(state: *usize, input: u32, elapsed: std.Io.Duration, sample: f64, env: *const Runtime) fx.Schedule.Decision(void) {
            if (sample != 0.25) return .{ .invalid = fx.Defect.init(.explicit, "schedule ignored selected random provider") };
            return CounterPolicy.step(state, input, elapsed, sample, &env.base);
        }
        fn draw(data: ?*anyopaque) f64 {
            const count: *usize = @ptrCast(@alignCast(data.?));
            count.* += 1;
            return 0.25;
        }
    };
    var attempts: usize = 0;
    var initialized: usize = 0;
    var live: usize = 0;
    var cancellation: fx.Cancellation = .{};
    var samples: usize = 0;
    const env: Runtime = .{
        .memory = memory,
        .work_region = WORK,
        .io = topo,
        .base = .{
            .memory = memory,
            .work_region = WORK,
            .cleanup_region = CLEANUP,
            .io = topo,
            .attempts = &attempts,
            .initialized = &initialized,
            .live = &live,
            .cancellation = &cancellation,
        },
        .random = .{ .userdata = &samples, .sample_fn = Roles.draw },
    };
    const described = comptime fx.dsl.repeat(Program.fromOutcome(struct {
        fn run(current: *const Runtime) fx.Exit(u32, E) {
            return Leaf.run(&current.base);
        }
    }.run), .{ .initialize = Roles.initialize, .step = Roles.step, .random = true });
    var result = fx.run(&env, described);
    defer result.deinit();
    try std.testing.expect(result == .success);
    try std.testing.expectEqual(@as(u32, 2), result.success);
    try std.testing.expectEqual(@as(usize, 2), samples);
    try std.testing.expectEqual(@as(usize, 1), initialized);
}

test "FAC-01 LIFE-07 missing clock capability rejects before constructing owning policy state" {
    var prep = try mem.PreparingMemory.prepareBorrowed(3, dfac_plan, dfac_backing.slice());
    var memory = prep.seal();
    defer memory.release();

    const Runtime = struct { memory: mem.Memory, work_region: mem.RegionId, live: *usize, initialized: *usize };
    const Program = fx.Effect(u32, E, Runtime);
    const Roles = struct {
        fn initialize(env: *const Runtime) fx.Exit(State, E) {
            env.initialized.* += 1;
            const alloc = env.memory.allocator(env.work_region) catch
                return .{ .die = fx.Defect.out_of_memory("schedule region unavailable") };
            const bytes = alloc.dupe(u8, "unused") catch
                return .{ .die = fx.Defect.out_of_memory("schedule bytes unavailable") };
            env.live.* += 1;
            return .{ .success = .{ .owned = .{ .allocator = alloc, .bytes = bytes, .live = env.live } } };
        }
        fn step(_: *State, _: E, _: std.Io.Duration, _: f64) fx.Schedule.Decision(void) {
            return .{ .stop = {} };
        }
    };
    var live: usize = 0;
    var initialized: usize = 0;
    const env: Runtime = .{ .memory = memory, .work_region = WORK, .live = &live, .initialized = &initialized };
    var result = fx.run(&env, comptime fx.dsl.retry(Program.succeed(1), .{ .initialize = Roles.initialize, .step = Roles.step, .random = false }));
    defer result.deinit();
    try std.testing.expect(result == .die and result.die.kind == .provider_unavailable);
    try std.testing.expectEqual(@as(usize, 0), live);
    try std.testing.expectEqual(@as(usize, 0), initialized);
}

test "LEAF-07 timeout zero completes on configured topology and runtime negative duration rejects before admission" {
    const mapped = struct {
        fn timedOut() E {
            return .expected;
        }
    }.timedOut;

    var prep = try mem.PreparingMemory.prepareBorrowed(3, dfac_plan, dfac_backing.slice());
    var prep_io = try PrepIo.prepare(&prep, .{});
    var topo = prep_io.seal();
    defer topo.deinit();
    var memory = prep.seal();
    defer memory.release();

    var attempts: usize = 0;
    var initialized: usize = 0;
    var live: usize = 0;
    var cancellation: fx.Cancellation = .{};
    const env: Env = .{
        .memory = memory,
        .work_region = WORK,
        .cleanup_region = CLEANUP,
        .io = topo,
        .attempts = &attempts,
        .initialized = &initialized,
        .live = &live,
        .cancellation = &cancellation,
    };
    var zero = fx.run(&env, comptime fx.dsl.timeoutOn(WORK_DOMAIN, P.succeed(7), .{ .duration = std.Io.Duration.zero, .on_timeout = mapped }));
    defer zero.deinit();
    try std.testing.expect(zero == .fail and zero.fail == .expected);
    var invalid = fx.run(&env, comptime fx.dsl.timeoutOn(WORK_DOMAIN, P.fromOutcome(Leaf.run), .{ .duration = struct {
        fn duration(_: *const Env) std.Io.Duration {
            return .{ .nanoseconds = -1 };
        }
    }.duration, .on_timeout = mapped }));
    defer invalid.deinit();
    try std.testing.expect(invalid == .die and invalid.die.kind == .invalid_configuration);
    try std.testing.expectEqual(@as(usize, 0), attempts);
}
