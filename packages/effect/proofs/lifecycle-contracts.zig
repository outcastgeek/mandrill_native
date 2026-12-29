const std = @import("std");
const fx = @import("effect");
const mem = fx.memory;

const META: mem.RegionId = mem.RegionId.named("lc_meta");
const WORK: mem.RegionId = mem.RegionId.named("lc_work");
const CLEANUP: mem.RegionId = mem.RegionId.named("lc_cleanup");
const CONTROL_DOMAIN: fx.io.IoDomainId = fx.io.IoDomainId.named("lc_control");
const WORK_DOMAIN: fx.io.IoDomainId = fx.io.IoDomainId.named("lc_work");

const lc_io_plan = fx.io.comptimeIoPlan(2, .{
    .control = CONTROL_DOMAIN,
    .domains = .{
        .{
            .id = WORK_DOMAIN,
            .kind = .threaded,
            .capabilities = .{ .threaded = true, .cpu_parallel = true, .blocking_safe = true },
            .region = WORK,
            .maximum_owned = 16,
        },
        .{
            .id = CONTROL_DOMAIN,
            .kind = .threaded,
            .capabilities = .{ .threaded = true, .control = true },
            .region = CLEANUP,
            .maximum_owned = 8,
        },
    },
});
const PrepIo = fx.io.PreparingIo(2, lc_io_plan);
const IoTopo = fx.io.IoTopology(2, lc_io_plan);

const lc_meta_bytes = mem.demand.partitionBytes(true, 3, &.{});
const lc_work_bytes = mem.demand.partitionBytes(false, 3, &.{
    PrepIo.taskPoolAllocationSpec(WORK_DOMAIN),
    mem.AllocationSpec.slice(u8, 256 * 1024, @alignOf(u64)),
});
const lc_cleanup_bytes = mem.demand.partitionBytes(false, 3, &.{
    PrepIo.headerAllocationSpec(),
    PrepIo.taskPoolAllocationSpec(CONTROL_DOMAIN),
    mem.AllocationSpec.slice(u8, 128 * 1024, @alignOf(u64)),
});
const lc_plan = mem.comptimePlan(3, .{
    .total = mem.Bytes.new(mem.demand.sumBytes(&.{ lc_meta_bytes, lc_work_bytes, lc_cleanup_bytes })),
    .policy = .bounded_allocation,
    .metadata_region = META,
    .partitions = .{
        .{ .id = META, .capacity = mem.Bytes.new(lc_meta_bytes) },
        .{ .id = WORK, .capacity = mem.Bytes.new(lc_work_bytes) },
        .{ .id = CLEANUP, .capacity = mem.Bytes.new(lc_cleanup_bytes) },
    },
});
var lc_backing: mem.StaticBacking(3, lc_plan) = .{};

const E = enum { expected, cleanup };
const State = struct {
    calls: std.atomic.Value(usize) = .init(0),
    releases: std.atomic.Value(usize) = .init(0),
    entered: std.Io.Event = .unset,
    disposed: std.Io.Event = .unset,
    time_ns: std.atomic.Value(u64) = .init(0),
    validation_ok: bool = true,

    fn nowNs(data: ?*anyopaque) u64 {
        const self: *@This() = @ptrCast(@alignCast(data.?));
        return self.time_ns.load(.acquire);
    }
};

const Env = struct {
    memory: mem.Memory,
    work_region: mem.RegionId,
    cleanup_region: mem.RegionId,
    io: IoTopo,
    cancellation: *fx.Cancellation,
    state: *State,
};

const P = fx.Effect(u32, E, Env);
const Unit = fx.Effect(void, E, Env);
const C = fx.Cache(u32, u32, E, CONTROL_DOMAIN);
const PoolT = fx.Pool(u32, E, CONTROL_DOMAIN);

fn keyEql(a: u32, b: u32) bool {
    return a == b;
}

fn cacheConfig(state: *State, ttl_ns: ?u64, capacity: usize) fx.CacheConfig(u32, E) {
    return .{
        .capacity = capacity,
        .ttl_ns = ttl_ns,
        .key_eql = keyEql,
        .clock_ctx = state,
        .now_ns_fn = State.nowNs,
    };
}

fn loadDouble(state: *State, key: u32) fx.Result(u32, E) {
    _ = state.calls.fetchAdd(1, .acq_rel);
    return .{ .ok = key * 2 };
}

