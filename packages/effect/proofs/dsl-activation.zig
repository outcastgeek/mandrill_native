const std = @import("std");
const fx = @import("effect");
const mem = fx.memory;

const META: mem.RegionId = mem.RegionId.named("act_meta");
const WORK: mem.RegionId = mem.RegionId.named("act_work");
const CLEANUP: mem.RegionId = mem.RegionId.named("act_cleanup");
const WORK_DOMAIN: fx.io.IoDomainId = fx.io.IoDomainId.named("act_work");
const CONTROL_DOMAIN: fx.io.IoDomainId = fx.io.IoDomainId.named("act_control");

const act_io_plan = fx.io.comptimeIoPlan(2, .{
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
const PrepIo = fx.io.PreparingIo(2, act_io_plan);
const IoTopo = fx.io.IoTopology(2, act_io_plan);

const act_meta_bytes = mem.demand.partitionBytes(true, 3, &.{});
const act_work_bytes = mem.demand.partitionBytes(false, 3, &.{
    PrepIo.taskPoolAllocationSpec(WORK_DOMAIN),
    mem.AllocationSpec.of(u64, 8192),
});
const act_cleanup_bytes = mem.demand.partitionBytes(false, 3, &.{
    PrepIo.headerAllocationSpec(),
    PrepIo.taskPoolAllocationSpec(CONTROL_DOMAIN),
    mem.AllocationSpec.of(u64, 4096),
});
const act_plan = mem.comptimePlan(3, .{
    .total = mem.Bytes.new(mem.demand.sumBytes(&.{ act_meta_bytes, act_work_bytes, act_cleanup_bytes })),
    .policy = .bounded_allocation,
    .metadata_region = META,
    .partitions = .{
        .{ .id = META, .capacity = mem.Bytes.new(act_meta_bytes) },
        .{ .id = WORK, .capacity = mem.Bytes.new(act_work_bytes) },
        .{ .id = CLEANUP, .capacity = mem.Bytes.new(act_cleanup_bytes) },
    },
});
var act_backing: mem.StaticBacking(3, act_plan) = .{};

const A = fx.ClusterEntityResourcePlan;
const E = enum { invalid_token, stale, unavailable, acquisition, body, release };
const State = struct {
    acquired: usize = 0,
    released: usize = 0,
    order: [4]usize = @splat(0),
    generation: std.atomic.Value(u64) = .init(1),
    fail_second: bool = false,
    fail_body: bool = false,
    fail_release: bool = false,
    disposed: usize = 0,
};
const R = struct {
    memory: mem.Memory,
    work_region: mem.RegionId,
    cleanup_region: mem.RegionId,
    io: IoTopo,
    state: *State,
    provider: *const Service,
};
const Live = struct { allocator: std.mem.Allocator, number: usize, generation: u64 };
const Service = fx.ClusterEntityResource(*Live, E, R);
const Unit = fx.Effect(void, E, R);
const Number = fx.Effect(u32, E, R);
const Handle = fx.ResourceValue(*Live);
const Pair = struct { first: Handle, second: Handle };
const Inputs = struct {
    key: fx.OwnedSlice(u8),
    owner: struct {
        pub const effect_owned_payload = true;
        state: *State,
        pub fn deinit(self: *@This()) void {
            self.state.disposed += 1;
        }
    },
    generation: u64,
};

fn enter(data: ?*anyopaque, selected_token: A.Token, _: fx.WallInstant) A.Fence.Enter {
    const state: *State = @ptrCast(@alignCast(data.?));
    if (selected_token.generation != state.generation.load(.acquire)) return .stale;
    return .{ .held = .{ .userdata = null, .until = .never, .release_fn = struct {
        fn release(_: ?*anyopaque) void {}
    }.release } };
}

const Callbacks = struct {
    fn select(env: *const R) *const Service {
        return env.provider;
    }
    fn acquisition(_: ?*anyopaque, env: *const R, selected_token: A.Token) Service.AcquireEffect {
        return Service.AcquireEffect.fromOwned(env, selected_token, struct {
            fn allocate(value: *const A.Token, current: *const R) fx.Exit(*Live, E) {
                std.debug.assert(current.state.disposed == 0);
                if (current.state.fail_second and current.state.acquired == 1) return .{ .fail = .acquisition };
                const alloc = current.memory.allocator(current.work_region) catch
                    return .{ .die = fx.Defect.out_of_memory("activation work region unavailable") };
                const resource = alloc.create(Live) catch
                    return .{ .die = fx.Defect.out_of_memory("activation live resource allocation failed") };
                current.state.acquired += 1;
                resource.* = .{ .allocator = alloc, .number = current.state.acquired, .generation = value.generation };
                return .{ .success = resource };
            }
        }.allocate);
    }
    fn release(_: ?*anyopaque, _: *const R, resource: *Live, primary: fx.PrimaryOutcome(E)) Unit {
        _ = primary;
        return Unit.fromBorrowed(Live, resource, struct {
            fn destroy(value: *const Live, current: *const R) fx.Exit(void, E) {
                std.debug.assert(current.state.disposed == 0);
                current.state.order[current.state.released] = value.number;
                current.state.released += 1;
                value.allocator.destroy(@constCast(value));
                return if (current.state.fail_release) .{ .fail = .release } else .{ .success = {} };
            }
        }.destroy);
    }
    fn use(pair: *const Pair, selected_token: A.Token, env: *const R) Number {
        std.debug.assert(pair.first.value.generation == selected_token.generation and pair.second.value.generation == selected_token.generation);
        if (env.state.fail_body) return Number.fail(.body);
        return Number.fromBorrowed(Pair, pair, struct {
            fn run(values: *const Pair, _: *const R) fx.Exit(u32, E) {
                return .{ .success = @intCast(values.first.value.number + values.second.value.number) };
            }
        }.run);
    }
    fn second(first: Handle, _: *const R) @TypeOf(A.bindCaptured(A.acquire(select), first, third)) {
        return A.bindCaptured(A.acquire(select), first, third);
    }
    fn third(first: *const Handle, second_handle: Handle, _: *const R) @TypeOf(A.use(Pair{ .first = first.*, .second = second_handle }, use)) {
        return A.use(Pair{ .first = first.*, .second = second_handle }, use);
    }
    fn token(inputs: *const Inputs, _: *const R) A.Token {
        return .{ .address = .{ .group = "entities", .entity_key = inputs.key.items }, .owner_id = "owner", .generation = inputs.generation };
    }
    fn fence(_: *const Inputs, env: *const R) A.Fence {
        return .{ .userdata = env.state, .enter = enter };
    }
    fn now(_: *const R) fx.WallInstant {
        return .{ .unix_nanoseconds = 0 };
    }
    fn mapError(err: A.Error) E {
        return switch (err) {
            .invalid_token => .invalid_token,
            .stale => .stale,
            .unavailable => .unavailable,
        };
    }
};

const plan = A.bind(A.acquire(Callbacks.select), Callbacks.second);
fn makeInputs(env: *const R, generation: u64) !Inputs {
    const alloc = try env.memory.allocator(env.work_region);
    const key = fx.PrimaryKey.encodeDirect(alloc, "entity", &.{.{ .text = "one" }});
    if (key == .die and key.die.kind == .out_of_memory) return error.OutOfMemory;
    std.debug.assert(key == .success);
    return .{ .key = key.success, .owner = .{ .state = env.state }, .generation = generation };
}
fn described(env: *const R, values: Inputs) Number {
    return A.run(env, values, plan, .{ .token = Callbacks.token, .fence = Callbacks.fence, .now = Callbacks.now, .map_error = Callbacks.mapError });
}
const vtable: Service.VTable = .{ .acquire = Callbacks.acquisition, .release = Callbacks.release };

test "ENTITY-01 ENTITY-04 COMP-02 activation plans retain one token through nested resources" {
    var prep = try mem.PreparingMemory.prepareBorrowed(3, act_plan, act_backing.slice());
    var prep_io = try PrepIo.prepare(&prep, .{});
    var topo = prep_io.seal();
    defer topo.deinit();
    var memory = prep.seal();
    defer memory.release();

    var state: State = .{};
    const provider = Service.fromProvider(null, &vtable);
    const env: R = .{
        .memory = memory,
        .work_region = WORK,
        .cleanup_region = CLEANUP,
        .io = topo,
        .state = &state,
        .provider = &provider,
    };
    var program = described(&env, try makeInputs(&env, 1));
    var result = fx.run(&env, program);
    program.deinit();
    defer result.deinit();
    try std.testing.expectEqual(@as(usize, 1), state.disposed);
    try std.testing.expectEqual(state.acquired, state.released);
    try std.testing.expectEqual(@as(u32, 3), result.success);
    try std.testing.expectEqualSlices(usize, &.{ 2, 1 }, state.order[0..2]);
}

test "ENTITY-04 ENTITY-05 later acquisition and body failures unwind in reverse and retain multiple cleanup failures" {
    inline for (.{ false, true }) |second_fails| {
        var prep = try mem.PreparingMemory.prepareBorrowed(3, act_plan, act_backing.slice());
        var prep_io = try PrepIo.prepare(&prep, .{});
        var topo = prep_io.seal();
        defer topo.deinit();
        var memory = prep.seal();
        defer memory.release();

        var state: State = .{ .fail_second = second_fails, .fail_body = !second_fails, .fail_release = true };
        const provider = Service.fromProvider(null, &vtable);
        const env: R = .{
            .memory = memory,
            .work_region = WORK,
            .cleanup_region = CLEANUP,
            .io = topo,
            .state = &state,
            .provider = &provider,
        };
        var program = described(&env, try makeInputs(&env, 1));
        defer program.deinit();
        var result = fx.run(&env, program);
        defer result.deinit();
        try std.testing.expect(result == .finalization_failed);
        try std.testing.expectEqual(if (second_fails) E.acquisition else E.body, result.finalization_failed.primary.failed);
        try std.testing.expectEqual(E.release, result.finalization_failed.first.release_failure);
        if (!second_fails) try std.testing.expect(result.finalization_failed.rest != null);
        try std.testing.expectEqual(state.acquired, state.released);
    }
}

test "ENTITY-03 stale generations reject operations and a fresh activation reacquires resources" {
    var prep = try mem.PreparingMemory.prepareBorrowed(3, act_plan, act_backing.slice());
    var prep_io = try PrepIo.prepare(&prep, .{});
    var topo = prep_io.seal();
    defer topo.deinit();
    var memory = prep.seal();
    defer memory.release();

    var state: State = .{};
    const provider = Service.fromProvider(null, &vtable);
    const env: R = .{
        .memory = memory,
        .work_region = WORK,
        .cleanup_region = CLEANUP,
        .io = topo,
        .state = &state,
        .provider = &provider,
    };
    var old = described(&env, try makeInputs(&env, 1));
    state.generation.store(2, .release);
    var stale = fx.run(&env, old);
    old.deinit();
    defer stale.deinit();
    try std.testing.expect(stale == .fail and stale.fail == .stale);
    try std.testing.expectEqual(@as(usize, 0), state.acquired);
    state.disposed = 0;
    var fresh = described(&env, try makeInputs(&env, 2));
    var current = fx.run(&env, fresh);
    fresh.deinit();
    defer current.deinit();
    try std.testing.expect(current == .success);
    try std.testing.expectEqual(@as(usize, 2), state.acquired);
    try std.testing.expectEqual(state.acquired, state.released);
}

test "ENTITY-01 ENTITY-03 activation branches reuse configuration while reacquiring independent live resources" {
    var prep = try mem.PreparingMemory.prepareBorrowed(3, act_plan, act_backing.slice());
    var prep_io = try PrepIo.prepare(&prep, .{});
    var topo = prep_io.seal();
    defer topo.deinit();
    var memory = prep.seal();
    defer memory.release();

    const Selection = struct {
        fn predicate(value: *const bool, _: A.Token, _: *const R) fx.Effect(bool, E, R) {
            return fx.Effect(bool, E, R).succeed(value.*);
        }
        fn unused(_: *const void, _: A.Token, _: *const R) Number {
            return Number.fail(.body);
        }
    };
    const branched = A.branch(A.use(true, Selection.predicate), plan, A.use(@as(void, {}), Selection.unused));
    var state: State = .{};
    const provider = Service.fromProvider(null, &vtable);
    const env: R = .{
        .memory = memory,
        .work_region = WORK,
        .cleanup_region = CLEANUP,
        .io = topo,
        .state = &state,
        .provider = &provider,
    };
    var program = A.run(&env, try makeInputs(&env, 1), branched, .{ .token = Callbacks.token, .fence = Callbacks.fence, .now = Callbacks.now, .map_error = Callbacks.mapError });
    for (0..2) |n| {
        var result = fx.run(&env, program);
        defer result.deinit();
        try std.testing.expectEqual(@as(u32, @intCast(3 + n * 4)), result.success);
        try std.testing.expectEqual(@as(usize, 0), state.disposed);
    }
    program.deinit();
    try std.testing.expectEqual(@as(usize, 1), state.disposed);
    try std.testing.expectEqualSlices(usize, &.{ 2, 1, 4, 3 }, &state.order);
}

test "ENTITY-01 DECL-01 INF-08 entity roles infer the completed native handler and registry identity" {
    var prep = try mem.PreparingMemory.prepareBorrowed(3, act_plan, act_backing.slice());
    var prep_io = try PrepIo.prepare(&prep, .{});
    var topo = prep_io.seal();
    defer topo.deinit();
    var memory = prep.seal();
    defer memory.release();

    const Env = struct { memory: mem.Memory, work_region: mem.RegionId, io: IoTopo, request: i64 };
    const Handlers = struct {
        fn body(value: *const i64, _: *const Env) fx.Effect(i64, void, Env) {
            return fx.Effect(i64, void, Env).succeed(value.* + 1);
        }
        fn request(env: *const Env) *const i64 {
            return &env.request;
        }
    };
    const integer = fx.JsonCodec.signed_integer;
    const nothing = fx.JsonCodec.null_value;
    const handler = comptime fx.dsl.entity(.{ .group = "accounts", .version = 3, .request = integer, .success = integer, .failure = nothing, .handler = Handlers.body });
    const previous = fx.ClusterEntityBuilder(void, Env).begin("accounts", 3).request(integer).success(integer).failure(nothing).handledBy(Handlers.body);
    comptime if (@TypeOf(handler) != @TypeOf(previous)) @compileError("named entity must retain native handler identity");
    const Registry = fx.ClusterEntityRegistry(.{handler});
    try std.testing.expectEqual(@as(usize, 0), Registry.resolve("accounts", 3).ok);
    const env: Env = .{ .memory = memory, .work_region = WORK, .io = topo, .request = 21 };
    const program = comptime handler.invoke(Handlers.request);
    comptime if (@TypeOf(program) != fx.Effect(i64, void, Env)) @compileError("entity invocation must remain exact Effect");
    var result = fx.run(&env, program);
    defer result.deinit();
    try std.testing.expectEqual(@as(i64, 22), result.success);
}
