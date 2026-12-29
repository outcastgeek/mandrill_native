//! Verification proofs for strictly budgeted regional memory, role-separated
//! frame pools, work-vs-control admission survival, zero-monotonic-growth soaks,
//! and multi-threaded contention / generation retirement.
//!
//! Zero ambient allocators, zero `ArenaAllocator`, zero magic numbers: every
//! partition is computed mathematically from `@sizeOf`/`@alignOf` and
//! `effect.memory.demand.{partitionBytes,sumBytes}`.

const std = @import("std");
const fx = @import("effect");

const mem = fx.memory;
const io = fx.io;
const demand = mem.demand;

const Bytes = mem.Bytes;
const RegionId = mem.RegionId;
const AllocationSpec = mem.AllocationSpec;
const PreparingMemory = mem.PreparingMemory;
const StaticBacking = mem.StaticBacking;
const IoDomainId = io.IoDomainId;

// ---------------------------------------------------------------------------
// Test 1: Exact-byte fit & total - 1 refusal with zero side effects
// ---------------------------------------------------------------------------

test "exact-byte fit succeeds and total - 1 fails cleanly with zero side effects" {
    const meta_id = comptime RegionId.named("exact_meta");
    const work_id = comptime RegionId.named("exact_work");

    const Payload = struct {
        id: u64,
        tag: u32,
        flags: u32,
    };

    const payload_count: usize = 3;
    const meta_bytes = comptime demand.partitionBytes(true, 2, &.{});
    const work_bytes = comptime demand.partitionBytes(false, 2, &.{
        AllocationSpec.of(Payload, payload_count),
    });
    const TOTAL_BYTES = comptime demand.sumBytes(&.{ meta_bytes, work_bytes });

    const plan = comptime mem.comptimePlan(2, .{
        .total = Bytes.new(TOTAL_BYTES),
        .alignment = 64,
        .policy = .prepared_reuse,
        .metadata_region = meta_id,
        .partitions = .{
            .{ .id = meta_id, .capacity = Bytes.new(meta_bytes) },
            .{ .id = work_id, .capacity = Bytes.new(work_bytes) },
        },
    });

    var backing: StaticBacking(2, plan) = .{};
    const sentinel: u8 = 0xA5;
    @memset(backing.slice(), sentinel);

    // Refusal at TOTAL_BYTES - 1 must return a typed MemoryError without mutating backing.
    try std.testing.expectError(
        error.BudgetExceeded,
        PreparingMemory.prepareBorrowed(2, plan, backing.slice()[0 .. TOTAL_BYTES - 1]),
    );
    for (backing.slice()) |byte| {
        try std.testing.expectEqual(sentinel, byte);
    }

    // Exact TOTAL_BYTES must succeed and allow allocating the exact budgeted count.
    var prep = try PreparingMemory.prepareBorrowed(2, plan, backing.slice());
    const report = prep.report();
    try std.testing.expectEqual(TOTAL_BYTES, report.total_budget.get());
    try std.testing.expectEqual(TOTAL_BYTES, report.backing_bytes);
    try std.testing.expectEqual(@as(usize, 2), report.partition_count);
    try std.testing.expectEqual(meta_id, report.metadata_region);

    const work_alloc = try prep.allocator(work_id);
    var ptrs: [payload_count]*Payload = undefined;
    for (&ptrs, 0..) |*slot, i| {
        slot.* = try work_alloc.create(Payload);
        slot.*.* = .{ .id = i, .tag = @intCast(i + 1), .flags = 0 };
    }
    // One allocation past the exact budget must fail.
    try std.testing.expectError(error.OutOfMemory, work_alloc.create(Payload));

    for (ptrs) |p| work_alloc.destroy(p);

    var sealed = prep.seal();
    defer sealed.release();

    // Sealed prepared_reuse execution handles must refuse new allocations.
    const sealed_alloc = try sealed.allocator(work_id);
    try std.testing.expectError(error.OutOfMemory, sealed_alloc.create(Payload));

    const end_usage = try sealed.usage(work_id);
    try std.testing.expectEqual(@as(usize, 0), end_usage.active_allocations);
    try std.testing.expectEqual(@as(usize, 0), end_usage.active_backing);
}

// ---------------------------------------------------------------------------
// Test 2: Work-exhaustion vs. cleanup-survival on dedicated control IoDomain
// ---------------------------------------------------------------------------

