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
        .maximum_owned = 4,
    }},
});
const PrepIo = fx.io.PreparingIo(1, io_plan);
const IoTopo = fx.io.IoTopology(1, io_plan);

const E = enum { expected };
const Change = fx.dsl.RefChange(u32, u32);

const Gate = struct {
    io: std.Io,
    started: std.Io.Event = .unset,
    proceed: std.Io.Event = .unset,
    joined: std.atomic.Value(bool) = .init(false),
    result: fx.Exit(Change, E),

    fn wait(self: *Gate, tok: ?*const fx.Cancellation) fx.Exit(Change, E) {
        self.started.set(self.io);
        self.proceed.waitUncancelable(self.io);
        self.joined.store(true, .release);
        if (tok) |t| if (t.isRequested()) return .interrupted;
        return self.result;
    }
};

const Env = struct {
    memory: mem.Memory,
    io: IoTopo,
    work_region: mem.RegionId = WORK,
    cleanup_region: mem.RegionId = CLEANUP,
    gate: ?*Gate = null,
};

const META_BYTES = mem.demand.partitionBytes(true, 3, &.{});
const WORK_BYTES = mem.demand.partitionBytes(false, 3, &.{
    mem.AllocationSpec.of(u64, 256),
});
const CLEANUP_BYTES = mem.demand.partitionBytes(false, 3, &.{
    PrepIo.headerAllocationSpec(),
    PrepIo.taskPoolAllocationSpec(CONTROL),
    mem.AllocationSpec.of(u64, 64),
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

const Seed = struct { initial: u32 };
const Init = struct {
    fn run(seed: *const Seed, _: *const Env) u32 {
        return seed.initial;
    }
};

test "FAC-02 INF-04 inferred Ref initialization and native modifications reuse scope and synchronized state" {
    var backing: mem.StaticBacking(3, memory_plan) = .{};
    var prep = try mem.PreparingMemory.prepareBorrowed(3, memory_plan, backing.slice());
    var prep_io = try PrepIo.prepare(&prep, .{});
    var io_topo = prep_io.seal();
    defer io_topo.deinit();
    var memory = prep.seal();
    defer memory.release();

    const env: Env = .{ .memory = memory, .io = io_topo };
    var scope = fx.Scope(E, CONTROL).init(try memory.allocator(CLEANUP), io_topo.controlIo());
    var acquire = fx.dsl.makeRef(&env, &scope, Seed{ .initial = 4 }, .{ .initialize = Init.run });
    var used = acquire.flatMapOwned(&env, u32, struct {
        fn run(reference: @TypeOf(acquire).Success, current: *const Env) fx.Effect(u32, E, Env) {
            const modified = fx.Dsl(E, Env).modifyRef(reference, .{ .run = struct {
                fn run(value: u32) struct { result: u64, value: u32 } {
                    return .{ .result = value, .value = value + 1 };
                }
            }.run });
            std.debug.assert(fx.run(current, modified) == .success);
            var captured = fx.dsl.modifyRefCaptured(E, current, reference, @as(u32, 3), .{ .run = struct {
                fn run(delta: *const u32, value: u32, _: *const Env) struct { result: u32, value: u32 } {
                    return .{ .result = value, .value = value + delta.* };
                }
            }.run });
            defer captured.deinit();
            std.debug.assert(fx.run(current, captured).success == 5);
            return fx.Dsl(E, Env).getRef(reference);
        }
    }.run);
    var acquired = fx.run(&env, used);
    used.deinit();
    defer acquired.deinit();
    try std.testing.expectEqual(@as(u32, 8), acquired.success);
    var closed = fx.run(&env, fx.Dsl(E, Env).closeScope(&scope));
    defer closed.deinit();
    try std.testing.expect(closed == .success);
    scope.deinit();
}

test "FAC-02 effectful Ref transition commits replacement only on success and preserves failure" {
    var backing: mem.StaticBacking(3, memory_plan) = .{};
    var prep = try mem.PreparingMemory.prepareBorrowed(3, memory_plan, backing.slice());
    var prep_io = try PrepIo.prepare(&prep, .{});
    var io_topo = prep_io.seal();
    defer io_topo.deinit();
    var memory = prep.seal();
    defer memory.release();

    const Operation = struct {
        fn run(should_fail: *const bool, value: u32, _: *const Env) fx.Effect(Change, E, Env) {
            return if (should_fail.*) fx.Effect(Change, E, Env).fail(.expected) else fx.Effect(Change, E, Env).succeed(fx.dsl.refChange(value, value + 1));
        }
    };
    const env: Env = .{ .memory = memory, .io = io_topo };
    var reference = fx.Ref(u32, CONTROL).init(io_topo.controlIo(), 9);
    inline for (.{ true, false }) |fail| {
        var described = fx.dsl.modifyRefEffect(&env, &reference, fail, .{ .run = Operation.run });
        comptime if (@TypeOf(described) != fx.Effect(u32, E, Env)) @compileError("effectful Ref must return exact Effect");
        var result = fx.run(&env, described);
        defer result.deinit();
        described.deinit();
        if (fail) {
            try std.testing.expect(result == .fail and result.fail == .expected);
            try std.testing.expectEqual(@as(u32, 9), reference.get());
        } else {
            try std.testing.expectEqual(@as(u32, 9), result.success);
            try std.testing.expectEqual(@as(u32, 10), reference.get());
        }
    }
}

test "FAC-02 pending Ref transition keeps its lock through resume or cancellation and always releases it" {
    const Operation = struct {
        fn run(_: *const void, _: u32, _: *const Env) fx.Effect(Change, E, Env) {
            return fx.Effect(Change, E, Env).fromAsync(struct {
                fn start(env: *const Env, tok: ?*const fx.Cancellation) fx.Exit(Change, E) {
                    return env.gate.?.wait(tok);
                }
            }.start);
        }
    };
    inline for (.{ false, true }) |cancel| {
        var backing: mem.StaticBacking(3, memory_plan) = .{};
        var prep = try mem.PreparingMemory.prepareBorrowed(3, memory_plan, backing.slice());
        var prep_io = try PrepIo.prepare(&prep, .{});
        var io_topo = prep_io.seal();
        defer io_topo.deinit();
        var memory = prep.seal();
        defer memory.release();

        var gate: Gate = .{ .io = io_topo.controlIo(), .result = .{ .success = fx.dsl.refChange(@as(u32, 9), @as(u32, 10)) } };
        const env: Env = .{ .memory = memory, .io = io_topo, .gate = &gate };
        var reference = fx.Ref(u32, CONTROL).init(io_topo.controlIo(), 9);
        var described = fx.dsl.modifyRefEffect(&env, &reference, @as(void, {}), .{ .run = Operation.run });
        var pending = fx.runAsync(CONTROL, &env, described);
        defer pending.deinit();
        gate.started.waitUncancelable(io_topo.controlIo());
        if (cancel) pending.request();
        gate.proceed.set(io_topo.controlIo());
        var result = pending.join();
        defer result.deinit();
        described.deinit();
        try std.testing.expect(if (cancel) result == .interrupted else result == .success);
        try std.testing.expectEqual(@as(u32, if (cancel) 9 else 10), reference.get());
        try std.testing.expect(gate.joined.load(.acquire));
    }
}

test "FAC-02 ASYNC-03 overlapping effectful Ref transitions serialize replacement reads and writes" {
    const Operation = struct {
        fn run(pending: *const bool, value: u32, _: *const Env) fx.Effect(Change, E, Env) {
            if (!pending.*) return fx.Effect(Change, E, Env).succeed(fx.dsl.refChange(value, value + 1));
            return fx.Effect(Change, E, Env).fromAsync(struct {
                fn start(env: *const Env, tok: ?*const fx.Cancellation) fx.Exit(Change, E) {
                    return env.gate.?.wait(tok);
                }
            }.start);
        }
    };
    var backing: mem.StaticBacking(3, memory_plan) = .{};
    var prep = try mem.PreparingMemory.prepareBorrowed(3, memory_plan, backing.slice());
    var prep_io = try PrepIo.prepare(&prep, .{});
    var io_topo = prep_io.seal();
    defer io_topo.deinit();
    var memory = prep.seal();
    defer memory.release();

    var gate: Gate = .{ .io = io_topo.controlIo(), .result = .{ .success = fx.dsl.refChange(@as(u32, 9), @as(u32, 10)) } };
    const env: Env = .{ .memory = memory, .io = io_topo, .gate = &gate };
    var reference = fx.Ref(u32, CONTROL).init(io_topo.controlIo(), 9);
    var first_description = fx.dsl.modifyRefEffect(&env, &reference, true, .{ .run = Operation.run });
    defer first_description.deinit();
    var first = fx.runAsync(CONTROL, &env, first_description);
    defer first.deinit();
    gate.started.waitUncancelable(io_topo.controlIo());
    var second_description = fx.dsl.modifyRefEffect(&env, &reference, false, .{ .run = Operation.run });
    defer second_description.deinit();
    var second = fx.runAsync(CONTROL, &env, second_description);
    defer second.deinit();
    gate.proceed.set(io_topo.controlIo());
    var first_result = first.join();
    defer first_result.deinit();
    var second_result = second.join();
    defer second_result.deinit();
    try std.testing.expect(first_result == .success and second_result == .success);
    try std.testing.expectEqual(@as(u32, 9), first_result.success);
    try std.testing.expectEqual(@as(u32, 10), second_result.success);
    try std.testing.expectEqual(@as(u32, 11), reference.get());
}

test "FAC-02 CAP-07 native and effectful Ref results transfer nested noncloneable owners once" {
    var backing: mem.StaticBacking(3, memory_plan) = .{};
    var prep = try mem.PreparingMemory.prepareBorrowed(3, memory_plan, backing.slice());
    var prep_io = try PrepIo.prepare(&prep, .{});
    var io_topo = prep_io.seal();
    defer io_topo.deinit();
    var memory = prep.seal();
    defer memory.release();

    const Owner = struct {
        pub const effect_owned_payload = true;
        live: *usize,
        pub fn deinit(self: *@This()) void {
            self.live.* -= 1;
        }
    };
    const Payload = struct { token: Owner };
    const Inputs = struct { owner: Owner, results: *usize };
    const Operation = struct {
        fn native(inputs: *const Inputs, value: u32, _: *const Env) struct { result: Payload, value: u32 } {
            inputs.results.* += 1;
            return .{ .result = .{ .token = .{ .live = inputs.results } }, .value = value + 1 };
        }
        fn effectful(inputs: *const Inputs, _: u32, _: *const Env) fx.Effect(fx.dsl.RefChange(u32, Payload), E, Env) {
            return fx.Effect(fx.dsl.RefChange(u32, Payload), E, Env).fromBorrowed(Inputs, inputs, struct {
                fn run(stored: *const Inputs, _: *const Env) fx.Exit(fx.dsl.RefChange(u32, Payload), E) {
                    stored.results.* += 1;
                    return .{ .success = fx.dsl.refChange(Payload{ .token = .{ .live = stored.results } }, @as(u32, 27)) };
                }
            }.run);
        }
    };
    const env: Env = .{ .memory = memory, .io = io_topo };
    inline for (.{ false, true }) |effectful| {
        var captures: usize = 1;
        var results: usize = 0;
        var reference = fx.Ref(u32, CONTROL).init(io_topo.controlIo(), 9);
        const inputs: Inputs = .{ .owner = .{ .live = &captures }, .results = &results };
        var described = if (effectful) fx.dsl.modifyRefEffect(&env, &reference, inputs, .{ .run = Operation.effectful }) else fx.dsl.modifyRefCaptured(E, &env, &reference, inputs, .{ .run = Operation.native });
        for (0..2) |_| {
            var view = described.borrow();
            var summarized = view.mapOwned(&env, struct {
                fn check(payload: @TypeOf(described).Success) usize {
                    var owned = payload;
                    const live_now = owned.value.token.live.*;
                    owned.deinit();
                    return live_now;
                }
            }.check);
            defer summarized.deinit();
            var result = fx.run(&env, summarized);
            try std.testing.expect(result == .success);
            try std.testing.expectEqual(@as(usize, 1), captures);
            try std.testing.expectEqual(@as(usize, 1), result.success);
            result.deinit();
            try std.testing.expectEqual(@as(usize, 0), results);
        }
        described.deinit();
        try std.testing.expectEqual(@as(usize, 0), captures);
        try std.testing.expectEqual(@as(u32, if (effectful) 27 else 11), reference.get());
    }
}

test "FAC-02 LIFE-07 late cancellation drops owning transition result and leaves Ref unchanged" {
    var backing: mem.StaticBacking(3, memory_plan) = .{};
    var prep = try mem.PreparingMemory.prepareBorrowed(3, memory_plan, backing.slice());
    var prep_io = try PrepIo.prepare(&prep, .{});
    var io_topo = prep_io.seal();
    defer io_topo.deinit();
    var memory = prep.seal();
    defer memory.release();

    const Owner = struct {
        pub const effect_owned_payload = true;
        live: *usize,
        pub fn deinit(self: *@This()) void {
            self.live.* -= 1;
        }
    };
    const Runtime = struct {
        memory: mem.Memory,
        io: IoTopo,
        work_region: mem.RegionId = WORK,
        cleanup_region: mem.RegionId = CLEANUP,
        cancellation: *fx.Cancellation,
        live: *usize,
    };
    const Changed = fx.dsl.RefChange(u32, struct { owner: Owner });
    const Operation = struct {
        fn run(_: *const void, _: u32, _: *const Runtime) fx.Effect(Changed, E, Runtime) {
            return fx.Effect(Changed, E, Runtime).fromOutcome(struct {
                fn complete(env: *const Runtime) fx.Exit(Changed, E) {
                    env.live.* += 1;
                    env.cancellation.request();
                    return .{ .success = .{ .result = .{ .owner = .{ .live = env.live } }, .value = 99 } };
                }
            }.complete);
        }
    };
    var cancellation: fx.Cancellation = .{};
    var live: usize = 0;
    const env: Runtime = .{ .memory = memory, .io = io_topo, .cancellation = &cancellation, .live = &live };
    var reference = fx.Ref(u32, CONTROL).init(io_topo.controlIo(), 9);
    var described = fx.dsl.modifyRefEffect(&env, &reference, @as(void, {}), .{ .run = Operation.run });
    var summarized = described.mapOwned(&env, struct {
        fn check(value: @TypeOf(described).Success) bool {
            var owned = value;
            owned.deinit();
            return true;
        }
    }.check);
    defer summarized.deinit();
    var result = fx.run(&env, summarized);
    defer result.deinit();
    try std.testing.expect(result == .interrupted);
    try std.testing.expectEqual(@as(usize, 0), live);
    try std.testing.expectEqual(@as(u32, 9), reference.get());
}

test "FAC-02 CAP-07 LIFE-01 canonical owning RefChange composes before late cancellation without leaking" {
    var backing: mem.StaticBacking(3, memory_plan) = .{};
    var prep = try mem.PreparingMemory.prepareBorrowed(3, memory_plan, backing.slice());
    var prep_io = try PrepIo.prepare(&prep, .{});
    var io_topo = prep_io.seal();
    defer io_topo.deinit();
    var memory = prep.seal();
    defer memory.release();

    const Owner = struct {
        pub const effect_owned_payload = true;
        live: *usize,
        released: *usize,
        pub fn deinit(self: *@This()) void {
            self.live.* -= 1;
            self.released.* += 1;
        }
    };
    const Runtime = struct {
        memory: mem.Memory,
        io: IoTopo,
        work_region: mem.RegionId = WORK,
        cleanup_region: mem.RegionId = CLEANUP,
        cancellation: *fx.Cancellation,
        live: *usize,
        released: *usize,
    };
    const Changed = fx.dsl.RefChange(u32, struct { owner: Owner });
    const Operation = struct {
        fn create(env: *const Runtime) fx.Exit(Changed, E) {
            env.live.* += 1;
            env.cancellation.request();
            return .{ .success = .{ .result = .{ .owner = .{ .live = env.live, .released = env.released } }, .value = 99 } };
        }
        fn identity(value: Changed) Changed {
            return value;
        }
        fn run(_: *const void, _: u32, _: *const Runtime) fx.Effect(Changed, E, Runtime) {
            return comptime fx.Effect(Changed, E, Runtime).fromOutcome(create).map(identity);
        }
    };
    var cancellation: fx.Cancellation = .{};
    var live: usize = 0;
    var released: usize = 0;
    const env: Runtime = .{ .memory = memory, .io = io_topo, .cancellation = &cancellation, .live = &live, .released = &released };
    var reference = fx.Ref(u32, CONTROL).init(io_topo.controlIo(), 9);
    var described = fx.dsl.modifyRefEffect(&env, &reference, @as(void, {}), .{ .run = Operation.run });
    var summarized = described.mapOwned(&env, struct {
        fn check(value: @TypeOf(described).Success) bool {
            var owned = value;
            owned.deinit();
            return true;
        }
    }.check);
    defer summarized.deinit();
    var result = fx.run(&env, summarized);
    defer result.deinit();
    try std.testing.expect(result == .interrupted);
    try std.testing.expectEqual(@as(u32, 9), reference.get());
    try std.testing.expectEqual(@as(usize, 0), live);
    try std.testing.expectEqual(@as(usize, 1), released);
}

test "FAC-02 native and effectful Ref initializers preserve failure defect interruption and late cancellation" {
    const Mode = enum { failure, defect, interrupted, late_cancellation };
    const Runtime = struct {
        memory: mem.Memory,
        io: IoTopo,
        work_region: mem.RegionId = WORK,
        cleanup_region: mem.RegionId = CLEANUP,
        cancellation: *fx.Cancellation,
        calls: *usize,
    };
    const Operation = struct {
        fn initialize(mode: *const Mode, env: *const Runtime) fx.Exit(u32, E) {
            env.calls.* += 1;
            return switch (mode.*) {
                .failure => .{ .fail = .expected },
                .defect => .{ .die = fx.Defect.init(.explicit, "initializer defect") },
                .interrupted => .interrupted,
                .late_cancellation => blk: {
                    env.cancellation.request();
                    break :blk .{ .success = 17 };
                },
            };
        }
        fn effectful(mode: *const Mode, _: *const Runtime) fx.Effect(u32, E, Runtime) {
            return fx.Effect(u32, E, Runtime).fromBorrowed(Mode, mode, initialize);
        }
    };
    inline for (.{ false, true }) |effectful| for (std.meta.tags(Mode)) |mode| {
        var backing: mem.StaticBacking(3, memory_plan) = .{};
        var prep = try mem.PreparingMemory.prepareBorrowed(3, memory_plan, backing.slice());
        var prep_io = try PrepIo.prepare(&prep, .{});
        var io_topo = prep_io.seal();
        defer io_topo.deinit();
        var memory = prep.seal();
        defer memory.release();

        var cancellation: fx.Cancellation = .{};
        var calls: usize = 0;
        const env: Runtime = .{ .memory = memory, .io = io_topo, .cancellation = &cancellation, .calls = &calls };
        var scope = fx.Scope(E, CONTROL).init(try memory.allocator(CLEANUP), io_topo.controlIo());
        var described = fx.dsl.makeRef(&env, &scope, mode, .{ .initialize = if (effectful) Operation.effectful else Operation.initialize });
        var checked = described.mapOwned(&env, struct {
            fn ok(_: @TypeOf(described).Success) bool {
                return true;
            }
        }.ok);
        var result = fx.run(&env, checked);
        checked.deinit();
        defer result.deinit();
        try std.testing.expectEqual(@as(usize, 1), calls);
        switch (mode) {
            .failure => try std.testing.expect(result == .fail and result.fail == .expected),
            .defect => try std.testing.expect(result == .die and std.mem.eql(u8, result.die.message, "initializer defect")),
            .interrupted, .late_cancellation => try std.testing.expect(result == .interrupted),
        }
        cancellation = .{};
        var cleanup = fx.run(&env, fx.Dsl(E, Runtime).closeScope(&scope));
        defer cleanup.deinit();
        try std.testing.expect(cleanup == .success);
        scope.deinit();
    };
}
