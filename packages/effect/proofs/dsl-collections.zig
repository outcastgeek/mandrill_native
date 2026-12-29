const std = @import("std");
const fx = @import("effect");
const mem = fx.memory;

const META: mem.RegionId = mem.RegionId.named("coll_meta");
const WORK: mem.RegionId = mem.RegionId.named("coll_work");
const CLEANUP: mem.RegionId = mem.RegionId.named("coll_cleanup");
const WORK_DOMAIN: fx.io.IoDomainId = fx.io.IoDomainId.named("coll_work");
const CONTROL_DOMAIN: fx.io.IoDomainId = fx.io.IoDomainId.named("coll_control");

const coll_io_plan = fx.io.comptimeIoPlan(2, .{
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
const PrepIo = fx.io.PreparingIo(2, coll_io_plan);
const IoTopo = fx.io.IoTopology(2, coll_io_plan);

const coll_meta_bytes = mem.demand.partitionBytes(true, 3, &.{});
const coll_work_bytes = mem.demand.partitionBytes(false, 3, &.{
    PrepIo.taskPoolAllocationSpec(WORK_DOMAIN),
    mem.AllocationSpec.of(u64, 8192),
});
const coll_cleanup_bytes = mem.demand.partitionBytes(false, 3, &.{
    PrepIo.headerAllocationSpec(),
    PrepIo.taskPoolAllocationSpec(CONTROL_DOMAIN),
    mem.AllocationSpec.of(u64, 2048),
});
const coll_plan = mem.comptimePlan(3, .{
    .total = mem.Bytes.new(mem.demand.sumBytes(&.{ coll_meta_bytes, coll_work_bytes, coll_cleanup_bytes })),
    .policy = .bounded_allocation,
    .metadata_region = META,
    .partitions = .{
        .{ .id = META, .capacity = mem.Bytes.new(coll_meta_bytes) },
        .{ .id = WORK, .capacity = mem.Bytes.new(coll_work_bytes) },
        .{ .id = CLEANUP, .capacity = mem.Bytes.new(coll_cleanup_bytes) },
    },
});
var coll_backing: mem.StaticBacking(3, coll_plan) = .{};

const E = enum { expected };
const Env = struct {
    memory: mem.Memory,
    work_region: mem.RegionId,
    cleanup_region: mem.RegionId,
    io: IoTopo,
    calls: *std.atomic.Value(usize),
    live: *std.atomic.Value(usize),
    fail_at: ?u32 = null,
    capture_live: ?*std.atomic.Value(bool) = null,
};
const P = fx.Effect(u32, E, Env);
const Payload = struct {
    pub const effect_owned_payload = true;
    allocator: std.mem.Allocator,
    bytes: []u8,
    live: *std.atomic.Value(usize),
    capture_live: ?*std.atomic.Value(bool) = null,
    pub fn deinit(self: *@This()) void {
        if (self.capture_live) |flag| flag.store(false, .release);
        self.allocator.free(self.bytes);
        _ = self.live.fetchSub(1, .acq_rel);
    }
};

test "COLL-01 COMP-03 static tuples and borrowed runtime all descriptions stay lazy and ordered" {
    var prep = try mem.PreparingMemory.prepareBorrowed(3, coll_plan, coll_backing.slice());
    var prep_io = try PrepIo.prepare(&prep, .{});
    var topo = prep_io.seal();
    defer topo.deinit();
    var memory = prep.seal();
    defer memory.release();

    const leaf = comptime P.sync(struct {
        fn run(env: *const Env) u32 {
            return @intCast(env.calls.fetchAdd(1, .acq_rel) + 1);
        }
    }.run);
    const described = comptime fx.dsl.all(.{ leaf, leaf, leaf });
    comptime if (@TypeOf(described) != fx.Effect(fx.OwnedSlice(u32), E, Env)) @compileError("all must return exact Effect");
    var calls: std.atomic.Value(usize) = .init(0);
    var live: std.atomic.Value(usize) = .init(0);
    const env: Env = .{ .memory = memory, .work_region = WORK, .cleanup_region = CLEANUP, .io = topo, .calls = &calls, .live = &live };
    try std.testing.expectEqual(@as(usize, 0), calls.load(.acquire));
    var result = fx.run(&env, described);
    defer result.deinit();
    try std.testing.expect(result == .success);
    try std.testing.expectEqualSlices(u32, &.{ 1, 2, 3 }, result.success.items);
    const programs = [_]P{ leaf, leaf };
    var borrowed = fx.run(&env, fx.dsl.allBorrowed(&programs));
    defer borrowed.deinit();
    try std.testing.expectEqualSlices(u32, &.{ 4, 5 }, borrowed.success.items);
    var empty = fx.run(&env, comptime fx.dsl.allOf(P, .{}));
    defer empty.deinit();
    try std.testing.expect(empty == .success and empty.success.items.len == 0);
}

const Inputs = struct { factor: u32 };

test "COLL-02 CAP-04 captured borrowed traversal retains typed rows through deferred bodies and reuse" {
    var prep = try mem.PreparingMemory.prepareBorrowed(3, coll_plan, coll_backing.slice());
    var prep_io = try PrepIo.prepare(&prep, .{});
    var topo = prep_io.seal();
    defer topo.deinit();
    var memory = prep.seal();
    defer memory.release();

    const Body = struct {
        fn run(inputs: *const Inputs, item: *const u32, env: *const Env) P {
            return fx.dsl.owned(env, .{ .inputs = inputs, .item = item }, struct {
                fn later(value: anytype, current: *const Env) P {
                    _ = current.calls.fetchAdd(1, .acq_rel);
                    return P.succeed(value.item.* * value.inputs.factor);
                }
            }.later);
        }
    };
    var calls: std.atomic.Value(usize) = .init(0);
    var live: std.atomic.Value(usize) = .init(0);
    const env: Env = .{ .memory = memory, .work_region = WORK, .cleanup_region = CLEANUP, .io = topo, .calls = &calls, .live = &live };
    const values = [_]u32{ 4, 5, 6 };
    var described = fx.dsl.forEachCaptured(&env, &values, Inputs{ .factor = 2 }, .{ .body = Body.run });
    defer described.deinit();
    try std.testing.expectEqual(@as(usize, 0), calls.load(.acquire));
    for (0..2) |_| {
        var result = fx.run(&env, described);
        defer result.deinit();
        try std.testing.expect(result == .success);
        try std.testing.expectEqualSlices(u32, &.{ 8, 10, 12 }, result.success.items);
    }
    try std.testing.expectEqual(@as(usize, 6), calls.load(.acquire));
}

test "COLL-02 CAP-09 owning collection factory produces fresh noncloneable items for each execution" {
    var prep = try mem.PreparingMemory.prepareBorrowed(3, coll_plan, coll_backing.slice());
    var prep_io = try PrepIo.prepare(&prep, .{});
    var topo = prep_io.seal();
    defer topo.deinit();
    var memory = prep.seal();
    defer memory.release();

    const Items = fx.OwnedSlice(Payload);
    const Collection = struct {
        fn items(_: *const Inputs, _: *const Env) fx.Effect(Items, E, Env) {
            return fx.Effect(Items, E, Env).fromOutcome(struct {
                fn run(env: *const Env) fx.Exit(Items, E) {
                    const alloc = env.memory.allocator(env.work_region) catch
                        return .{ .die = fx.Defect.out_of_memory("collection work region unavailable") };
                    const values = alloc.alloc(Payload, 1) catch
                        return .{ .die = fx.Defect.out_of_memory("collection items allocation failed") };
                    const bytes = alloc.dupe(u8, "borrow without cloning") catch {
                        alloc.free(values);
                        return .{ .die = fx.Defect.out_of_memory("collection bytes allocation failed") };
                    };
                    _ = env.live.fetchAdd(1, .acq_rel);
                    values[0] = .{ .allocator = alloc, .bytes = bytes, .live = env.live };
                    return .{ .success = .{ .allocator = alloc, .items = values } };
                }
            }.run);
        }
        fn body(_: *const Inputs, item: *const Payload, _: *const Env) P {
            return P.deferBorrowed(Payload, item, struct {
                fn run(value: *const Payload, env: *const Env) P {
                    if (env.live.load(.acquire) != 1) return P.die(fx.Defect.init(.explicit, "input owner ended before deferred item body"));
                    _ = env.calls.fetchAdd(1, .acq_rel);
                    return P.succeed(@intCast(value.bytes.len));
                }
            }.run);
        }
    };
    var calls: std.atomic.Value(usize) = .init(0);
    var live: std.atomic.Value(usize) = .init(0);
    const env: Env = .{ .memory = memory, .work_region = WORK, .cleanup_region = CLEANUP, .io = topo, .calls = &calls, .live = &live };
    var described = fx.dsl.forEachFactory(&env, Inputs{ .factor = 1 }, .{ .items = Collection.items, .body = Collection.body });
    defer described.deinit();
    try std.testing.expectEqual(@as(usize, 0), live.load(.acquire));
    for (0..2) |_| {
        var result = fx.run(&env, described);
        defer result.deinit();
        try std.testing.expect(result == .success);
        try std.testing.expectEqual(@as(usize, 0), live.load(.acquire));
        try std.testing.expectEqual(@as(u32, 22), result.success.items[0]);
    }
}

test "COLL-03 inferred bounded captured traversal preserves result order and configured IoTopology" {
    var prep = try mem.PreparingMemory.prepareBorrowed(3, coll_plan, coll_backing.slice());
    var prep_io = try PrepIo.prepare(&prep, .{});
    var topo = prep_io.seal();
    defer topo.deinit();
    var memory = prep.seal();
    defer memory.release();

    const Body = struct {
        fn run(inputs: *const Inputs, item: *const u32, _: *const Env) P {
            return P.succeed(item.* * inputs.factor);
        }
    };
    var calls: std.atomic.Value(usize) = .init(0);
    var live: std.atomic.Value(usize) = .init(0);
    const env: Env = .{ .memory = memory, .work_region = WORK, .cleanup_region = CLEANUP, .io = topo, .calls = &calls, .live = &live };
    const values = [_]u32{ 3, 2, 4, 1 };
    var described = fx.dsl.forEachConcurrentCaptured(WORK_DOMAIN, &env, &values, Inputs{ .factor = 3 }, 2, .{ .body = Body.run });
    defer described.deinit();
    var result = fx.run(&env, described);
    defer result.deinit();
    try std.testing.expect(result == .success);
    try std.testing.expectEqualSlices(u32, &.{ 9, 6, 12, 3 }, result.success.items);
}

test "COLL-01 ASYNC-01 sequential captured traversal needs no executor capability" {
    var prep = try mem.PreparingMemory.prepareBorrowed(3, coll_plan, coll_backing.slice());
    var memory = prep.seal();
    defer memory.release();

    const Runtime = struct { memory: mem.Memory, work_region: mem.RegionId };
    const Value = fx.Effect(u32, void, Runtime);
    const roles = .{ .body = struct {
        fn run(_: *const void, item: *const u32, _: *const Runtime) Value {
            return Value.succeed(item.* + 1);
        }
    }.run };
    const env: Runtime = .{ .memory = memory, .work_region = WORK };
    const values = [_]u32{ 1, 2 };
    var described = fx.dsl.forEachCaptured(&env, &values, @as(void, {}), roles);
    defer described.deinit();
    var result = fx.run(&env, described);
    defer result.deinit();
    try std.testing.expect(result == .success);
    try std.testing.expectEqualSlices(u32, &.{ 2, 3 }, result.success.items);
    var plain = fx.dsl.forEach(&env, &values, .{ .body = struct {
        fn run(item: *const u32, _: *const Runtime) Value {
            return Value.succeed(item.* + 1);
        }
    }.run });
    defer plain.deinit();
    var plain_result = fx.run(&env, plain);
    defer plain_result.deinit();
    try std.testing.expect(plain_result == .success);
    try std.testing.expectEqualSlices(u32, result.success.items, plain_result.success.items);
}

test "COLL-02 owned all retains and releases each runtime description without shallow owner copying" {
    var prep = try mem.PreparingMemory.prepareBorrowed(3, coll_plan, coll_backing.slice());
    var prep_io = try PrepIo.prepare(&prep, .{});
    var topo = prep_io.seal();
    defer topo.deinit();
    var memory = prep.seal();
    defer memory.release();
    const alloc = try memory.allocator(WORK);

    var calls: std.atomic.Value(usize) = .init(0);
    var live: std.atomic.Value(usize) = .init(0);
    const env: Env = .{ .memory = memory, .work_region = WORK, .cleanup_region = CLEANUP, .io = topo, .calls = &calls, .live = &live };
    const programs = try alloc.alloc(P, 2);
    for (programs) |*program| {
        const bytes = try alloc.dupe(u8, "owned leaf");
        _ = live.fetchAdd(1, .acq_rel);
        program.* = fx.Dsl(E, Env).syncOwned(&env, Payload{ .allocator = alloc, .bytes = bytes, .live = &live }, struct {
            fn run(value: *const Payload, _: *const Env) u32 {
                return @intCast(value.bytes.len);
            }
        }.run);
    }
    var source = fx.OwnedSlice(P){ .allocator = alloc, .items = programs };
    var described = fx.dsl.allOwned(&env, &source);
    for (0..2) |_| {
        var result = fx.run(&env, described);
        defer result.deinit();
        try std.testing.expect(result == .success);
        try std.testing.expectEqualSlices(u32, &.{ 10, 10 }, result.success.items);
        try std.testing.expectEqual(@as(usize, 2), live.load(.acquire));
    }
    described.deinit();
    try std.testing.expectEqual(@as(usize, 0), live.load(.acquire));
}

test "COLL-04 invalid runtime concurrency rejects before any item callback or provider admission" {
    var prep = try mem.PreparingMemory.prepareBorrowed(3, coll_plan, coll_backing.slice());
    var prep_io = try PrepIo.prepare(&prep, .{});
    var topo = prep_io.seal();
    defer topo.deinit();
    var memory = prep.seal();
    defer memory.release();

    const Body = struct {
        fn run(_: *const void, _: *const u32, env: *const Env) P {
            _ = env.calls.fetchAdd(1, .acq_rel);
            return P.succeed(1);
        }
    };
    var calls: std.atomic.Value(usize) = .init(0);
    var live: std.atomic.Value(usize) = .init(0);
    const env: Env = .{ .memory = memory, .work_region = WORK, .cleanup_region = CLEANUP, .io = topo, .calls = &calls, .live = &live };
    const values = [_]u32{ 1, 2 };
    var described = fx.dsl.forEachConcurrentCaptured(WORK_DOMAIN, &env, &values, @as(void, {}), 0, .{ .body = Body.run });
    defer described.deinit();
    var result = fx.run(&env, described);
    defer result.deinit();
    try std.testing.expect(result == .die and result.die.kind == .invalid_configuration);
    try std.testing.expectEqual(@as(usize, 0), calls.load(.acquire));
}

test "COLL-02 COLL-03 factory concurrent traversal creates and releases fresh owning slices each run" {
    var prep = try mem.PreparingMemory.prepareBorrowed(3, coll_plan, coll_backing.slice());
    var prep_io = try PrepIo.prepare(&prep, .{});
    var topo = prep_io.seal();
    defer topo.deinit();
    var memory = prep.seal();
    defer memory.release();

    const Items = struct {
        pub const effect_owned_payload = true;
        allocator: std.mem.Allocator,
        items: []u32,
        live: *std.atomic.Value(usize),
        pub fn deinit(self: *@This()) void {
            self.allocator.free(self.items);
            _ = self.live.fetchSub(1, .acq_rel);
        }
    };
    const Factory = struct {
        fn acquire(_: *const Inputs, _: *const Env) fx.Effect(Items, E, Env) {
            return fx.Effect(Items, E, Env).fromOutcome(struct {
                fn run(env: *const Env) fx.Exit(Items, E) {
                    const alloc = env.memory.allocator(env.work_region) catch
                        return .{ .die = fx.Defect.out_of_memory("factory work region unavailable") };
                    const values = alloc.dupe(u32, &.{ 4, 2, 3, 1 }) catch
                        return .{ .die = fx.Defect.out_of_memory("factory items allocation failed") };
                    _ = env.live.fetchAdd(1, .acq_rel);
                    return .{ .success = .{ .allocator = alloc, .items = values, .live = env.live } };
                }
            }.run);
        }
        fn body(stored: *const Inputs, item: *const u32, _: *const Env) P {
            return P.succeed(item.* * stored.factor);
        }
    };
    var calls: std.atomic.Value(usize) = .init(0);
    var live: std.atomic.Value(usize) = .init(0);
    const env: Env = .{ .memory = memory, .work_region = WORK, .cleanup_region = CLEANUP, .io = topo, .calls = &calls, .live = &live };
    var described = fx.dsl.forEachFactoryConcurrent(WORK_DOMAIN, &env, Inputs{ .factor = 3 }, 2, .{ .items = Factory.acquire, .body = Factory.body });
    defer described.deinit();
    for (0..2) |_| {
        var result = fx.run(&env, described);
        defer result.deinit();
        try std.testing.expect(result == .success);
        try std.testing.expectEqualSlices(u32, &.{ 12, 6, 9, 3 }, result.success.items);
        try std.testing.expectEqual(@as(usize, 0), live.load(.acquire));
    }
}

test "ASYNC-05 erased Effect descriptions preserve retained synchronization evidence before concurrent admission" {
    const Shared = struct {
        references: std.atomic.Value(usize) = .init(1),
        fn retain(self: *@This()) *@This() {
            _ = self.references.fetchAdd(1, .monotonic);
            return self;
        }
        fn release(self: **@This()) void {
            _ = self.*.references.fetchSub(1, .acq_rel);
        }
    };
    inline for (.{ fx.dsl.ownership.Synchronization.single_thread, fx.dsl.ownership.Synchronization.thread_safe }) |synchronization| {
        var prep = try mem.PreparingMemory.prepareBorrowed(3, coll_plan, coll_backing.slice());
        var prep_io = try PrepIo.prepare(&prep, .{});
        var topo = prep_io.seal();
        defer topo.deinit();
        var memory = prep.seal();
        defer memory.release();

        var shared: Shared = .{};
        var calls: std.atomic.Value(usize) = .init(0);
        var live: std.atomic.Value(usize) = .init(0);
        const env: Env = .{ .memory = memory, .work_region = WORK, .cleanup_region = CLEANUP, .io = topo, .calls = &calls, .live = &live };
        const retained = fx.dsl.ownership.retained(&shared, .{ .retain = Shared.retain, .release = Shared.release, .synchronization = synchronization });
        var values = [_]P{P.fromOwned(&env, retained, struct {
            fn value(_: *const @TypeOf(retained), current: *const Env) fx.Exit(u32, E) {
                _ = current.calls.fetchAdd(1, .monotonic);
                return .{ .success = 17 };
            }
        }.value)};
        var description = fx.dsl.forEachConcurrent(WORK_DOMAIN, &env, &values, 1, .{ .body = struct {
            fn invoke(value: *const P, _: *const Env) P {
                return value.borrow();
            }
        }.invoke });
        var result = fx.run(&env, description);
        description.deinit();
        defer result.deinit();
        if (comptime synchronization == .single_thread) {
            try std.testing.expect(result == .die and result.die.kind == .invalid_configuration);
            try std.testing.expectEqual(@as(usize, 0), calls.load(.acquire));
        } else {
            try std.testing.expect(result == .success);
            try std.testing.expectEqual(@as(u32, 17), result.success.items[0]);
        }
        values[0].deinit();
        try std.testing.expectEqual(@as(usize, 1), shared.references.load(.acquire));
    }
}