test "cache caches settled values, expires by clock TTL, and invalidates cleanly" {
    var prep = try mem.PreparingMemory.prepareBorrowed(3, lc_plan, lc_backing.slice());
    var prep_io = try PrepIo.prepare(&prep, .{});
    var topo = prep_io.seal();
    defer topo.deinit();
    var memory = prep.seal();
    defer memory.release();
    const alloc = try memory.allocator(WORK);

    var state: State = .{};
    var cache = try C.prepare(alloc, topo.controlIo(), cacheConfig(&state, std.time.ns_per_s, 2));
    defer cache.deinit(alloc);
    defer cache.shutdown();

    var first = try cache.get(1, &state, loadDouble, null);
    defer first.deinit();
    try std.testing.expectEqual(@as(u32, 2), first.result.ok);
    try std.testing.expectEqual(@as(usize, 1), state.calls.load(.acquire));

    state.time_ns.store(std.time.ns_per_s / 2, .release);
    var second = try cache.get(1, &state, loadDouble, null);
    defer second.deinit();
    try std.testing.expectEqual(@as(u32, 2), second.result.ok);
    try std.testing.expectEqual(@as(usize, 1), state.calls.load(.acquire));

    state.time_ns.store(std.time.ns_per_s, .release);
    var third = try cache.get(1, &state, loadDouble, null);
    defer third.deinit();
    try std.testing.expectEqual(@as(u32, 2), third.result.ok);
    try std.testing.expectEqual(@as(usize, 2), state.calls.load(.acquire));

    cache.invalidate(1);
    var fourth = try cache.get(1, &state, loadDouble, null);
    defer fourth.deinit();
    try std.testing.expectEqual(@as(u32, 2), fourth.result.ok);
    try std.testing.expectEqual(@as(usize, 3), state.calls.load(.acquire));
}

test "cache capacity evicts the least recently accessed settled entry" {
    var prep = try mem.PreparingMemory.prepareBorrowed(3, lc_plan, lc_backing.slice());
    var prep_io = try PrepIo.prepare(&prep, .{});
    var topo = prep_io.seal();
    defer topo.deinit();
    var memory = prep.seal();
    defer memory.release();
    const alloc = try memory.allocator(WORK);

    var state: State = .{};
    var cache = try C.prepare(alloc, topo.controlIo(), cacheConfig(&state, null, 2));
    defer cache.deinit(alloc);
    defer cache.shutdown();

    for ([_]u32{ 1, 2, 1, 3, 1, 2 }) |k| {
        _ = state.time_ns.fetchAdd(1, .acq_rel);
        var entry = try cache.get(k, &state, loadDouble, null);
        defer entry.deinit();
        try std.testing.expectEqual(k * 2, entry.result.ok);
    }
    try std.testing.expectEqual(@as(usize, 4), state.calls.load(.acquire));
}

fn poolCreate(ctx: ?*anyopaque) fx.Result(u32, E) {
    const state: *State = @ptrCast(@alignCast(ctx.?));
    return .{ .ok = @intCast(state.calls.fetchAdd(1, .acq_rel)) };
}

fn poolDestroy(ctx: ?*anyopaque, _: *u32) void {
    const state: *State = @ptrCast(@alignCast(ctx.?));
    _ = state.releases.fetchAdd(1, .acq_rel);
}

fn poolValidate(ctx: ?*anyopaque, _: *const u32) bool {
    const state: *State = @ptrCast(@alignCast(ctx.?));
    return state.validation_ok;
}

test "pool leases, releases, discards, validates, and shuts down cleanly" {
    var prep = try mem.PreparingMemory.prepareBorrowed(3, lc_plan, lc_backing.slice());
    var prep_io = try PrepIo.prepare(&prep, .{});
    var topo = prep_io.seal();
    defer topo.deinit();
    var memory = prep.seal();
    defer memory.release();
    const alloc = try memory.allocator(WORK);

    var state: State = .{};
    var pool = try PoolT.prepare(
        alloc,
        topo.controlIo(),
        .{ .capacity = 2, .min_idle = 1, .validation = .on_borrow, .max_waiters = 4 },
        .{ .ctx = &state, .create_fn = poolCreate, .destroy_fn = poolDestroy, .validate_fn = poolValidate },
    );
    defer pool.deinit(alloc);
    defer pool.shutdown();

    const first_res = try pool.acquire(null);
    var first = first_res.ok;
    const v1 = first.resource().*;
    const second_res = try pool.acquire(null);
    var second = second_res.ok;
    const v2 = second.resource().*;
    try std.testing.expect(v1 != v2);

    first.release();
    second.discard();
    try std.testing.expectEqual(@as(usize, 1), state.releases.load(.acquire));

    state.validation_ok = false;
    const third_res = try pool.acquire(null);
    var third = third_res.ok;
    defer third.release();
    try std.testing.expect(third.resource().* != v1);
    try std.testing.expectEqual(@as(usize, 2), state.releases.load(.acquire));
}

