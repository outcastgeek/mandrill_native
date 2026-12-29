const std = @import("std");
const fx = @import("effect");
const mem = fx.memory;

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
        .maximum_owned = 8,
    }},
});
const PrepIo = fx.io.PreparingIo(1, io_plan);
const IoTopo = fx.io.IoTopology(1, io_plan);

const E = enum { expected, capacity };

const Env = struct {
    memory: mem.Memory,
    io: IoTopo,
    work_region: mem.RegionId = WORK,
    cleanup_region: mem.RegionId = CLEANUP,
};
const P = fx.Effect(u32, E, Env);
const Unit = fx.Effect(void, E, Env);

const META_BYTES = mem.demand.partitionBytes(true, 3, &.{});
const WORK_BYTES = mem.demand.partitionBytes(false, 3, &.{
    mem.AllocationSpec.of(u64, 1024),
});
const CLEANUP_BYTES = mem.demand.partitionBytes(false, 3, &.{
    PrepIo.headerAllocationSpec(),
    PrepIo.taskPoolAllocationSpec(CONTROL),
    mem.AllocationSpec.of(u64, 256),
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

const Counts = struct {
    live: std.atomic.Value(usize) = .init(1),
    configured: std.atomic.Value(usize) = .init(0),
    loaded: std.atomic.Value(usize) = .init(0),
    validated: std.atomic.Value(usize) = .init(0),
    disposed: std.atomic.Value(usize) = .init(0),
    values: std.atomic.Value(usize) = .init(0),
};

const Owner = struct {
    pub const effect_owned_payload = true;
    counts: *Counts,
    pub fn deinit(self: *@This()) void {
        std.debug.assert(self.counts.live.fetchSub(1, .acq_rel) == 1);
    }
};

const Inputs = struct {
    owner: Owner,
    multiplier: u32,
    invalid_policy: bool = false,
    ttl_ns: ?u64 = null,
    fail_after_first_create: bool = false,
    fail_validation: bool = false,
    fail_disposal: bool = false,
    clock_ctx: ?*anyopaque = null,
    now_ns_fn: ?*const fn (?*anyopaque) u64 = null,
};

fn keyEql(a: u32, b: u32) bool {
    return a == b;
}

fn cacheFailure(_: E) bool {
    return false;
}

const CacheRoles = struct {
    fn configure(inputs: *const Inputs, _: *const Env) fx.CacheConfig(u32, E) {
        _ = inputs.owner.counts.configured.fetchAdd(1, .monotonic);
        return .{
            .capacity = if (inputs.invalid_policy) 0 else 2,
            .ttl_ns = inputs.ttl_ns,
            .key_eql = keyEql,
            .cache_failure = cacheFailure,
            .clock_ctx = inputs.clock_ctx,
            .now_ns_fn = inputs.now_ns_fn,
        };
    }
    fn load(inputs: *const Inputs, key: u32, _: *const Env) P {
        if (inputs.owner.counts.live.load(.acquire) != 1) return P.die(fx.Defect.init(.explicit, "cache capture ended before loader"));
        _ = inputs.owner.counts.loaded.fetchAdd(1, .monotonic);
        return P.succeed(key * inputs.multiplier);
    }
};

const DepCacheType = fx.DependencyCache(u32, u32, u32, E, CONTROL);
const DepConfig = struct {
    config: fx.CacheConfig(u32, E),
    max_deps_per_entry: usize,
    dep_eql: *const fn (u32, u32) bool,
};
const DependencyRoles = struct {
    fn configure(inputs: *const Inputs, env: *const Env) DepConfig {
        return .{
            .config = CacheRoles.configure(inputs, env),
            .max_deps_per_entry = 2,
            .dep_eql = keyEql,
        };
    }
    fn load(inputs: *const Inputs, key: u32, _: *const Env) fx.Effect(DepCacheType.LoadedValue, E, Env) {
        if (inputs.owner.counts.live.load(.acquire) != 1) {
            return fx.Effect(DepCacheType.LoadedValue, E, Env).die(fx.Defect.init(.explicit, "dependency capture ended before loader"));
        }
        _ = inputs.owner.counts.loaded.fetchAdd(1, .monotonic);
        const deps = [_]u32{ key % 2, key % 2 + 2 };
        return fx.Effect(DepCacheType.LoadedValue, E, Env).succeed(.{
            .value = key * inputs.multiplier,
            .deps = &deps,
        });
    }
};

const PoolRoles = struct {
    fn configure(inputs: *const Inputs, _: *const Env) fx.PoolConfig {
        _ = inputs.owner.counts.configured.fetchAdd(1, .monotonic);
        return .{
            .capacity = if (inputs.invalid_policy) 0 else 2,
            .idle_ttl_ns = inputs.ttl_ns,
            .validation = .both,
            .clock_ctx = inputs.clock_ctx,
            .now_ns_fn = inputs.now_ns_fn,
        };
    }
    fn create(inputs: *const Inputs, _: *const Env) P {
        if (inputs.owner.counts.live.load(.acquire) != 1) return P.die(fx.Defect.init(.explicit, "pool capture ended before creation"));
        const ordinal = inputs.owner.counts.loaded.fetchAdd(1, .monotonic);
        if (inputs.fail_after_first_create and ordinal != 0) return P.fail(.expected);
        return P.succeed(@as(u32, @intCast(ordinal)) + inputs.multiplier);
    }
    fn validate(inputs: *const Inputs, _: u32, _: *const Env) fx.Effect(bool, E, Env) {
        if (inputs.owner.counts.live.load(.acquire) != 1) return fx.Effect(bool, E, Env).die(fx.Defect.init(.explicit, "pool capture ended before validation"));
        _ = inputs.owner.counts.validated.fetchAdd(1, .monotonic);
        return if (inputs.fail_validation) fx.Effect(bool, E, Env).fail(.expected) else fx.Effect(bool, E, Env).succeed(true);
    }
    fn dispose(inputs: *const Inputs, _: u32, _: *const Env) Unit {
        return Unit.fromBorrowed(Inputs, inputs, struct {
            fn run(value: *const Inputs, _: *const Env) fx.Exit(void, E) {
                if (value.owner.counts.live.load(.acquire) != 1) return .{ .die = fx.Defect.init(.explicit, "pool capture ended before disposal") };
                _ = value.owner.counts.disposed.fetchAdd(1, .monotonic);
                if (value.fail_disposal) return .{ .fail = .capacity };
                return .{ .success = {} };
            }
        }.run);
    }
};

fn closeScope(scope: *fx.Scope(E, CONTROL), env: *const Env) !void {
    var result = fx.run(env, fx.Dsl(E, Env).closeScope(scope));
    defer result.deinit();
    scope.deinit();
    try std.testing.expect(result == .success);
}

test "FAC-03 CAP-04 inferred cache roles retain generated captures after description teardown and preserve invalidation" {
    var backing: mem.StaticBacking(3, memory_plan) = .{};
    var prep = try mem.PreparingMemory.prepareBorrowed(3, memory_plan, backing.slice());
    var prep_io = try PrepIo.prepare(&prep, .{});
    var io_topo = prep_io.seal();
    defer io_topo.deinit();
    var memory = prep.seal();
    defer memory.release();

    const env: Env = .{ .memory = memory, .io = io_topo };
    var counts: Counts = .{};
    var scope = fx.Scope(E, CONTROL).init(try memory.allocator(CLEANUP), io_topo.controlIo());
    var described = fx.dsl.makeCache(CONTROL, &env, &scope, Inputs{ .owner = .{ .counts = &counts }, .multiplier = 3 }, .{ .load = CacheRoles.load, .configure = CacheRoles.configure });
    comptime if (@TypeOf(described) != fx.Effect(*fx.Cache(u32, u32, E, CONTROL), E, Env)) @compileError("cache facade must return exact Effect");
    try std.testing.expectEqual(@as(usize, 0), counts.configured.load(.acquire));
    const LoaderCtx = struct { counts: *Counts, multiplier: u32 };
    const load_fn = struct {
        fn load(ctx: *const LoaderCtx, key: u32) fx.Result(u32, E) {
            _ = ctx.counts.loaded.fetchAdd(1, .monotonic);
            return .{ .ok = key * ctx.multiplier };
        }
    }.load;
    const loader_ctx: LoaderCtx = .{ .counts = &counts, .multiplier = 3 };
    var used = described.flatMapCapturedOwned(&env, bool, loader_ctx, struct {
        fn check(ctx: *const LoaderCtx, c: *fx.Cache(u32, u32, E, CONTROL), _: *const Env) fx.Effect(bool, E, Env) {
            for (0..2) |_| {
                const res = c.get(7, ctx, load_fn, null) catch return fx.Effect(bool, E, Env).fail(.capacity);
                std.debug.assert(res.result.ok == 21);
            }
            std.debug.assert(ctx.counts.loaded.load(.acquire) == 1);
            c.invalidate(7);
            const reloaded = c.get(7, ctx, load_fn, null) catch return fx.Effect(bool, E, Env).fail(.capacity);
            std.debug.assert(reloaded.result.ok == 21);
            return fx.Effect(bool, E, Env).succeed(true);
        }
    }.check);
    var made = fx.run(&env, used);
    used.deinit();
    defer made.deinit();
    try std.testing.expect(made == .success and made.success);
    try std.testing.expectEqual(@as(usize, 2), counts.loaded.load(.acquire));
    try std.testing.expectEqual(@as(usize, 1), counts.configured.load(.acquire));
    try std.testing.expectEqual(@as(usize, 1), counts.live.load(.acquire));
    try closeScope(&scope, &env);
    try std.testing.expectEqual(@as(usize, 0), counts.live.load(.acquire));
}

test "FAC-03 FAC-07 dependency cache selects policy once across repeated loads and dependency invalidation" {
    var backing: mem.StaticBacking(3, memory_plan) = .{};
    var prep = try mem.PreparingMemory.prepareBorrowed(3, memory_plan, backing.slice());
    var prep_io = try PrepIo.prepare(&prep, .{});
    var io_topo = prep_io.seal();
    defer io_topo.deinit();
    var memory = prep.seal();
    defer memory.release();

    const env: Env = .{ .memory = memory, .io = io_topo };
    var counts: Counts = .{};
    var scope = fx.Scope(E, CONTROL).init(try memory.allocator(CLEANUP), io_topo.controlIo());
    var described = fx.dsl.makeDependencyCache(CONTROL, &env, &scope, Inputs{ .owner = .{ .counts = &counts }, .multiplier = 3 }, .{ .load = DependencyRoles.load, .configure = DependencyRoles.configure });
    comptime if (@TypeOf(described) != fx.Effect(*DepCacheType, E, Env)) @compileError("dependency cache facade must return exact Effect");
    try std.testing.expectEqual(@as(usize, 0), counts.configured.load(.acquire));
    const LoaderCtx = struct { counts: *Counts, multiplier: u32 };
    const load_fn = struct {
        fn load(ctx: *const LoaderCtx, key: u32) fx.Result(DepCacheType.LoadedValue, E) {
            _ = ctx.counts.loaded.fetchAdd(1, .monotonic);
            return .{ .ok = .{ .value = key * ctx.multiplier, .deps = &.{1} } };
        }
    }.load;
    const loader_ctx: LoaderCtx = .{ .counts = &counts, .multiplier = 3 };
    var used = described.flatMapCapturedOwned(&env, bool, loader_ctx, struct {
        fn check(ctx: *const LoaderCtx, c: *DepCacheType, _: *const Env) fx.Effect(bool, E, Env) {
            for (0..2) |_| {
                const res = c.get(7, ctx, load_fn, null) catch return fx.Effect(bool, E, Env).fail(.capacity);
                std.debug.assert(res.result.ok == 21);
            }
            std.debug.assert(ctx.counts.loaded.load(.acquire) == 1);
            c.invalidateDependency(1);
            const reloaded = c.get(7, ctx, load_fn, null) catch return fx.Effect(bool, E, Env).fail(.capacity);
            std.debug.assert(reloaded.result.ok == 21);
            return fx.Effect(bool, E, Env).succeed(true);
        }
    }.check);
    var made = fx.run(&env, used);
    used.deinit();
    defer made.deinit();
    try std.testing.expect(made == .success and made.success);
    try std.testing.expectEqual(@as(usize, 2), counts.loaded.load(.acquire));
    try std.testing.expectEqual(@as(usize, 1), counts.configured.load(.acquire));
    try closeScope(&scope, &env);
    try std.testing.expectEqual(@as(usize, 0), counts.live.load(.acquire));
}

test "FAC-04 CAP-04 inferred pool factories retain captures through validation leases discard and shutdown" {
    var backing: mem.StaticBacking(3, memory_plan) = .{};
    var prep = try mem.PreparingMemory.prepareBorrowed(3, memory_plan, backing.slice());
    var prep_io = try PrepIo.prepare(&prep, .{});
    var io_topo = prep_io.seal();
    defer io_topo.deinit();
    var memory = prep.seal();
    defer memory.release();

    const env: Env = .{ .memory = memory, .io = io_topo };
    var counts: Counts = .{};
    var scope = fx.Scope(E, CONTROL).init(try memory.allocator(CLEANUP), io_topo.controlIo());
    var described = fx.dsl.makePool(&env, &scope, Inputs{ .owner = .{ .counts = &counts }, .multiplier = 3 }, .{ .create = PoolRoles.create, .configure = PoolRoles.configure, .dispose = PoolRoles.dispose, .validate = PoolRoles.validate });
    comptime if (@TypeOf(described) != fx.Effect(*fx.Pool(u32, E, CONTROL), E, Env)) @compileError("pool facade must return exact Effect");
    try std.testing.expectEqual(@as(usize, 0), counts.configured.load(.acquire));
    var used = described.mapOwned(&env, struct {
        fn check(pool: *fx.Pool(u32, E, CONTROL)) bool {
            var first = (pool.acquire(null) catch return false).ok;
            var second = (pool.acquire(null) catch {
                first.release();
                return false;
            }).ok;
            const distinct = first.resourceConst().* != second.resourceConst().*;
            first.release();
            second.discard();
            return distinct;
        }
    }.check);
    var made = fx.run(&env, used);
    used.deinit();
    defer made.deinit();
    try std.testing.expect(made == .success and made.success);
    try std.testing.expect(counts.validated.load(.acquire) >= 1);
    try std.testing.expectEqual(@as(usize, 1), counts.live.load(.acquire));
    try std.testing.expectEqual(@as(usize, 1), counts.configured.load(.acquire));
    try closeScope(&scope, &env);
    try std.testing.expectEqual(@as(usize, 0), counts.live.load(.acquire));
    try std.testing.expectEqual(@as(usize, 2), counts.disposed.load(.acquire));
}

test "FAC-03 FAC-04 FAC-07 invalid runtime cache dependency and pool policy rejects cleanly" {
    inline for (.{ .cache, .dependent, .pool }) |facility| {
        var backing: mem.StaticBacking(3, memory_plan) = .{};
        var prep = try mem.PreparingMemory.prepareBorrowed(3, memory_plan, backing.slice());
        var prep_io = try PrepIo.prepare(&prep, .{});
        var io_topo = prep_io.seal();
        defer io_topo.deinit();
        var memory = prep.seal();
        defer memory.release();

        const env: Env = .{ .memory = memory, .io = io_topo };
        var counts: Counts = .{};
        var scope = fx.Scope(E, CONTROL).init(try memory.allocator(CLEANUP), io_topo.controlIo());
        const inputs: Inputs = .{ .owner = .{ .counts = &counts }, .multiplier = 3, .invalid_policy = true };
        var described = switch (facility) {
            .cache => fx.dsl.makeCache(CONTROL, &env, &scope, inputs, .{ .configure = CacheRoles.configure, .load = CacheRoles.load }),
            .dependent => fx.dsl.makeDependencyCache(CONTROL, &env, &scope, inputs, .{ .configure = DependencyRoles.configure, .load = DependencyRoles.load }),
            .pool => fx.dsl.makePool(&env, &scope, inputs, .{ .configure = PoolRoles.configure, .create = PoolRoles.create, .validate = PoolRoles.validate, .dispose = PoolRoles.dispose }),
            else => unreachable,
        };
        var ok_eff = described.mapOwned(&env, struct {
            fn ok(_: @TypeOf(described).Success) bool {
                return true;
            }
        }.ok);
        var result = fx.run(&env, ok_eff);
        ok_eff.deinit();
        defer result.deinit();
        try std.testing.expect(result == .die and result.die.kind == .invalid_configuration);
        try closeScope(&scope, &env);
        try std.testing.expectEqual(@as(usize, 0), counts.live.load(.acquire));
        try std.testing.expectEqual(@as(usize, 1), counts.configured.load(.acquire));
    }
}

test "FAC-03 CAP-11 captured cache TTL follows caller clock and reloads only at expiry" {
    const FakeClock = struct {
        now_ns: u64 = 0,
        fn read(raw: ?*anyopaque) u64 {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            return self.now_ns;
        }
    };
    var backing: mem.StaticBacking(3, memory_plan) = .{};
    var prep = try mem.PreparingMemory.prepareBorrowed(3, memory_plan, backing.slice());
    var prep_io = try PrepIo.prepare(&prep, .{});
    var io_topo = prep_io.seal();
    defer io_topo.deinit();
    var memory = prep.seal();
    defer memory.release();

    var clock: FakeClock = .{};
    const env: Env = .{ .memory = memory, .io = io_topo };
    var counts: Counts = .{};
    var scope = fx.Scope(E, CONTROL).init(try memory.allocator(CLEANUP), io_topo.controlIo());
    var described = fx.dsl.makeCache(CONTROL, &env, &scope, Inputs{
        .owner = .{ .counts = &counts },
        .multiplier = 3,
        .ttl_ns = std.time.ns_per_s,
        .clock_ctx = &clock,
        .now_ns_fn = FakeClock.read,
    }, .{ .configure = CacheRoles.configure, .load = CacheRoles.load });
    const LoaderCtx = struct { counts: *Counts, multiplier: u32, clock: *FakeClock };
    const load_fn = struct {
        fn load(ctx: *const LoaderCtx, key: u32) fx.Result(u32, E) {
            _ = ctx.counts.loaded.fetchAdd(1, .monotonic);
            return .{ .ok = key * ctx.multiplier };
        }
    }.load;
    const loader_ctx: LoaderCtx = .{ .counts = &counts, .multiplier = 3, .clock = &clock };
    var used = described.flatMapCapturedOwned(&env, bool, loader_ctx, struct {
        fn check(ctx: *const LoaderCtx, c: *fx.Cache(u32, u32, E, CONTROL), _: *const Env) fx.Effect(bool, E, Env) {
            for (0..2) |_| {
                const res = c.get(7, ctx, load_fn, null) catch return fx.Effect(bool, E, Env).fail(.capacity);
                std.debug.assert(res.result.ok == 21);
            }
            std.debug.assert(ctx.counts.loaded.load(.acquire) == 1);
            ctx.clock.now_ns = std.time.ns_per_s;
            const reloaded = c.get(7, ctx, load_fn, null) catch return fx.Effect(bool, E, Env).fail(.capacity);
            std.debug.assert(reloaded.result.ok == 21);
            return fx.Effect(bool, E, Env).succeed(true);
        }
    }.check);
    var made = fx.run(&env, used);
    used.deinit();
    defer made.deinit();
    try std.testing.expect(made == .success and made.success);
    try std.testing.expectEqual(@as(usize, 2), counts.loaded.load(.acquire));
    try std.testing.expectEqual(@as(usize, 1), counts.configured.load(.acquire));
    try closeScope(&scope, &env);
    try std.testing.expectEqual(@as(usize, 0), counts.live.load(.acquire));
}

test "FAC-04 CAP-11 captured pool retires expired idle resources using caller clock" {
    const FakeClock = struct {
        now_ns: u64 = 0,
        fn read(raw: ?*anyopaque) u64 {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            return self.now_ns;
        }
    };
    var backing: mem.StaticBacking(3, memory_plan) = .{};
    var prep = try mem.PreparingMemory.prepareBorrowed(3, memory_plan, backing.slice());
    var prep_io = try PrepIo.prepare(&prep, .{});
    var io_topo = prep_io.seal();
    defer io_topo.deinit();
    var memory = prep.seal();
    defer memory.release();

    var clock: FakeClock = .{};
    const env: Env = .{ .memory = memory, .io = io_topo };
    var counts: Counts = .{};
    var scope = fx.Scope(E, CONTROL).init(try memory.allocator(CLEANUP), io_topo.controlIo());
    var described = fx.dsl.makePool(&env, &scope, Inputs{
        .owner = .{ .counts = &counts },
        .multiplier = 3,
        .ttl_ns = std.time.ns_per_s,
        .clock_ctx = &clock,
        .now_ns_fn = FakeClock.read,
    }, .{ .create = PoolRoles.create, .configure = PoolRoles.configure, .dispose = PoolRoles.dispose, .validate = PoolRoles.validate });
    var used = described.flatMapCapturedOwned(&env, u32, &clock, struct {
        fn check(clk: *const *FakeClock, pool: *fx.Pool(u32, E, CONTROL), _: *const Env) fx.Effect(u32, E, Env) {
            var first = (pool.acquire(null) catch return fx.Effect(u32, E, Env).fail(.capacity)).ok;
            first.release();
            clk.*.now_ns = std.time.ns_per_s;
            var second = (pool.acquire(null) catch return fx.Effect(u32, E, Env).fail(.capacity)).ok;
            const val = second.resourceConst().*;
            second.release();
            return fx.Effect(u32, E, Env).succeed(val);
        }
    }.check);
    var made = fx.run(&env, used);
    used.deinit();
    defer made.deinit();
    try std.testing.expect(made == .success and made.success == 4);
    try std.testing.expectEqual(@as(usize, 2), counts.loaded.load(.acquire));
    try std.testing.expectEqual(@as(usize, 1), counts.disposed.load(.acquire));
    try closeScope(&scope, &env);
    try std.testing.expectEqual(@as(usize, 2), counts.disposed.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), counts.live.load(.acquire));
}

test "FAC-03 CAP-08 generated cached value owners preserve independent observations after scope closure" {
    const Value = struct {
        pub const effect_owned_payload = true;
        counts: *Counts,
        pub fn deinit(self: *@This()) void {
            _ = self.counts.values.fetchSub(1, .acq_rel);
        }
        pub fn clone(self: *const @This()) error{OutOfMemory}!@This() {
            _ = self.counts.values.fetchAdd(1, .acq_rel);
            return self.*;
        }
    };
    const Payload = fx.dsl.ownership.Capture(struct { token: Value });
    const Result = fx.Effect(Payload, E, Env);
    const Roles = struct {
        fn load(inputs: *const Inputs, _: u32, _: *const Env) Result {
            return Result.fromBorrowed(Inputs, inputs, struct {
                fn create(value: *const Inputs, _: *const Env) fx.Exit(Payload, E) {
                    _ = value.owner.counts.values.fetchAdd(1, .acq_rel);
                    return .{ .success = .{ .value = .{ .token = .{ .counts = value.owner.counts } } } };
                }
            }.create);
        }
    };
    var backing: mem.StaticBacking(3, memory_plan) = .{};
    var prep = try mem.PreparingMemory.prepareBorrowed(3, memory_plan, backing.slice());
    var prep_io = try PrepIo.prepare(&prep, .{});
    var io_topo = prep_io.seal();
    defer io_topo.deinit();
    var memory = prep.seal();
    defer memory.release();

    const env: Env = .{ .memory = memory, .io = io_topo };
    var counts: Counts = .{};
    var scope = fx.Scope(E, CONTROL).init(try memory.allocator(CLEANUP), io_topo.controlIo());
    var described = fx.dsl.makeCache(CONTROL, &env, &scope, Inputs{ .owner = .{ .counts = &counts }, .multiplier = 3 }, .{ .configure = CacheRoles.configure, .load = Roles.load });
    const load_fn = struct {
        fn load(c: *const *Counts, _: u32) fx.Result(Payload, E) {
            _ = c.*.values.fetchAdd(1, .acq_rel);
            return .{ .ok = .{ .value = .{ .token = .{ .counts = c.* } } } };
        }
    }.load;
    const cptr: *Counts = &counts;
    var used = described.flatMapCapturedOwned(&env, bool, cptr, struct {
        fn check(c: *const *Counts, cache: *fx.Cache(u32, Payload, E, CONTROL), _: *const Env) fx.Effect(bool, E, Env) {
            var res = cache.get(7, c, load_fn, null) catch return fx.Effect(bool, E, Env).fail(.capacity);
            res.result.ok.deinit();
            return fx.Effect(bool, E, Env).succeed(true);
        }
    }.check);
    var made = fx.run(&env, used);
    used.deinit();
    defer made.deinit();
    try std.testing.expect(made == .success and made.success);
    try closeScope(&scope, &env);
    try std.testing.expectEqual(@as(usize, 0), counts.live.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), counts.values.load(.acquire));
}

