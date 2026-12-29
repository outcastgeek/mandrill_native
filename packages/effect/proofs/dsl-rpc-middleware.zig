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

const META_BYTES = mem.demand.partitionBytes(true, 3, &.{});
const WORK_BYTES = mem.demand.partitionBytes(false, 3, &.{
    PrepIo.taskPoolAllocationSpec(WORKER),
    mem.AllocationSpec.slice(u8, 32768, 16),
});
const CLEANUP_BYTES = mem.demand.partitionBytes(false, 3, &.{
    PrepIo.headerAllocationSpec(),
    PrepIo.taskPoolAllocationSpec(CONTROL),
    mem.AllocationSpec.slice(u8, 8192, 16),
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

const Harness = struct {
    backing: mem.StaticBacking(3, memory_plan) = .{},
    io_topo: IoTopo = undefined,
    memory: mem.Memory = undefined,

    fn init(self: *Harness) !void {
        var prep = try mem.PreparingMemory.prepareBorrowed(3, memory_plan, self.backing.slice());
        var prep_io = try PrepIo.prepare(&prep, .{});
        self.io_topo = prep_io.seal();
        self.memory = prep.seal();
    }

    fn deinit(self: *Harness) void {
        self.io_topo.deinit();
        self.memory.release();
    }
};

const Gate = struct {
    started: std.Io.Event = .unset,
    proceed: std.Io.Event = .unset,
    outcome: fx.Exit(u32, u8),
};

const ReleaseGate = struct {
    started: std.Io.Event = .unset,
    proceed: std.Io.Event = .unset,
    outcome: fx.Exit(void, u8),
};

const Counts = struct { acquired: usize = 0, projected: usize = 0, service_closed: usize = 0, environment_closed: usize = 0, release_calls: usize = 0, handler_calls: usize = 0 };
const Env = struct {
    memory: mem.Memory,
    work_region: mem.RegionId = WORK,
    cleanup_region: mem.RegionId = CLEANUP,
    io: IoTopo,
    counts: *Counts,
    gate: *Gate,
    release_gate: ?*ReleaseGate = null,
    projection_gate: ?*ReleaseGate = null,
};
const Service = struct {
    pub const effect_owned_payload = true;
    counts: *Counts,
    value: u32,
    pub fn deinit(self: *@This()) void {
        std.debug.assert(self.counts.environment_closed == self.counts.projected);
        self.counts.service_closed += 1;
    }
};
const HandlerEnv = struct {
    pub const effect_owned_payload = true;
    memory: mem.Memory,
    work_region: mem.RegionId = WORK,
    cleanup_region: mem.RegionId = CLEANUP,
    io: IoTopo,
    service: *const Service,
    gate: *Gate,
    pub fn deinit(self: *@This()) void {
        std.debug.assert(self.service.counts.service_closed == 0);
        self.service.counts.environment_closed += 1;
    }
};
const Acquire = fx.Effect(Service, u8, Env);
const Body = fx.Effect(u32, u8, HandlerEnv);
const Adapter = struct {
    fn acquire(env: *const Env) fx.Exit(Service, u8) {
        env.counts.acquired += 1;
        return .{ .success = .{ .counts = env.counts, .value = 41 } };
    }
    fn project(input: *const u32, service: *const Service, env: *const Env) HandlerEnv {
        std.debug.assert(input.* == 1);
        env.counts.projected += 1;
        return .{ .memory = env.memory, .work_region = env.work_region, .cleanup_region = env.cleanup_region, .io = env.io, .service = service, .gate = env.gate };
    }
    fn use(input: *const u32, env: *const HandlerEnv) Body {
        std.debug.assert(input.* + env.service.value == 42);
        return Body.fromAsync(struct {
            fn start(current: *const HandlerEnv, token: ?*const fx.Cancellation) fx.Exit(u32, u8) {
                std.debug.assert(current.service.counts.service_closed == 0);
                const io = current.io.controlIo();
                current.gate.started.set(io);
                current.gate.proceed.waitUncancelable(io);
                if (token) |t| if (t.isRequested()) return .interrupted;
                return current.gate.outcome;
            }
        }.start);
    }
};

test "RPC-03 LIFE-12 runtime middleware shares the original owner and keeps service and projected environment through pending outcomes" {
    const Mode = enum { success, fail, die, interrupted, cancel, finalization_failed };
    inline for (std.meta.tags(Mode)) |mode| {
        var h: Harness = .{};
        try h.init();
        defer h.deinit();

        const ctrl_io = h.io_topo.controlIo();
        var counts: Counts = .{};
        var gate: Gate = .{ .outcome = switch (mode) {
            .success, .cancel => .{ .success = 42 },
            .fail => .{ .fail = 9 },
            .die => .{ .die = fx.Defect.init(.explicit, "middleware body") },
            .interrupted => .interrupted,
            .finalization_failed => .{ .finalization_failed = .{ .primary = .{ .failed = 7 }, .first = .{ .release_failure = 8 } } },
        } };
        const env: Env = .{ .memory = h.memory, .work_region = WORK, .cleanup_region = CLEANUP, .io = h.io_topo, .counts = &counts, .gate = &gate };
        var middleware: fx.RpcMiddleware(Service, u8, Env) = .{ .acquire = Acquire.fromOutcome(Adapter.acquire) };
        const input: u32 = 1;
        var description = middleware.applyOwnedTo(u32, u32, u8, HandlerEnv, Adapter.project, Adapter.use, &input, &env);
        comptime if (@TypeOf(description) != fx.Effect(u32, fx.RpcMiddlewareFailure(u8, u8), Env)) @compileError("middleware must remain an exact Effect");
        try std.testing.expectEqual(@as(usize, 0), counts.acquired);
        var pending = fx.runAsync(WORKER, &env, description);
        description.deinit();
        gate.started.waitUncancelable(ctrl_io);
        try std.testing.expectEqual(@as(usize, 1), counts.acquired);
        try std.testing.expectEqual(@as(usize, 1), counts.projected);
        try std.testing.expectEqual(@as(usize, 0), counts.environment_closed);
        try std.testing.expectEqual(@as(usize, 0), counts.service_closed);
        if (mode == .cancel) pending.request();
        gate.proceed.set(ctrl_io);
        var result = pending.join();
        pending.deinit();
        defer result.deinit();
        try std.testing.expectEqual(@as(usize, 1), counts.environment_closed);
        try std.testing.expectEqual(@as(usize, 1), counts.service_closed);
        switch (mode) {
            .success => try std.testing.expectEqual(@as(u32, 42), result.success),
            .fail => try std.testing.expectEqual(@as(u8, 9), result.fail.domain),
            .die => try std.testing.expect(result == .die),
            .interrupted, .cancel => try std.testing.expect(result == .interrupted),
            .finalization_failed => {
                try std.testing.expectEqual(@as(u8, 7), result.finalization_failed.primary.failed.domain);
                try std.testing.expectEqual(@as(u8, 8), result.finalization_failed.first.release_failure.domain);
            },
        }
    }
}

const ConfigurationOwner = struct {
    pub const effect_owned_payload = true;
    allocator: std.mem.Allocator,
    bytes: []u8,
    live: *usize,
    fn init(allocator: std.mem.Allocator, live: *usize) !@This() {
        const bytes = try allocator.dupe(u8, "middleware configuration");
        live.* += 1;
        return .{ .allocator = allocator, .bytes = bytes, .live = live };
    }
    pub fn deinit(self: *@This()) void {
        self.allocator.free(self.bytes);
        self.live.* -= 1;
    }
};
const Inferred = struct {
    fn acquire(configuration: anytype, _: *const Env) Acquire {
        const C = @typeInfo(@TypeOf(configuration)).pointer.child;
        return Acquire.fromBorrowed(C, configuration, struct {
            fn run(stored: *const C, current: *const Env) fx.Exit(Service, u8) {
                std.debug.assert(std.mem.eql(u8, stored.owner.bytes, "middleware configuration"));
                if (stored.acquire_failure) return .{ .fail = 20 };
                return Adapter.acquire(current);
            }
        }.run);
    }
    fn project(configuration: anytype, service: *const Service, current: *const Env) fx.Result(HandlerEnv, u8) {
        if (configuration.project_failure) return .{ .err = 21 };
        const input: u32 = 1;
        return .{ .ok = Adapter.project(&input, service, current) };
    }
    fn use(configuration: anytype, current: *const HandlerEnv) Body {
        current.service.counts.handler_calls += 1;
        std.debug.assert(std.mem.eql(u8, configuration.owner.bytes, "middleware configuration"));
        if (configuration.body_failure) return Body.fail(22);
        return Body.succeed(current.service.value + configuration.addend);
    }
    fn pending(configuration: anytype, current: *const HandlerEnv) Body {
        std.debug.assert(configuration.addend == 1);
        const input: u32 = 1;
        return Adapter.use(&input, current);
    }
};

test "RPC-03 DECL-03 CAP-02 inferred middleware evaluates configuration once and acquires fresh service and projection for each run" {
    var h: Harness = .{};
    try h.init();
    defer h.deinit();

    var live: usize = 0;
    var first: Counts = .{};
    var second: Counts = .{};
    var gate: Gate = .{ .outcome = .{ .success = 42 } };
    const first_env: Env = .{ .memory = h.memory, .work_region = WORK, .cleanup_region = CLEANUP, .io = h.io_topo, .counts = &first, .gate = &gate };
    const second_env: Env = .{ .memory = h.memory, .work_region = WORK, .cleanup_region = CLEANUP, .io = h.io_topo, .counts = &second, .gate = &gate };
    const work_alloc = try h.memory.allocator(WORK);
    var described = fx.dsl.withRpcMiddleware(&first_env, .{
        .definition = fx.dsl.declareMetadata(.{ .use = Inferred.use, .project = Inferred.project, .acquire = Inferred.acquire }),
        .inputs = .{ .owner = try ConfigurationOwner.init(work_alloc, &live), .addend = @as(u32, 1), .acquire_failure = false, .project_failure = false, .body_failure = false },
    });
    comptime if (@TypeOf(described) != fx.Effect(u32, fx.RpcMiddlewareFailure(u8, u8), Env)) @compileError("inferred middleware changed Effect channels");
    try std.testing.expectEqual(@as(usize, 0), first.acquired);
    var a = fx.run(&first_env, described);
    var b = fx.run(&second_env, described);
    defer a.deinit();
    defer b.deinit();
    try std.testing.expectEqual(@as(u32, 42), a.success);
    try std.testing.expectEqual(@as(u32, 42), b.success);
    try std.testing.expectEqual(@as(usize, 1), first.service_closed);
    try std.testing.expectEqual(@as(usize, 1), second.service_closed);
    try std.testing.expectEqual(@as(usize, 1), live);
    described.deinit();
    try std.testing.expectEqual(@as(usize, 0), live);
}

test "RPC-05 inferred middleware keeps acquisition projection and body errors distinct and rolls back only initialized owners" {
    inline for (.{ .acquire, .project, .body }) |stage| {
        var h: Harness = .{};
        try h.init();
        defer h.deinit();

        var live: usize = 0;
        var counts: Counts = .{};
        var gate: Gate = .{ .outcome = .{ .success = 42 } };
        const env: Env = .{ .memory = h.memory, .work_region = WORK, .cleanup_region = CLEANUP, .io = h.io_topo, .counts = &counts, .gate = &gate };
        const work_alloc = try h.memory.allocator(WORK);
        var described = fx.dsl.withRpcMiddleware(&env, .{
            .definition = fx.dsl.declareMetadata(.{ .acquire = Inferred.acquire, .project = Inferred.project, .use = Inferred.use }),
            .inputs = .{ .owner = try ConfigurationOwner.init(work_alloc, &live), .addend = @as(u32, 1), .acquire_failure = stage == .acquire, .project_failure = stage == .project, .body_failure = stage == .body },
        });
        var result = fx.run(&env, described);
        described.deinit();
        defer result.deinit();
        switch (stage) {
            .acquire => try std.testing.expectEqual(@as(u8, 20), result.fail.middleware),
            .project => try std.testing.expectEqual(@as(u8, 21), result.fail.middleware),
            .body => try std.testing.expectEqual(@as(u8, 22), result.fail.domain),
            else => unreachable,
        }
        try std.testing.expectEqual(@as(usize, if (stage == .body) 1 else 0), counts.environment_closed);
        try std.testing.expectEqual(@as(usize, if (stage == .acquire) 0 else 1), counts.service_closed);
        try std.testing.expectEqual(@as(usize, 0), live);
    }
}

test "RPC-03 COMP-03 original static middleware API delegates to the same bracket and preserves exact Effect channels" {
    var h: Harness = .{};
    try h.init();
    defer h.deinit();

    const Static = struct {
        fn project(service: *const Service, env: *const Env) HandlerEnv {
            const input: u32 = 1;
            return Adapter.project(&input, service, env);
        }
        fn handle(input: *const u32, env: *const HandlerEnv) Body {
            return Body.succeed(env.service.value + input.*);
        }
    };
    var counts: Counts = .{};
    var gate: Gate = .{ .outcome = .{ .success = 42 } };
    const env: Env = .{ .memory = h.memory, .work_region = WORK, .cleanup_region = CLEANUP, .io = h.io_topo, .counts = &counts, .gate = &gate };
    const middleware = comptime fx.RpcMiddleware(Service, u8, Env).fromEffect(Acquire.fromOutcome(Adapter.acquire));
    const input: u32 = 1;
    var described = middleware.applyTo(u32, u32, u8, HandlerEnv, Static.project, Static.handle, &input, &env);
    var result = fx.run(&env, described);
    described.deinit();
    defer result.deinit();
    try std.testing.expectEqual(@as(u32, 42), result.success);
    try std.testing.expectEqual(@as(usize, 1), counts.environment_closed);
    try std.testing.expectEqual(@as(usize, 1), counts.service_closed);
}

test "RPC-05 LIFE-07 every middleware allocation failure rolls back configuration service and projected environment" {
    const Check = struct {
        fn run(allocator: std.mem.Allocator, project_failure: bool) !void {
            const backing = try allocator.alloc(u8, TOTAL_BYTES);
            defer allocator.free(backing);
            var prep = try mem.PreparingMemory.prepareBorrowed(3, memory_plan, backing);
            var prep_io = try PrepIo.prepare(&prep, .{});
            var io_topo = prep_io.seal();
            defer io_topo.deinit();
            var memory = prep.seal();
            defer memory.release();

            var live: usize = 0;
            defer std.debug.assert(live == 0);
            var counts: Counts = .{};
            var gate: Gate = .{ .outcome = .{ .success = 42 } };
            const env: Env = .{ .memory = memory, .work_region = WORK, .cleanup_region = CLEANUP, .io = io_topo, .counts = &counts, .gate = &gate };
            const work_alloc = try memory.allocator(WORK);
            var described = fx.dsl.withRpcMiddleware(&env, .{
                .definition = fx.dsl.declareMetadata(.{ .acquire = Inferred.acquire, .project = Inferred.project, .use = Inferred.use }),
                .inputs = .{ .owner = try ConfigurationOwner.init(work_alloc, &live), .addend = @as(u32, 1), .acquire_failure = false, .project_failure = project_failure, .body_failure = false },
            });
            defer described.deinit();
            var result = fx.run(&env, described);
            defer result.deinit();
            try std.testing.expectEqual(counts.acquired, counts.service_closed);
            try std.testing.expectEqual(counts.projected, counts.environment_closed);
            if (result == .die and result.die.kind == .out_of_memory) return error.OutOfMemory;
            if (project_failure) try std.testing.expectEqual(@as(u8, 21), result.fail.middleware) else try std.testing.expectEqual(@as(u32, 42), result.success);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Check.run, .{false});
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Check.run, .{true});
}