test "work exhaustion preserves cleanup frames, CleanupPool overflow sentinel, and control admission" {
    const meta_id = comptime RegionId.named("surv_meta");
    const work_id = comptime RegionId.named("surv_work");
    const cleanup_id = comptime RegionId.named("surv_cleanup");
    const io_id = comptime RegionId.named("surv_io");

    const work_domain = comptime IoDomainId.named("surv_work_dom");
    const control_domain = comptime IoDomainId.named("surv_control_dom");

    const CleanupErr = enum(u8) { first, second, third, fourth };
    const WorkItem = struct { value: u64, seq: u64 };
    const CleanupItem = struct { marker: u64 };

    const Adm = mem.Admission(2);
    const CPool = fx.CleanupPool(CleanupErr, 2);
    const SPool = fx.ScopePool(CleanupErr, control_domain);

    const io_plan = comptime io.comptimeIoPlan(2, .{
        .domains = .{
            .{
                .id = work_domain,
                .kind = .threaded,
                .capabilities = .{ .threaded = true, .cpu_parallel = true },
                .region = io_id,
                .maximum_owned = 2,
            },
            .{
                .id = control_domain,
                .kind = .threaded,
                .capabilities = .{ .threaded = true, .control = true },
                .region = io_id,
                .maximum_owned = 2,
            },
        },
        .control = control_domain,
    });
    const PrepIo = io.PreparingIo(2, io_plan);
    const sp_specs = comptime SPool.storageSpec(1, 4);

    const meta_bytes = comptime demand.partitionBytes(true, 4, &.{});
    const work_bytes = comptime demand.partitionBytes(false, 4, &.{
        mem.FramePool(.work).storageSpec(2, @sizeOf(WorkItem), @alignOf(WorkItem)),
    });
    const cleanup_bytes = comptime demand.partitionBytes(false, 4, &.{
        mem.FramePool(.cleanup).storageSpec(1, @sizeOf(CleanupItem), @alignOf(CleanupItem)),
        CPool.storageSpec(1),
        Adm.storageSpec(),
        sp_specs[0],
        sp_specs[1],
    });
    const io_bytes = comptime demand.partitionBytes(false, 4, &.{
        PrepIo.headerAllocationSpec(),
        PrepIo.taskPoolAllocationSpec(work_domain),
        PrepIo.taskPoolAllocationSpec(control_domain),
    });
    const TOTAL_BYTES = comptime demand.sumBytes(&.{ meta_bytes, work_bytes, cleanup_bytes, io_bytes });

    const mem_plan = comptime mem.comptimePlan(4, .{
        .total = Bytes.new(TOTAL_BYTES),
        .alignment = 64,
        .policy = .prepared_reuse,
        .metadata_region = meta_id,
        .partitions = .{
            .{ .id = meta_id, .capacity = Bytes.new(meta_bytes) },
            .{ .id = work_id, .capacity = Bytes.new(work_bytes) },
            .{ .id = cleanup_id, .capacity = Bytes.new(cleanup_bytes) },
            .{ .id = io_id, .capacity = Bytes.new(io_bytes) },
        },
    });

    var backing: StaticBacking(4, mem_plan) = .{};
    var prep = try PreparingMemory.prepareBorrowed(4, mem_plan, backing.slice());

    const work_alloc = try prep.allocator(work_id);
    const cleanup_alloc = try prep.allocator(cleanup_id);

    var prep_io = try PrepIo.prepare(&prep, .{});
    var topo = prep_io.seal();
    defer topo.deinit();

    var frames: mem.RunFrames = .{
        .work = try prep.workFrames(work_id, 2, @sizeOf(WorkItem), @alignOf(WorkItem)),
        .cleanup = try prep.cleanupFrames(cleanup_id, 1, @sizeOf(CleanupItem), @alignOf(CleanupItem)),
    };
    defer frames.cleanup.deinit(cleanup_alloc);
    defer frames.work.deinit(work_alloc);

    comptime {
        if (@TypeOf(frames.work) == @TypeOf(frames.cleanup)) {
            @compileError("FramePool(.work) and FramePool(.cleanup) must be distinct types");
        }
    }

    var cleanup_pool = try CPool.prepareIn(&prep, cleanup_id, 1);
    defer cleanup_pool.deinit(cleanup_alloc);

    var adm = try Adm.prepareIn(&prep, cleanup_id, .{
        .{ .unit = .frames, .work = 2, .control = 1 },
        .{ .unit = .finalizers, .work = 1, .control = 4 },
    });
    defer adm.deinit(cleanup_alloc);

    var scope_pool = try SPool.prepare(cleanup_alloc, topo.controlIo(), 1, 4);
    defer scope_pool.deinit(cleanup_alloc);

    var sealed = prep.seal();
    defer sealed.release();

    // 1. Exhaust FramePool(.work) 100%.
    var wr0 = try frames.work.reserve(WorkItem);
    var wr1 = try frames.work.reserve(WorkItem);
    try std.testing.expectError(error.NoSlot, frames.work.reserve(WorkItem));
    var wc0 = wr0.initialize(.{ .value = 10, .seq = 1 });
    var wc1 = wr1.initialize(.{ .value = 20, .seq = 2 });
    defer wc1.deinit(null);
    defer wc0.deinit(null);

    // 2. Exhaust Admission's work quota 100% and close work admission.
    var work_bundle = try adm.reserve(.{ 2, 1 }, .{ 0, 0 });
    defer work_bundle.deinit();
    try std.testing.expectError(error.CapacityExceeded, adm.reserve(.{ 1, 0 }, .{ 0, 0 }));
    adm.close();
    try std.testing.expectError(error.Closed, adm.reserve(.{ 1, 0 }, .{ 0, 0 }));

    // 3. Even with work exhausted & closed, control admission, FramePool(.cleanup),
    //    and CleanupPool(CleanupErr, 2) must still succeed.
    var ctrl_bundle = try adm.reserveControl(.{ 1, 4 });
    defer ctrl_bundle.deinit();

    var cr = try frames.cleanup.reserve(CleanupItem);
    var cleanup_cell = cr.initialize(.{ .marker = 0xCAFE });
    defer cleanup_cell.deinit(null);
    try std.testing.expectEqual(@as(u64, 0xCAFE), cleanup_cell.getConstPtr().marker);

    var cleanup_lease = try cleanup_pool.tryCheckout();
    defer cleanup_lease.release();

    var scope_lease = try scope_pool.tryCheckout();
    defer scope_lease.release();
    const sc = scope_lease.scope();

    const DrainLog = struct {
        order: [4]u8 = .{ 0, 0, 0, 0 },
        len: usize = 0,
    };
    const FinalizerStep = struct {
        log: *DrainLog,
        tag: u8,
        err: CleanupErr,

        fn run(raw: *anyopaque) fx.Exit(void, CleanupErr) {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.log.order[self.log.len] = self.tag;
            self.log.len += 1;
            return .{ .fail = self.err };
        }
    };

    var log: DrainLog = .{};
    var steps: [4]FinalizerStep = .{
        .{ .log = &log, .tag = 1, .err = .first },
        .{ .log = &log, .tag = 2, .err = .second },
        .{ .log = &log, .tag = 3, .err = .third },
        .{ .log = &log, .tag = 4, .err = .fourth },
    };
    for (&steps) |*step| {
        try sc.register(.{ .data = @ptrCast(step), .run = FinalizerStep.run });
    }

    const ControlDrainJob = struct {
        scope: *fx.Scope(CleanupErr, control_domain),
        buf: *CPool.Buffer,

        fn run(raw: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.scope.drainIntoBuffer(2, self.buf);
        }
    };

    var drain_ctx: ControlDrainJob = .{
        .scope = sc,
        .buf = cleanup_lease.buffer(),
    };
    var control_task = try io.onControl(&topo, .{
        .data = @ptrCast(&drain_ctx),
        .run = ControlDrainJob.run,
    });
    control_task.deinit();

    // Verify strict LIFO finalizer order: 4 -> 3 -> 2 -> 1.
    try std.testing.expectEqual(@as(usize, 4), log.len);
    try std.testing.expectEqualSlices(u8, &.{ 4, 3, 2, 1 }, &log.order);

    // Verify first 2 real LIFO causes retained + .cleanup_overflow in slot 2 with omitted == 2.
    const entries = cleanup_lease.bufferConst().asSlice();
    try std.testing.expectEqual(@as(usize, 3), entries.len);
    try std.testing.expectEqual(CleanupErr.fourth, entries[0].release_failure);
    try std.testing.expectEqual(CleanupErr.third, entries[1].release_failure);
    try std.testing.expectEqual(fx.Defect.Kind.cleanup_overflow, entries[2].release_defect.kind);

    const summary = cleanup_lease.bufferConst().overflowSummary();
    try std.testing.expect(summary.saturated);
    try std.testing.expectEqual(@as(usize, 2), summary.retained);
    try std.testing.expectEqual(@as(usize, 2), summary.omitted);
    try std.testing.expect(summary.defect != null);
    try std.testing.expectEqual(fx.Defect.Kind.cleanup_overflow, summary.defect.?.kind);

    const adm_u = adm.usage();
    try std.testing.expectEqual(@as(usize, 2), adm_u.resources[0].work_active);
    try std.testing.expectEqual(@as(usize, 1), adm_u.resources[0].control_active);
    try std.testing.expectEqual(@as(usize, 4), adm_u.resources[1].control_active);
}

