const std = @import("std");
const fx = @import("effect");
const mem = fx.memory;

const META: mem.RegionId = mem.RegionId.named("lp_meta");
const WORK: mem.RegionId = mem.RegionId.named("lp_work");
const CLEANUP: mem.RegionId = mem.RegionId.named("lp_cleanup");
const CONTROL_DOMAIN: fx.io.IoDomainId = fx.io.IoDomainId.named("lp_control");
const WORK_DOMAIN: fx.io.IoDomainId = fx.io.IoDomainId.named("lp_work");

const lp_io_plan = fx.io.comptimeIoPlan(2, .{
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
const PrepIo = fx.io.PreparingIo(2, lp_io_plan);
const IoTopo = fx.io.IoTopology(2, lp_io_plan);

const Sem = fx.Semaphore(CONTROL_DOMAIN);
const PartSem = fx.PartitionedSemaphore([]const u8, CONTROL_DOMAIN, fx.dsl.permits.eqlBytes);

const E = enum { body, admission, invalid_key };
const Mode = enum { success, fail, die, interrupted };
const State = struct {
    acquired: usize = 0,
    released: usize = 0,
    order: [2]u8 = .{ 0, 0 },
    bodies: usize = 0,
    live: std.atomic.Value(usize) = .init(0),
    invalid: bool = false,
};
const Env = struct {
    memory: mem.Memory,
    work_region: mem.RegionId,
    cleanup_region: mem.RegionId,
    io: IoTopo,
    state: *State,
    mode: Mode = .success,
    fail_right: bool = false,
    semaphore: *Sem = undefined,
    partitions: *PartSem = undefined,
    key: []const u8 = "",
};
const Unit = fx.Effect(void, E, Env);
const Resource = struct { allocator: std.mem.Allocator, value: u32, id: u8, origin: *const Env };
const Services = struct { left: *Resource, right: *Resource, right_env: BodyEnv };

const lp_meta_bytes = mem.demand.partitionBytes(true, 3, &.{});
const lp_work_bytes = mem.demand.partitionBytes(false, 3, &.{
    PrepIo.taskPoolAllocationSpec(WORK_DOMAIN),
    mem.AllocationSpec.of(Resource, 8),
    mem.AllocationSpec.of(u64, 8192),
});
const lp_cleanup_bytes = mem.demand.partitionBytes(false, 3, &.{
    PrepIo.headerAllocationSpec(),
    PrepIo.taskPoolAllocationSpec(CONTROL_DOMAIN),
    mem.AllocationSpec.of(u64, 4096),
});
const lp_plan = mem.comptimePlan(3, .{
    .total = mem.Bytes.new(mem.demand.sumBytes(&.{ lp_meta_bytes, lp_work_bytes, lp_cleanup_bytes })),
    .policy = .bounded_allocation,
    .metadata_region = META,
    .partitions = .{
        .{ .id = META, .capacity = mem.Bytes.new(lp_meta_bytes) },
        .{ .id = WORK, .capacity = mem.Bytes.new(lp_work_bytes) },
        .{ .id = CLEANUP, .capacity = mem.Bytes.new(lp_cleanup_bytes) },
    },
});
var lp_backing: mem.StaticBacking(3, lp_plan) = .{};

const LayerRoles = struct {
    fn acquire(comptime id: u8) fx.Effect(*Resource, E, Env) {
        return fx.Effect(*Resource, E, Env).fromOutcome(struct {
            fn run(env: *const Env) fx.Exit(*Resource, E) {
                if (id == 2 and env.fail_right) return .{ .fail = .body };
                const alloc = env.memory.allocator(env.work_region) catch
                    return .{ .die = fx.Defect.out_of_memory("layer work region unavailable") };
                const value = alloc.create(Resource) catch
                    return .{ .die = fx.Defect.out_of_memory("layer resource allocation failed") };
                value.* = .{ .allocator = alloc, .value = id * 10, .id = id, .origin = env };
                env.state.acquired += 1;
                return .{ .success = value };
            }
        }.run);
    }
    fn release(resource: *Resource, _: *const Env) Unit {
        return Unit.fromBorrowed(Resource, resource, struct {
            fn run(value: *const Resource, env: *const Env) fx.Exit(void, E) {
                env.state.order[env.state.released] = value.id;
                env.state.released += 1;
                value.allocator.destroy(@constCast(value));
                return .{ .success = {} };
            }
        }.run);
    }
    fn combine(first: anytype, second: *Resource) Services {
        return .{ .left = first, .right = second, .right_env = .{ .io = first.origin.io, .resource = second } };
    }
};
const left = fx.dsl.layer(.{ .acquire = LayerRoles.acquire(1), .release = LayerRoles.release });
const right = fx.dsl.layer(.{ .acquire = LayerRoles.acquire(2), .release = LayerRoles.release });
const merged = fx.dsl.mergeLayers(left, right, .{ .combine = LayerRoles.combine });
const BodyEnv = struct { io: IoTopo, resource: *Resource };
const body = fx.Effect(u32, E, BodyEnv).sync(struct {
    fn run(env: *const BodyEnv) u32 {
        return env.resource.value;
    }
}.run);

test "RES-04 COMP-03 layers infer borrowed merged services and honor explicit body projection" {
    var prep = try mem.PreparingMemory.prepareBorrowed(3, lp_plan, lp_backing.slice());
    var prep_io = try PrepIo.prepare(&prep, .{});
    var topo = prep_io.seal();
    defer topo.deinit();
    var memory = prep.seal();
    defer memory.release();

    const Result = fx.Effect(u32, E, Services).sync(struct {
        fn run(services: *const Services) u32 {
            return services.left.value + services.right.value;
        }
    }.run);
    const described = comptime fx.dsl.provideLayer(merged, Result);
    comptime if (@TypeOf(described) != fx.Effect(u32, E, Env)) @compileError("provided layer must return exact Effect");
    var state: State = .{};
    const env: Env = .{ .memory = memory, .work_region = WORK, .cleanup_region = CLEANUP, .io = topo, .state = &state };
    try std.testing.expectEqual(@as(usize, 0), state.acquired);
    try std.testing.expectEqual(@as(u32, 30), fx.run(&env, described).success);
    try std.testing.expectEqualSlices(u8, &.{ 2, 1 }, &state.order);
    const projected = comptime body.provideSome(Services, struct {
        fn project(services: *const Services) *const BodyEnv {
            return &services.right_env;
        }
    }.project);
    state = .{};
    try std.testing.expectEqual(@as(u32, 20), fx.run(&env, comptime fx.dsl.provideLayer(merged, projected)).success);
    try std.testing.expectEqualSlices(u8, &.{ 2, 1 }, &state.order);
}

test "RES-04 LIFE-03 layer partial acquisition releases only installed resources" {
    var prep = try mem.PreparingMemory.prepareBorrowed(3, lp_plan, lp_backing.slice());
    var prep_io = try PrepIo.prepare(&prep, .{});
    var topo = prep_io.seal();
    defer topo.deinit();
    var memory = prep.seal();
    defer memory.release();

    inline for (.{ false, true }) |fail_right| {
        var state: State = .{};
        const env: Env = .{ .memory = memory, .work_region = WORK, .cleanup_region = CLEANUP, .io = topo, .state = &state, .fail_right = fail_right };
        const program = comptime fx.Effect(u32, E, Services).sync(struct {
            fn run(value: *const Services) u32 {
                return value.left.value + value.right.value;
            }
        }.run);
        var result = fx.run(&env, comptime fx.dsl.provideLayer(merged, program));
        defer result.deinit();
        try std.testing.expectEqual(state.acquired, state.released);
        if (fail_right) {
            try std.testing.expect(result == .fail and result.fail == .body);
            try std.testing.expectEqual(@as(usize, 1), state.released);
            try std.testing.expectEqual(@as(u8, 1), state.order[0]);
        } else try std.testing.expectEqual(@as(u32, 30), result.success);
    }
}

test "RES-04 composed layers preserve inferred intermediate environments and scoped ownership" {
    var prep = try mem.PreparingMemory.prepareBorrowed(3, lp_plan, lp_backing.slice());
    var prep_io = try PrepIo.prepare(&prep, .{});
    var topo = prep_io.seal();
    defer topo.deinit();
    var memory = prep.seal();
    defer memory.release();

    const first_layer = comptime fx.dsl.layer(.{ .acquire = fx.Effect(BodyEnv, E, Env).fromOutcome(struct {
        fn run(env: *const Env) fx.Exit(BodyEnv, E) {
            const alloc = env.memory.allocator(env.work_region) catch
                return .{ .die = fx.Defect.out_of_memory("layer work region unavailable") };
            const value = alloc.create(Resource) catch
                return .{ .die = fx.Defect.out_of_memory("layer resource allocation failed") };
            value.* = .{ .allocator = alloc, .value = 10, .id = 1, .origin = env };
            env.state.acquired += 1;
            return .{ .success = .{ .io = env.io, .resource = value } };
        }
    }.run), .release = struct {
        fn release(val: BodyEnv, _: *const Env) Unit {
            return LayerRoles.release(val.resource, val.resource.origin);
        }
    }.release });
    const second = comptime fx.dsl.layer(.{ .acquire = fx.Effect(BodyEnv, E, BodyEnv).sync(struct {
        fn run(value: *const BodyEnv) BodyEnv {
            return value.*;
        }
    }.run) });
    const composed = comptime fx.dsl.composeLayers(first_layer, second);
    const described = comptime fx.dsl.provideLayer(composed, body);
    comptime if (@TypeOf(described) != fx.Effect(u32, E, Env)) @compileError("layer composition must return exact Effect");
    var state: State = .{};
    const env: Env = .{ .memory = memory, .work_region = WORK, .cleanup_region = CLEANUP, .io = topo, .state = &state };
    var result = fx.run(&env, described);
    defer result.deinit();
    try std.testing.expect(result == .success);
    try std.testing.expectEqual(@as(u32, 10), result.success);
    try std.testing.expectEqual(@as(usize, 1), state.released);
}

test "RES-04 LIFE-01 layer provision preserves body terminal channels and reverse release" {
    var prep = try mem.PreparingMemory.prepareBorrowed(3, lp_plan, lp_backing.slice());
    var prep_io = try PrepIo.prepare(&prep, .{});
    var topo = prep_io.seal();
    defer topo.deinit();
    var memory = prep.seal();
    defer memory.release();

    const described = comptime fx.dsl.provideLayer(merged, fx.Effect(u32, E, Services).fromOutcome(struct {
        fn run(value: *const Services) fx.Exit(u32, E) {
            return switch (value.left.origin.mode) {
                .success => .{ .success = value.left.value + value.right.value },
                .fail => .{ .fail = .body },
                .die => .{ .die = fx.Defect.init(.explicit, "layer body defect") },
                .interrupted => .interrupted,
            };
        }
    }.run));
    for (std.meta.tags(Mode)) |mode| {
        var state: State = .{};
        const env: Env = .{ .memory = memory, .work_region = WORK, .cleanup_region = CLEANUP, .io = topo, .state = &state, .mode = mode };
        var result = fx.run(&env, described);
        defer result.deinit();
        switch (mode) {
            .success => {
                try std.testing.expect(result == .success);
                try std.testing.expectEqual(@as(u32, 30), result.success);
            },
            .fail => try std.testing.expect(result == .fail and result.fail == .body),
            .die => try std.testing.expect(result == .die),
            .interrupted => try std.testing.expect(result == .interrupted),
        }
        try std.testing.expectEqualSlices(u8, &.{ 2, 1 }, &state.order);
    }
}

const PermitRoles = struct {
    fn select(env: *const Env) *Sem {
        return env.semaphore;
    }
    fn partitioned(env: *const Env) *PartSem {
        return env.partitions;
    }
    fn key(env: *const Env) []const u8 {
        return env.key;
    }
    fn mapError(_: error{ Busy, Interrupted, InvalidCapacity, InvalidRelease, Shutdown }) E {
        return .admission;
    }
    fn body(_: *const Env) fx.Effect(u32, E, Env) {
        return fx.Effect(u32, E, Env).fromOutcome(struct {
            fn run(current: *const Env) fx.Exit(u32, E) {
                current.state.bodies += 1;
                return switch (current.mode) {
                    .success => .{ .success = 41 },
                    .fail => .{ .fail = .body },
                    .die => .{ .die = fx.Defect.init(.explicit, "permit body defect") },
                    .interrupted => .interrupted,
                };
            }
        }.run);
    }
};
const semaphore_roles = .{ .select = PermitRoles.select, .map_error = PermitRoles.mapError, .body = PermitRoles.body };
const partition_roles = .{ .select = PermitRoles.partitioned, .key = PermitRoles.key, .map_error = PermitRoles.mapError, .body = PermitRoles.body };
const semaphore_program = fx.dsl.withPermit(CONTROL_DOMAIN, semaphore_roles);
const partition_program = fx.dsl.withPermit(CONTROL_DOMAIN, partition_roles);

test "RES-06 LIFE-01 inferred semaphore and partitioned bodies release permits on all terminal channels" {
    inline for (.{ false, true }) |partitioned| {
        for (std.meta.tags(Mode)) |mode| {
            var prep = try mem.PreparingMemory.prepareBorrowed(3, lp_plan, lp_backing.slice());
            var prep_io = try PrepIo.prepare(&prep, .{});
            var topo = prep_io.seal();
            defer topo.deinit();
            var memory = prep.seal();
            defer memory.release();
            const work_alloc = try memory.allocator(WORK);

            var semaphore = try fx.dsl.permits.semaphoreStatic(CONTROL_DOMAIN, work_alloc, topo.controlIo(), 1, 2);
            defer semaphore.deinit(work_alloc);
            var partitions = try fx.dsl.permits.partitionsStatic(CONTROL_DOMAIN, work_alloc, topo.controlIo(), 2, 1, 2);
            defer partitions.deinit(work_alloc);

            var state: State = .{};
            var env: Env = .{
                .memory = memory,
                .work_region = WORK,
                .cleanup_region = CLEANUP,
                .io = topo,
                .state = &state,
                .mode = mode,
                .semaphore = &semaphore,
                .partitions = &partitions,
                .key = "permit-proof",
            };
            const described = if (partitioned) partition_program else semaphore_program;
            comptime if (@TypeOf(described) != fx.Effect(u32, E, Env)) @compileError("permit body must return exact Effect");
            try std.testing.expectEqual(@as(usize, 0), state.bodies);
            var result = fx.run(&env, described);
            defer result.deinit();
            const expected: @typeInfo(fx.Exit(u32, E)).@"union".tag_type.? = switch (mode) {
                .success => .success,
                .fail => .fail,
                .die => .die,
                .interrupted => .interrupted,
            };
            try std.testing.expectEqual(expected, std.meta.activeTag(result));
            switch (mode) {
                .success => try std.testing.expectEqual(@as(u32, 41), result.success),
                .fail => try std.testing.expect(result == .fail and result.fail == .body),
                .die => try std.testing.expect(result == .die),
                .interrupted => try std.testing.expect(result == .interrupted),
            }
            try std.testing.expectEqual(@as(usize, 1), state.bodies);
        }
    }
}

test "RES-06 COLL-04 permit bounds and shutdown admission preserve explicit typed mapping" {
    var prep = try mem.PreparingMemory.prepareBorrowed(3, lp_plan, lp_backing.slice());
    var prep_io = try PrepIo.prepare(&prep, .{});
    var topo = prep_io.seal();
    defer topo.deinit();
    var memory = prep.seal();
    defer memory.release();
    const work_alloc = try memory.allocator(WORK);

    try std.testing.expectError(error.InvalidCapacity, fx.dsl.permits.semaphore(CONTROL_DOMAIN, work_alloc, topo.controlIo(), 0, 1));
    try std.testing.expectError(error.InvalidCapacity, fx.dsl.permits.partitions(CONTROL_DOMAIN, work_alloc, topo.controlIo(), 0, 1, 1));
    try std.testing.expectError(error.InvalidCapacity, fx.dsl.permits.partitions(CONTROL_DOMAIN, work_alloc, topo.controlIo(), 1, 0, 1));

    var semaphore = try fx.dsl.permits.semaphore(CONTROL_DOMAIN, work_alloc, topo.controlIo(), 1, 1);
    defer semaphore.deinit(work_alloc);
    var partitions = try fx.dsl.permits.partitions(CONTROL_DOMAIN, work_alloc, topo.controlIo(), 1, 1, 1);
    defer partitions.deinit(work_alloc);
    semaphore.close();
    partitions.close();

    var state: State = .{};
    const env: Env = .{
        .memory = memory,
        .work_region = WORK,
        .cleanup_region = CLEANUP,
        .io = topo,
        .state = &state,
        .semaphore = &semaphore,
        .partitions = &partitions,
        .key = "permit-proof",
    };
    inline for (.{ false, true }) |partitioned| {
        var result = fx.run(&env, if (partitioned) partition_program else semaphore_program);
        defer result.deinit();
        try std.testing.expect(result == .fail and result.fail == .admission);
    }
    try std.testing.expectEqual(@as(usize, 0), state.bodies);
}

const Capture = struct {
    pub const effect_owned_payload = true;
    state: *State,
    pub fn deinit(self: *@This()) void {
        _ = self.state.live.fetchSub(1, .acq_rel);
    }
};

test "RES-06 LIFE-07 captured permit bodies release permits and input owners cleanly" {
    const Roles = struct {
        fn body(_: *const Capture, env: *const Env) fx.Effect(u32, E, Env) {
            return PermitRoles.body(env);
        }
    };
    inline for (.{ false, true }) |partitioned| {
        var prep = try mem.PreparingMemory.prepareBorrowed(3, lp_plan, lp_backing.slice());
        var prep_io = try PrepIo.prepare(&prep, .{});
        var topo = prep_io.seal();
        defer topo.deinit();
        var memory = prep.seal();
        defer memory.release();
        const work_alloc = try memory.allocator(WORK);

        var semaphore = try fx.dsl.permits.semaphore(CONTROL_DOMAIN, work_alloc, topo.controlIo(), 1, 1);
        defer semaphore.deinit(work_alloc);
        var partitions = try fx.dsl.permits.partitions(CONTROL_DOMAIN, work_alloc, topo.controlIo(), 1, 1, 1);
        defer partitions.deinit(work_alloc);

        var state: State = .{};
        const env: Env = .{
            .memory = memory,
            .work_region = WORK,
            .cleanup_region = CLEANUP,
            .io = topo,
            .state = &state,
            .semaphore = &semaphore,
            .partitions = &partitions,
            .key = "permit-proof",
        };
        _ = state.live.fetchAdd(1, .acq_rel);
        var described = if (partitioned)
            fx.dsl.withPermitCaptured(CONTROL_DOMAIN, &env, Capture{ .state = &state }, .{ .select = PermitRoles.partitioned, .key = PermitRoles.key, .map_error = PermitRoles.mapError, .body = Roles.body })
        else
            fx.dsl.withPermitCaptured(CONTROL_DOMAIN, &env, Capture{ .state = &state }, .{ .select = PermitRoles.select, .map_error = PermitRoles.mapError, .body = Roles.body });
        var result = fx.run(&env, described);
        described.deinit();
        defer result.deinit();
        try std.testing.expectEqual(@as(usize, 0), state.live.load(.acquire));
        try std.testing.expectEqual(@as(u32, 41), result.success);
    }
}