test "FAC-04 CAP-07 exclusive pooled values use generated ownership without a Clone requirement" {
    const Value = struct {
        pub const effect_owned_payload = true;
        counts: *Counts,
        pub fn deinit(self: *@This()) void {
            std.debug.assert(self.counts.values.fetchSub(1, .acq_rel) == 1);
        }
    };
    const Payload = fx.dsl.ownership.Capture(struct { token: Value });
    const Result = fx.Effect(Payload, E, Env);
    const Roles = struct {
        fn create(inputs: *const Inputs, _: *const Env) Result {
            return Result.fromBorrowed(Inputs, inputs, struct {
                fn allocate(value: *const Inputs, _: *const Env) fx.Exit(Payload, E) {
                    _ = value.owner.counts.values.fetchAdd(1, .acq_rel);
                    return .{ .success = .{ .value = .{ .token = .{ .counts = value.owner.counts } } } };
                }
            }.allocate);
        }
        fn validate(_: *const Inputs, _: Payload, _: *const Env) fx.Effect(bool, E, Env) {
            return fx.Effect(bool, E, Env).succeed(true);
        }
        fn dispose(_: *const Inputs, value: Payload, current: *const Env) Unit {
            return Unit.fromOwned(current, value, struct {
                fn run(owned: *const Payload, _: *const Env) fx.Exit(void, E) {
                    const counts = owned.value.token.counts;
                    if (counts.live.load(.acquire) != 1) return .{ .die = fx.Defect.init(.explicit, "pool inputs ended before owning disposal") };
                    _ = counts.disposed.fetchAdd(1, .monotonic);
                    return .{ .success = {} };
                }
            }.run);
        }
    };
    var backing: mem.StaticBacking(3, memory_plan) = .{};
    var prep = try mem.PreparingMemory.prepareBorrowed(3, memory_plan, backing.slice());
    var prep_io = try PrepIo.prepare(&prep, .{});
    var io_topo = prep_io.seal();
    defer io_topo.deinit();
    var memory = prep.seal();
    defer memory.release();

    const env: Env = .{ .memory = memory, .io = io_topo };
    var counts: Counts = .{};
    var scope = fx.Scope(E, CONTROL).init(try memory.allocator(CLEANUP), io_topo.controlIo());
    var described = fx.dsl.makePool(&env, &scope, Inputs{ .owner = .{ .counts = &counts }, .multiplier = 3 }, .{ .configure = PoolRoles.configure, .create = Roles.create, .validate = Roles.validate, .dispose = Roles.dispose });
    var used = described.flatMapCapturedOwned(&env, usize, &counts, struct {
        fn check(c: *const *Counts, pool: *fx.Pool(Payload, E, CONTROL), _: *const Env) fx.Effect(usize, E, Env) {
            var lease = (pool.acquire(null) catch return fx.Effect(usize, E, Env).fail(.capacity)).ok;
            const live_during = c.*.values.load(.acquire);
            lease.release();
            return fx.Effect(usize, E, Env).succeed(live_during);
        }
    }.check);
    var made = fx.run(&env, used);
    used.deinit();
    defer made.deinit();
    try std.testing.expect(made == .success and made.success == 1);
    try std.testing.expectEqual(@as(usize, 1), counts.values.load(.acquire));
    try closeScope(&scope, &env);
    try std.testing.expectEqual(@as(usize, 0), counts.values.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), counts.live.load(.acquire));
    try std.testing.expectEqual(@as(usize, 1), counts.disposed.load(.acquire));
}