// ---------------------------------------------------------------------------
// Test 3: 100,000-iteration zero-monotonic-growth soak
// ---------------------------------------------------------------------------

test "100,000-iteration soak exhibits zero monotonic growth and returns to baseline on teardown" {
    const SOAK_ITERS: usize = 100_000;

    const meta_id = comptime RegionId.named("soak_meta");
    const work_id = comptime RegionId.named("soak_work");
    const io_id = comptime RegionId.named("soak_io");
    const control_domain = comptime IoDomainId.named("soak_control");
    const worker_domain = comptime IoDomainId.named("soak_worker");

    const CacheErr = enum { load_failed };
    const PoolErr = enum { create_failed };
    const StreamErr = enum { unexpected };
    const PoolRes = struct { id: u64 };

    const CacheType = fx.Cache(u64, u64, CacheErr, worker_domain);
    const PoolType = fx.Pool(PoolRes, PoolErr, worker_domain);
    const SlotsType = mem.SlotPool(u64);

    const io_plan = comptime io.comptimeIoPlan(2, .{
        .domains = .{
            .{
                .id = control_domain,
                .kind = .threaded,
                .capabilities = .{ .threaded = true, .control = true },
                .region = io_id,
                .maximum_owned = 1,
            },
            .{
                .id = worker_domain,
                .kind = .threaded,
                .capabilities = .{ .threaded = true, .cpu_parallel = true },
                .region = io_id,
                .maximum_owned = 2,
            },
        },
        .control = control_domain,
    });
    const PrepIo = io.PreparingIo(2, io_plan);
    const cache_specs = comptime CacheType.totalStorageSpec(4);
    const pool_specs = comptime PoolType.totalStorageSpec(2, 0);

    const meta_bytes = comptime demand.partitionBytes(true, 3, &.{});
    const work_bytes = comptime demand.partitionBytes(false, 3, &.{
        mem.RunArenaPool.storageSpec(1, 256),
        cache_specs[0],
        cache_specs[1],
        cache_specs[2],
        pool_specs[0],
        pool_specs[1],
        pool_specs[2],
        SlotsType.storageSpec(2),
    });
    const io_bytes = comptime demand.partitionBytes(false, 3, &.{
        PrepIo.headerAllocationSpec(),
        PrepIo.taskPoolAllocationSpec(control_domain),
        PrepIo.taskPoolAllocationSpec(worker_domain),
    });
    const TOTAL_BYTES = comptime demand.sumBytes(&.{ meta_bytes, work_bytes, io_bytes });

    const mem_plan = comptime mem.comptimePlan(3, .{
        .total = Bytes.new(TOTAL_BYTES),
        .alignment = 64,
        .policy = .prepared_reuse,
        .metadata_region = meta_id,
        .partitions = .{
            .{ .id = meta_id, .capacity = Bytes.new(meta_bytes) },
            .{ .id = work_id, .capacity = Bytes.new(work_bytes) },
            .{ .id = io_id, .capacity = Bytes.new(io_bytes) },
        },
    });

    var backing: StaticBacking(3, mem_plan) = .{};
    var prep = try PreparingMemory.prepareBorrowed(3, mem_plan, backing.slice());
    const work_alloc = try prep.allocator(work_id);

    var prep_io = try PrepIo.prepare(&prep, .{});
    var topo = prep_io.seal();
    var topo_alive = true;
    defer if (topo_alive) topo.deinit();

    var arena_pool = try prep.runArenas(work_id, 1, 256);
    var arena_alive = true;
    defer if (arena_alive) arena_pool.deinit(work_alloc);

    const CacheHooks = struct {
        fn eql(a: u64, b: u64) bool {
            return a == b;
        }
        fn nowNs(_: ?*anyopaque) u64 {
            return 0;
        }
        fn load(_: void, key: u64) fx.Result(u64, CacheErr) {
            return .{ .ok = key * 2 + 1 };
        }
    };
    var cache = try CacheType.prepare(work_alloc, topo.io(worker_domain), .{
        .capacity = 4,
        .ttl_ns = null,
        .key_eql = CacheHooks.eql,
        .now_ns_fn = CacheHooks.nowNs,
    });
    var cache_alive = true;
    defer if (cache_alive) cache.deinit(work_alloc);

    const PoolTracker = struct {
        next_id: u64 = 0,
        fn create(raw: ?*anyopaque) fx.Result(PoolRes, PoolErr) {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.next_id += 1;
            return .{ .ok = .{ .id = self.next_id } };
        }
        fn destroy(_: ?*anyopaque, _: *PoolRes) void {}
    };
    var tracker: PoolTracker = .{};
    var pool = try PoolType.prepare(work_alloc, topo.io(worker_domain), .{
        .capacity = 2,
        .min_idle = 1,
        .max_waiters = 0,
    }, .{
        .ctx = @ptrCast(&tracker),
        .create_fn = PoolTracker.create,
        .destroy_fn = PoolTracker.destroy,
    });
    var pool_alive = true;
    defer if (pool_alive) pool.deinit(work_alloc);

    var slot_pool = try SlotsType.prepareZeroed(work_alloc, 2);
    var slots_alive = true;
    defer if (slots_alive) slot_pool.deinit(work_alloc, null);

    var sealed = prep.seal();
    defer sealed.release();

    const baseline_work = try sealed.usage(work_id);
    const baseline_io = try sealed.usage(io_id);
    const baseline_work_hw = baseline_work.high_water_backing;
    const baseline_io_hw = baseline_io.high_water_backing;

    // 3a. RunArenaPool checkout / alloc / resetAfterDrain x 100,000
    for (0..SOAK_ITERS) |i| {
        var lease = try mem.run_arena.InternalAccess.checkout(arena_pool);
        const buf = try lease.view().allocator().alloc(u8, 64);
        buf[0] = @truncate(i);
        lease.resetAfterDrain();
    }
    try std.testing.expectEqual(@as(usize, 0), arena_pool.usage().active);
    try std.testing.expectEqual(baseline_work_hw, (try sealed.usage(work_id)).high_water_backing);

    // 3b. IoTopology.submit / TaskHandle.deinit on threaded domain x 100,000
    const Counter = struct {
        value: std.atomic.Value(usize) = .init(0),
        fn run(raw: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            _ = self.value.fetchAdd(1, .monotonic);
        }
    };
    var counter: Counter = .{};
    const job: io.TaskJob = .{ .data = @ptrCast(&counter), .run = Counter.run };
    for (0..SOAK_ITERS) |_| {
        var task = try topo.submit(worker_domain, job);
        task.deinit();
    }
    try std.testing.expectEqual(SOAK_ITERS, counter.value.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), topo.taskPoolUsage(worker_domain).active);
    try std.testing.expectEqual(baseline_io_hw, (try sealed.usage(io_id)).high_water_backing);

    // 3c. Cache get / insert / evict x 100,000
    for (0..SOAK_ITERS) |i| {
        const key: u64 = @intCast(i);
        var res = try cache.get(key, {}, CacheHooks.load, null);
        try std.testing.expectEqual(key * 2 + 1, res.result.ok);
        res.deinit();
    }
    try std.testing.expectEqual(baseline_work_hw, (try sealed.usage(work_id)).high_water_backing);

    // 3d. Pool & SlotPool checkout / release x 100,000
    for (0..SOAK_ITERS) |i| {
        var sl = try slot_pool.tryCheckout();
        sl.valuePtr().* = @intCast(i);
        try std.testing.expectEqual(@as(u64, @intCast(i)), sl.valueConstPtr().*);
        sl.release();

        var pl = (try pool.tryAcquire()).?.ok;
        try std.testing.expect(pl.resourceConst().id > 0);
        pl.release();
    }
    try std.testing.expectEqual(@as(usize, 0), slot_pool.usage().active);
    try std.testing.expectEqual(baseline_work_hw, (try sealed.usage(work_id)).high_water_backing);

    // 3e. Stream inline-chunk Chunk(u64).inline_one fold x 100,000
    const StreamEnv = struct {
        next_val: *u64,
        limit: u64,
    };
    const StreamType = fx.Stream(u64, StreamErr, StreamEnv);
    const PullFnType = @typeInfo(StreamType.Reader.PullFn).pointer.child;
    const StatePtr = @typeInfo(PullFnType).@"fn".param_types[2].?;
    const StateType = @typeInfo(StatePtr).pointer.child;

    const pullNext = struct {
        fn pull(env: *const StreamEnv, _: StatePtr) fx.Exit(fx.Chunk(u64), StreamErr) {
            if (env.next_val.* >= env.limit) {
                return .{ .success = .end };
            }
            const item = env.next_val.*;
            env.next_val.* += 1;
            return .{ .success = .{ .inline_one = item } };
        }
    }.pull;

    var next_val: u64 = 0;
    const stream_env: StreamEnv = .{ .next_val = &next_val, .limit = @intCast(SOAK_ITERS) };
    const stream = StreamType.fromPull(pullNext);
    var active_state: StateType = .{};

    const opened = stream.openDirect(&stream_env, &active_state);
    try std.testing.expect(opened == .success);
    var reader = opened.success;
    defer reader.deinit();

    var sum: u64 = 0;
    var pulled: usize = 0;
    while (true) {
        var step = reader.pullDirect(&stream_env, &active_state);
        try std.testing.expect(step == .success);
        defer step.success.deinit();
        if (step.success.isEnd()) break;
        try std.testing.expect(step.success == .inline_one);
        sum += step.success.slice()[0];
        pulled += 1;
    }

    const expected_sum: u64 = (@as(u64, SOAK_ITERS) * (@as(u64, SOAK_ITERS) - 1)) / 2;
    try std.testing.expectEqual(SOAK_ITERS, pulled);
    try std.testing.expectEqual(expected_sum, sum);
    try std.testing.expectEqual(baseline_work_hw, (try sealed.usage(work_id)).high_water_backing);
    try std.testing.expectEqual(baseline_io_hw, (try sealed.usage(io_id)).high_water_backing);

    // Tear down explicitly and verify zero leaked allocations and flat high-water marks.
    slots_alive = false;
    slot_pool.deinit(work_alloc, null);
    pool_alive = false;
    pool.deinit(work_alloc);
    cache_alive = false;
    cache.deinit(work_alloc);
    arena_alive = false;
    arena_pool.deinit(work_alloc);
    topo_alive = false;
    topo.deinit();

    const end_work = try sealed.usage(work_id);
    const end_io = try sealed.usage(io_id);
    try std.testing.expectEqual(@as(usize, 0), end_work.active_allocations);
    try std.testing.expectEqual(@as(usize, 0), end_work.active_backing);
    try std.testing.expectEqual(@as(usize, 0), end_io.active_allocations);
    try std.testing.expectEqual(@as(usize, 0), end_io.active_backing);
    try std.testing.expectEqual(baseline_work_hw, end_work.high_water_backing);
    try std.testing.expectEqual(baseline_io_hw, end_io.high_water_backing);
}