test "closed scope immediately releases a late resource and retains release failure" {
    var prep = try mem.PreparingMemory.prepareBorrowed(3, lc_plan, lc_backing.slice());
    var prep_io = try PrepIo.prepare(&prep, .{});
    var topo = prep_io.seal();
    defer topo.deinit();
    var memory = prep.seal();
    defer memory.release();
    const cleanup_alloc = try memory.allocator(CLEANUP);

    var cancellation: fx.Cancellation = .{};
    var state: State = .{};
    const env: Env = .{
        .memory = memory,
        .work_region = WORK,
        .cleanup_region = CLEANUP,
        .io = topo,
        .cancellation = &cancellation,
        .state = &state,
    };

    var scope = fx.Scope(E, CONTROL_DOMAIN).init(cleanup_alloc, topo.controlIo());
    defer scope.deinit();
    var storage = fx.CleanupStorage(E).init(cleanup_alloc);
    defer storage.deinit();
    scope.drain(&storage);
    const late = (comptime P.succeed(1)).scopeAcquire(&scope, struct {
        fn release(_: u32, current: *const Env) Unit {
            _ = current.state.releases.fetchAdd(1, .acq_rel);
            return Unit.fail(.cleanup);
        }
    }.release);
    var result = fx.run(&env, late);
    defer result.deinit();
    try std.testing.expect(result == .finalization_failed);
    try std.testing.expect(result.finalization_failed.primary == .was_interrupted);
    try std.testing.expectEqual(E.cleanup, result.finalization_failed.first.release_failure);
    try std.testing.expectEqual(@as(usize, 1), state.releases.load(.acquire));
}

const Iterator = struct { yielded: bool = false };
const StreamFixture = struct {
    fn create(env: *const Env) fx.Exit(*Iterator, E) {
        const alloc = env.memory.allocator(env.work_region) catch
            return .{ .die = fx.Defect.out_of_memory("stream work region unavailable") };
        const iterator = alloc.create(Iterator) catch
            return .{ .die = fx.Defect.out_of_memory("stream iterator allocation failed") };
        iterator.* = .{};
        _ = env.state.calls.fetchAdd(1, .acq_rel);
        return .{ .success = iterator };
    }
    fn next(iterator: *const Iterator, env: *const Env) fx.Exit(fx.Chunk(u32), E) {
        if (iterator.yielded) return .{ .success = .end };
        @constCast(iterator).yielded = true;
        const alloc = env.memory.allocator(env.work_region) catch
            return .{ .die = fx.Defect.out_of_memory("stream work region unavailable") };
        const values = alloc.dupe(u32, &.{ 1, 2, 3 }) catch
            return .{ .die = fx.Defect.out_of_memory("stream chunk allocation failed") };
        return .{ .success = .{ .owned = .{ .items = values, .allocator = alloc } } };
    }
    fn pull(iterator: *Iterator) fx.Effect(fx.Chunk(u32), E, Env) {
        return fx.Effect(fx.Chunk(u32), E, Env).fromBorrowed(Iterator, iterator, next);
    }
    fn release(iterator: *Iterator) Unit {
        return Unit.fromBorrowed(Iterator, iterator, close);
    }
    fn close(iterator: *const Iterator, env: *const Env) fx.Exit(void, E) {
        const alloc = env.memory.allocator(env.work_region) catch
            return .{ .die = fx.Defect.out_of_memory("stream work region unavailable") };
        alloc.destroy(@constCast(iterator));
        _ = env.state.releases.fetchAdd(1, .acq_rel);
        return .{ .fail = .cleanup };
    }
    fn map(value: u32, _: *const Env) P {
        return if (value == 2) P.fail(.expected) else P.succeed(value);
    }
};

test "owning stream chunks retain mapper failure and disposal failure on independent reruns" {
    var prep = try mem.PreparingMemory.prepareBorrowed(3, lc_plan, lc_backing.slice());
    var prep_io = try PrepIo.prepare(&prep, .{});
    var topo = prep_io.seal();
    defer topo.deinit();
    var memory = prep.seal();
    defer memory.release();

    var cancellation: fx.Cancellation = .{};
    var state: State = .{};
    const env: Env = .{
        .memory = memory,
        .work_region = WORK,
        .cleanup_region = CLEANUP,
        .io = topo,
        .cancellation = &cancellation,
        .state = &state,
    };
    const stream = comptime fx.Stream(u32, E, Env).fromManagedPull(
        fx.Effect(*Iterator, E, Env).fromOutcome(StreamFixture.create),
        StreamFixture.pull,
        StreamFixture.release,
    ).mapEffect(u32, StreamFixture.map);
    for (0..2) |_| {
        var result = fx.run(&env, stream.runCollect(3));
        defer result.deinit();
        try std.testing.expect(result == .finalization_failed);
        try std.testing.expectEqual(E.expected, result.finalization_failed.primary.failed);
        try std.testing.expectEqual(E.cleanup, result.finalization_failed.first.release_failure);
    }
    try std.testing.expectEqual(@as(usize, 2), state.calls.load(.acquire));
    try std.testing.expectEqual(@as(usize, 2), state.releases.load(.acquire));
}