// ---------------------------------------------------------------------------
// Test 4: Multi-threaded contention, generation retirement & post-drain reset
// ---------------------------------------------------------------------------

test "multi-threaded contention, generation retirement, bridge/oneshot/watch handoffs, and post-drain arena reset" {
    const THREAD_COUNT: usize = 4;
    const OPS_PER_THREAD: usize = 500;
    const BRIDGE_PER_PRODUCER: usize = 500;
    const WATCH_TARGET: u64 = 100;

    const meta_id = comptime RegionId.named("mt_meta");
    const work_id = comptime RegionId.named("mt_work");
    const io_id = comptime RegionId.named("mt_io");

    const control_domain = comptime IoDomainId.named("mt_control");
    const prod_domain = comptime IoDomainId.named("mt_prod");
    const cons_domain = comptime IoDomainId.named("mt_cons");

    const Err = enum(u8) { failed };
    const Bridge = io.IoBridge(prod_domain, cons_domain);
    const BridgeCh = Bridge.Channel(u64);
    const SlotsType = mem.SlotPool(u64);
    const Adm = mem.Admission(2);
    const OPool = fx.OneshotPool(u64, prod_domain);
    const W = fx.Watch(u64, cons_domain);
    const SPool = fx.ScopePool(Err, control_domain);

    const io_plan = comptime io.comptimeIoPlan(3, .{
        .domains = .{
            .{
                .id = control_domain,
                .kind = .threaded,
                .capabilities = .{ .threaded = true, .control = true },
                .region = io_id,
                .maximum_owned = 4,
            },
            .{
                .id = prod_domain,
                .kind = .threaded,
                .capabilities = .{ .threaded = true, .cpu_parallel = true },
                .region = io_id,
                .maximum_owned = 4,
            },
            .{
                .id = cons_domain,
                .kind = .threaded,
                .capabilities = .{ .threaded = true, .cpu_parallel = true },
                .region = io_id,
                .maximum_owned = 4,
            },
        },
        .control = control_domain,
    });
    const PrepIo = io.PreparingIo(3, io_plan);
    const bridge_specs = comptime BridgeCh.allocationSpecs(16);
    const watch_specs = comptime W.totalStorageSpec(4);
    const scope_specs = comptime SPool.storageSpec(1, 2);

    const meta_bytes = comptime demand.partitionBytes(true, 3, &.{});
    const work_bytes = comptime demand.partitionBytes(false, 3, &.{
        SlotsType.storageSpec(4),
        Adm.storageSpec(),
        bridge_specs[0],
        bridge_specs[1],
        OPool.storageSpec(4),
        watch_specs[0],
        watch_specs[1],
        mem.RunArenaPool.storageSpec(1, 256),
        scope_specs[0],
        scope_specs[1],
    });
    const io_bytes = comptime demand.partitionBytes(false, 3, &.{
        PrepIo.headerAllocationSpec(),
        PrepIo.taskPoolAllocationSpec(control_domain),
        PrepIo.taskPoolAllocationSpec(prod_domain),
        PrepIo.taskPoolAllocationSpec(cons_domain),
    });
    const TOTAL_BYTES = comptime demand.sumBytes(&.{ meta_bytes, work_bytes, io_bytes });

    const mem_plan = comptime mem.comptimePlan(3, .{
        .total = Bytes.new(TOTAL_BYTES),
        .alignment = 64,
        .policy = .prepared_reuse,
        .metadata_region = meta_id,
        .partitions = .{
            .{ .id = meta_id, .capacity = Bytes.new(meta_bytes) },
            .{ .id = work_id, .capacity = Bytes.new(work_bytes) },
            .{ .id = io_id, .capacity = Bytes.new(io_bytes) },
        },
    });

    var backing: StaticBacking(3, mem_plan) = .{};
    var prep = try PreparingMemory.prepareBorrowed(3, mem_plan, backing.slice());
    const work_alloc = try prep.allocator(work_id);

    var prep_io = try PrepIo.prepare(&prep, .{});
    var topo = prep_io.seal();
    defer topo.deinit();

    var slot_pool = try SlotsType.prepareZeroed(work_alloc, 4);
    defer slot_pool.deinit(work_alloc, null);

    var adm = try Adm.prepareIn(&prep, work_id, .{
        .{ .unit = .slots, .work = 4, .control = 1 },
        .{ .unit = .finalizers, .work = 2, .control = 2 },
    });
    defer adm.deinit(work_alloc);

    var ch = try BridgeCh.init(&prep, work_id, 16);
    defer ch.deinit();

    var oneshot_pool = try OPool.prepare(work_alloc, topo.io(prod_domain), 4);
    defer oneshot_pool.deinit(work_alloc);

    var watch = try W.prepare(work_alloc, topo.io(cons_domain), 4, 2, 0);
    defer watch.deinit(work_alloc);

    var arena_pool = try prep.runArenas(work_id, 1, 256);
    defer arena_pool.deinit(work_alloc);

    var scope_pool = try SPool.prepare(work_alloc, topo.controlIo(), 1, 2);
    defer scope_pool.deinit(work_alloc);

    var sealed = prep.seal();
    defer sealed.release();

    // 4a. Multi-threaded SlotPool checkout/release + Admission reserve/release
    //     + generation advancement / weak-observer retirement check.
    {
        var l1 = try slot_pool.tryCheckout();
        const gen1 = l1.generation;
        l1.valuePtr().* = 111;
        var shared = l1.share();
        var weak = shared.downgrade();
        if (weak.upgrade()) |up_val| {
            var tmp = up_val;
            try std.testing.expectEqual(@as(u64, 111), tmp.valueConstPtr().*);
            tmp.release();
        } else {
            return error.TestUnexpectedResult;
        }
        shared.release();
        // After final strong release, generation advances and stale weak observer retires.
        try std.testing.expect(weak.upgrade() == null);
        weak.release();

        var l2 = try slot_pool.tryCheckout();
        if (l2.index == l1.index) {
            try std.testing.expect(l2.generation > gen1);
        }
        l2.release();
    }

    const SlotWorker = struct {
        pool: SlotsType,
        adm: Adm,
        tid: u64,
        last_gen: *[4]u64,
        completed: *std.atomic.Value(usize),

        fn run(self: *@This()) void {
            var done: usize = 0;
            while (done < OPS_PER_THREAD) {
                var bundle = self.adm.reserve(.{ 1, 0 }, .{ 0, 0 }) catch {
                    std.atomic.spinLoopHint();
                    continue;
                };
                var lease = self.pool.tryCheckout() catch {
                    bundle.deinit();
                    std.atomic.spinLoopHint();
                    continue;
                };
                const idx = lease.index;
                std.debug.assert(lease.generation > self.last_gen[idx]);
                self.last_gen[idx] = lease.generation;
                lease.valuePtr().* = self.tid;
                std.debug.assert(lease.valueConstPtr().* == self.tid);
                lease.release();
                bundle.deinit();
                done += 1;
                _ = self.completed.fetchAdd(1, .monotonic);
            }
        }
    };

    var last_gen: [4]u64 = @splat(0);
    var completed_slots: std.atomic.Value(usize) = .init(0);
    var workers: [THREAD_COUNT]SlotWorker = undefined;
    var worker_threads: [THREAD_COUNT]std.Thread = undefined;
    for (&workers, 0..) |*w, tid| {
        w.* = .{
            .pool = slot_pool,
            .adm = adm,
            .tid = @intCast(tid + 1),
            .last_gen = &last_gen,
            .completed = &completed_slots,
        };
        worker_threads[tid] = try std.Thread.spawn(.{}, SlotWorker.run, .{w});
    }
    for (&worker_threads) |*t| t.join();

    try std.testing.expectEqual(THREAD_COUNT * OPS_PER_THREAD, completed_slots.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), slot_pool.usage().active);
    try std.testing.expectEqual(@as(usize, 0), adm.usage().resources[0].work_active);

    // 4b. Multi-threaded IoBridge(prod_domain, cons_domain).Channel send/recv.
    const Producer = struct {
        ch: *BridgeCh,
        io_handle: std.Io,
        base: u64,

        fn run(self: *@This()) void {
            for (0..BRIDGE_PER_PRODUCER) |i| {
                self.ch.send(self.io_handle, self.base + @as(u64, @intCast(i))) catch unreachable;
            }
        }
    };
    const Consumer = struct {
        ch: *BridgeCh,
        io_handle: std.Io,
        recv_sum: *std.atomic.Value(u64),
        recv_count: *std.atomic.Value(usize),

        fn run(self: *@This()) void {
            while (true) {
                const value = self.ch.recv(self.io_handle) catch break;
                _ = self.recv_sum.fetchAdd(value, .monotonic);
                _ = self.recv_count.fetchAdd(1, .monotonic);
            }
        }
    };

    var recv_sum: std.atomic.Value(u64) = .init(0);
    var recv_count: std.atomic.Value(usize) = .init(0);

    var prod_a: Producer = .{ .ch = &ch, .io_handle = topo.io(prod_domain), .base = 1 };
    var prod_b: Producer = .{ .ch = &ch, .io_handle = topo.io(prod_domain), .base = 1 + BRIDGE_PER_PRODUCER };
    var cons_a: Consumer = .{ .ch = &ch, .io_handle = topo.io(cons_domain), .recv_sum = &recv_sum, .recv_count = &recv_count };
    var cons_b: Consumer = .{ .ch = &ch, .io_handle = topo.io(cons_domain), .recv_sum = &recv_sum, .recv_count = &recv_count };

    const tc_a = try std.Thread.spawn(.{}, Consumer.run, .{&cons_a});
    const tc_b = try std.Thread.spawn(.{}, Consumer.run, .{&cons_b});
    const tp_a = try std.Thread.spawn(.{}, Producer.run, .{&prod_a});
    const tp_b = try std.Thread.spawn(.{}, Producer.run, .{&prod_b});

    tp_a.join();
    tp_b.join();
    ch.close();
    tc_a.join();
    tc_b.join();

    const total_items: u64 = 2 * BRIDGE_PER_PRODUCER;
    const expected_bridge_sum: u64 = (total_items * (total_items + 1)) / 2;
    try std.testing.expectEqual(@as(usize, 2 * BRIDGE_PER_PRODUCER), recv_count.load(.acquire));
    try std.testing.expectEqual(expected_bridge_sum, recv_sum.load(.acquire));

    // 4c. Multi-threaded Oneshot handoffs + slot recycling.
    const OneshotSenderTask = struct {
        sender: *OPool.Sender,
        val: u64,
        sent_ok: bool = false,

        fn run(self: *@This()) void {
            switch (self.sender.send(self.val)) {
                .sent => self.sent_ok = true,
                .closed => self.sent_ok = false,
            }
        }
    };
    const OneshotRecvTask = struct {
        receiver: *OPool.Receiver,
        got: ?u64 = null,

        fn run(self: *@This()) void {
            self.got = self.receiver.recv(null) catch null;
        }
    };

    for (0..100) |i| {
        const expected: u64 = @intCast(i + 1);
        var pair = try oneshot_pool.tryAcquire();
        var s_task: OneshotSenderTask = .{ .sender = &pair.sender, .val = expected };
        var r_task: OneshotRecvTask = .{ .receiver = &pair.receiver };
        const t_recv = try std.Thread.spawn(.{}, OneshotRecvTask.run, .{&r_task});
        const t_send = try std.Thread.spawn(.{}, OneshotSenderTask.run, .{&s_task});
        t_send.join();
        t_recv.join();
        try std.testing.expect(s_task.sent_ok);
        try std.testing.expectEqual(@as(?u64, expected), r_task.got);
        try std.testing.expectEqual(@as(usize, 0), oneshot_pool.usage().active);
    }

    // 4d. Multi-threaded Watch handoffs across 1 producer + 2 receivers.
    var rx1 = try watch.subscribe();
    defer rx1.release();
    var rx2 = try watch.subscribe();
    defer rx2.release();

    const WatchProducer = struct {
        tx: W.Sender,
        fn run(self: *@This()) void {
            var v: u64 = 1;
            while (v <= WATCH_TARGET) {
                switch (self.tx.publish(v)) {
                    .published => v += 1,
                    .refused => std.atomic.spinLoopHint(),
                    .closed => return,
                }
            }
            self.tx.close();
        }
    };
    const WatchConsumer = struct {
        rx: *W.Receiver,
        last_seen: u64 = 0,
        monotonic: bool = true,

        fn run(self: *@This()) void {
            while (true) {
                self.rx.changed(null) catch {
                    var view = self.rx.borrowLatest() catch return;
                    const val = view.value();
                    view.release();
                    if (val < self.last_seen) self.monotonic = false;
                    self.last_seen = val;
                    return;
                };
                var view = self.rx.borrowLatest() catch return;
                const val = view.value();
                view.release();
                if (val < self.last_seen) self.monotonic = false;
                self.last_seen = val;
                if (val == WATCH_TARGET) return;
            }
        }
    };

    var wp: WatchProducer = .{ .tx = watch.sender() };
    var wc1: WatchConsumer = .{ .rx = &rx1 };
    var wc2: WatchConsumer = .{ .rx = &rx2 };

    const tw1 = try std.Thread.spawn(.{}, WatchConsumer.run, .{&wc1});
    const tw2 = try std.Thread.spawn(.{}, WatchConsumer.run, .{&wc2});
    const twp = try std.Thread.spawn(.{}, WatchProducer.run, .{&wp});

    twp.join();
    tw1.join();
    tw2.join();

    try std.testing.expect(wc1.monotonic);
    try std.testing.expect(wc2.monotonic);
    try std.testing.expectEqual(WATCH_TARGET, wc1.last_seen);
    try std.testing.expectEqual(WATCH_TARGET, wc2.last_seen);

    // 4e. RunArena reset strictly after Scope.drain completes.
    var arena_lease = try mem.run_arena.InternalAccess.checkout(arena_pool);
    const sentinel_text = "drain-alive-ok!!";
    const scratch_slice = try arena_lease.view().allocator().alloc(u8, sentinel_text.len);
    @memcpy(scratch_slice, sentinel_text);

    var scope_lease = try scope_pool.tryCheckout();
    defer scope_lease.release();
    const sc = scope_lease.scope();
    sc.attachRunArena(arena_lease);

    const ArenaLog = struct {
        order: [2]u8 = .{ 0, 0 },
        len: usize = 0,
        scratch: []const u8,
        saw_live: [2]bool = .{ false, false },
    };
    const ArenaFin = struct {
        log: *ArenaLog,
        tag: u8,
        fn run(raw: *anyopaque) fx.Exit(void, Err) {
            const self: *@This() = @ptrCast(@alignCast(raw));
            const idx = self.log.len;
            self.log.order[idx] = self.tag;
            self.log.saw_live[idx] = std.mem.eql(u8, self.log.scratch, sentinel_text);
            self.log.len += 1;
            return .{ .success = {} };
        }
    };

    var arena_log: ArenaLog = .{ .scratch = scratch_slice };
    var af1: ArenaFin = .{ .log = &arena_log, .tag = 1 };
    var af2: ArenaFin = .{ .log = &arena_log, .tag = 2 };
    try sc.register(.{ .data = @ptrCast(&af1), .run = ArenaFin.run });
    try sc.register(.{ .data = @ptrCast(&af2), .run = ArenaFin.run });

    var cbuf = fx.CleanupBuffer(Err, 2).init();
    defer cbuf.clear();
    sc.drainIntoBuffer(2, &cbuf);

    try std.testing.expectEqual(@as(usize, 2), arena_log.len);
    try std.testing.expectEqualSlices(u8, &.{ 2, 1 }, &arena_log.order);
    try std.testing.expect(arena_log.saw_live[0]);
    try std.testing.expect(arena_log.saw_live[1]);
    try std.testing.expectEqual(@as(usize, 0), arena_pool.usage().active);

    // Confirm O(1) reset restored the full 256-byte scratch capacity.
    var re_lease = try mem.run_arena.InternalAccess.checkout(arena_pool);
    const full_scratch = try re_lease.view().allocator().alloc(u8, 256);
    @memset(full_scratch, 0x5A);
    re_lease.resetAfterDrain();
}
