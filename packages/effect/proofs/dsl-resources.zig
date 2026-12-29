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

const E = enum { body, release };
const OutcomeMode = enum { success, fail, die, interrupted };

const Gate = struct {
    io: std.Io,
    started: std.Io.Event = .unset,
    proceed: std.Io.Event = .unset,
    joined: std.atomic.Value(bool) = .init(false),
    result: fx.Exit(void, E),

    fn wait(self: *Gate, tok: ?*const fx.Cancellation) fx.Exit(void, E) {
        self.started.set(self.io);
        self.proceed.waitUncancelable(self.io);
        self.joined.store(true, .release);
        if (tok) |t| if (t.isRequested()) return .interrupted;
        return self.result;
    }
};

const State = struct {
    acquired: usize = 0,
    released: usize = 0,
    owners: std.atomic.Value(usize) = .init(0),
    invalid: bool = false,
    order: [4]usize = @splat(0),
    pending_gate: ?*Gate = null,
    primary: ?fx.PrimaryOutcome(E) = null,
};

const Env = struct {
    memory: mem.Memory,
    io: IoTopo,
    work_region: mem.RegionId = WORK,
    cleanup_region: mem.RegionId = CLEANUP,
    state: *State,
    scope: *fx.Scope(E, CONTROL),
    gate: ?*Gate = null,
    fail_acquire: bool = false,
    fail_release: bool = false,
    body_outcome: OutcomeMode = .success,
};

const META_BYTES = mem.demand.partitionBytes(true, 3, &.{});
const WORK_BYTES = mem.demand.partitionBytes(false, 3, &.{
    mem.AllocationSpec.of(u64, 512),
});
const CLEANUP_BYTES = mem.demand.partitionBytes(false, 3, &.{
    PrepIo.headerAllocationSpec(),
    PrepIo.taskPoolAllocationSpec(CONTROL),
    mem.AllocationSpec.of(u64, 128),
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

const Unit = fx.Effect(void, E, Env);
const Resource = struct { allocator: std.mem.Allocator, inputs: *const Inputs, number: usize };
const Acquire = fx.Effect(*Resource, E, Env);
const Owner = struct {
    pub const effect_owned_payload = true;
    state: *State,
    pub fn deinit(self: *@This()) void {
        if (self.state.pending_gate) |gate| if (!gate.joined.load(.acquire)) {
            self.state.invalid = true;
        };
        _ = self.state.owners.fetchSub(1, .acq_rel);
    }
};
const Inputs = struct { owner: Owner, marker: u32 };
fn inputs(state: *State) Inputs {
    _ = state.owners.fetchAdd(1, .acq_rel);
    return .{ .owner = .{ .state = state }, .marker = 31 };
}

const Scoped = struct {
    fn acquire(stored: *const Inputs, _: *const Env) Acquire {
        return Acquire.fromBorrowed(Inputs, stored, struct {
            fn run(value: *const Inputs, env: *const Env) fx.Exit(*Resource, E) {
                if (env.fail_acquire) return .{ .fail = .body };
                const alloc = env.memory.allocator(WORK) catch return .{ .die = fx.Defect.out_of_memory("work region unavailable") };
                const resource = alloc.create(Resource) catch return .{ .die = fx.Defect.out_of_memory("resource allocation failed") };
                env.state.acquired += 1;
                resource.* = .{ .allocator = alloc, .inputs = value, .number = env.state.acquired };
                return .{ .success = resource };
            }
        }.run);
    }
    fn release(_: *const Inputs, resource: *Resource, _: *const Env) Unit {
        return Unit.deferBorrowed(Resource, resource, struct {
            fn build(value: *const Resource, _: *const Env) Unit {
                const cleanup = struct {
                    fn run(item: *const Resource, current: *const Env) fx.Exit(void, E) {
                        if (current.state.owners.load(.acquire) == 0) {
                            current.state.invalid = true;
                        } else if (item.inputs.marker != 31) current.state.invalid = true;
                        current.state.order[current.state.released] = item.number;
                        current.state.released += 1;
                        item.allocator.destroy(@constCast(item));
                        return if (current.fail_release) .{ .fail = .release } else .{ .success = {} };
                    }
                }.run;
                return Unit.fromBorrowed(Resource, value, cleanup);
            }
        }.build);
    }
};
const scope_roles = .{ .acquire = Scoped.acquire, .release = Scoped.release };

test "RES-02 COMP-03 nested using of ResourceValue preserves the single bracket owner" {
    var backing: mem.StaticBacking(3, memory_plan) = .{};
    var prep = try mem.PreparingMemory.prepareBorrowed(3, memory_plan, backing.slice());
    var prep_io = try PrepIo.prepare(&prep, .{});
    var io_topo = prep_io.seal();
    defer io_topo.deinit();
    var memory = prep.seal();
    defer memory.release();

    const Binding = struct {
        fn acquire(env: *const Env) fx.Exit(u32, E) {
            env.state.acquired += 1;
            return .{ .success = 19 };
        }
        fn release(_: u32, _: fx.PrimaryOutcome(E)) Unit {
            return Unit.sync(struct {
                fn run(env: *const Env) void {
                    env.state.released += 1;
                }
            }.run);
        }
        fn outer(resource: fx.ResourceValue(u32)) fx.Effect(u32, E, Env) {
            return fx.dsl.using(resource, .{ .body = inner });
        }
        fn inner(resource: fx.ResourceValue(u32)) fx.Effect(u32, E, Env) {
            return fx.Effect(u32, E, Env).succeed(resource.value + 1);
        }
    };
    const binding = comptime fx.dsl.resourceBinding(.{ .acquire = fx.Effect(u32, E, Env).fromOutcome(Binding.acquire), .release = Binding.release });
    const described = comptime fx.dsl.using(binding, .{ .body = Binding.outer });
    comptime if (@TypeOf(described) != fx.Effect(u32, E, Env)) @compileError("using must return exact Effect");
    const composed = comptime described.map(struct {
        fn add(value: u32) u64 {
            return value + 2;
        }
    }.add);
    var state: State = .{};
    var scope = fx.Scope(E, CONTROL).init(try memory.allocator(CLEANUP), io_topo.controlIo());
    const env: Env = .{ .memory = memory, .io = io_topo, .state = &state, .scope = &scope };
    try std.testing.expectEqual(@as(usize, 0), state.acquired);
    try std.testing.expectEqual(@as(u64, 22), fx.run(&env, composed).success);
    try std.testing.expectEqual(@as(usize, 1), state.acquired);
    try std.testing.expectEqual(@as(usize, 1), state.released);
    var closed = fx.run(&env, fx.Dsl(E, Env).closeScope(&scope));
    closed.deinit();
    scope.deinit();
}

test "RES-03 CAP-04 existing scope retains runtime capture after acquisition description deinit" {
    var backing: mem.StaticBacking(3, memory_plan) = .{};
    var prep = try mem.PreparingMemory.prepareBorrowed(3, memory_plan, backing.slice());
    var prep_io = try PrepIo.prepare(&prep, .{});
    var io_topo = prep_io.seal();
    defer io_topo.deinit();
    var memory = prep.seal();
    defer memory.release();

    var state: State = .{};
    var scope = fx.Scope(E, CONTROL).init(try memory.allocator(CLEANUP), io_topo.controlIo());
    const env: Env = .{ .memory = memory, .io = io_topo, .state = &state, .scope = &scope };
    var described = fx.dsl.scopeAcquire(&env, &scope, inputs(&state), scope_roles);
    comptime if (@TypeOf(described) != Acquire) @compileError("scopeAcquire must return exact Effect");
    try std.testing.expectEqual(@as(usize, 0), state.acquired);
    const is_ok = struct {
        fn check(_: *Resource) bool {
            return true;
        }
    }.check;
    var first_view = described.borrow();
    var check_first = first_view.mapOwned(&env, is_ok);
    defer check_first.deinit();
    var second_view = described.borrow();
    var check_second = second_view.mapOwned(&env, is_ok);
    defer check_second.deinit();
    try std.testing.expect(fx.run(&env, check_first) == .success);
    try std.testing.expect(fx.run(&env, check_second) == .success);
    described.deinit();
    try std.testing.expectEqual(@as(usize, 1), state.owners.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), state.released);
    var closed = fx.run(&env, fx.Dsl(E, Env).closeScope(&scope));
    defer closed.deinit();
    try std.testing.expect(closed == .success);
    scope.deinit();
    try std.testing.expectEqualSlices(usize, &.{ 2, 1 }, state.order[0..2]);
    try std.testing.expectEqual(@as(usize, 0), state.owners.load(.acquire));
    try std.testing.expect(!state.invalid);
}

test "RES-03 LIFE-07 acquisition failure and closed registration release captures exactly once" {
    inline for (.{ true, false }) |fail_acquire| {
        var backing: mem.StaticBacking(3, memory_plan) = .{};
        var prep = try mem.PreparingMemory.prepareBorrowed(3, memory_plan, backing.slice());
        var prep_io = try PrepIo.prepare(&prep, .{});
        var io_topo = prep_io.seal();
        defer io_topo.deinit();
        var memory = prep.seal();
        defer memory.release();

        var state: State = .{};
        var scope = fx.Scope(E, CONTROL).init(try memory.allocator(CLEANUP), io_topo.controlIo());
        const env: Env = .{ .memory = memory, .io = io_topo, .state = &state, .scope = &scope, .fail_acquire = fail_acquire };
        const is_ok = struct {
            fn check(_: *Resource) bool {
                return true;
            }
        }.check;
        if (!fail_acquire) {
            var earlier = fx.dsl.scopeAcquire(&env, &scope, inputs(&state), scope_roles);
            var earlier_ok = earlier.mapOwned(&env, is_ok);
            try std.testing.expect(fx.run(&env, earlier_ok) == .success);
            earlier_ok.deinit();
            var closed = fx.run(&env, fx.Dsl(E, Env).closeScope(&scope));
            closed.deinit();
        }
        var described = fx.dsl.scopeAcquire(&env, &scope, inputs(&state), scope_roles);
        var described_ok = described.mapOwned(&env, is_ok);
        var result = fx.run(&env, described_ok);
        described_ok.deinit();
        defer result.deinit();
        if (fail_acquire) try std.testing.expect(result == .fail and result.fail == .body) else try std.testing.expect(result == .die and result.die.kind == .invalid_configuration);
        var closed = fx.run(&env, fx.Dsl(E, Env).closeScope(&scope));
        closed.deinit();
        scope.deinit();
        try std.testing.expectEqual(state.acquired, state.released);
        try std.testing.expectEqual(@as(usize, 0), state.owners.load(.acquire));
        try std.testing.expect(!state.invalid);
    }
}

test "RES-03 registerFinalizer captures run in reverse order and remain scope-owned" {
    var backing: mem.StaticBacking(3, memory_plan) = .{};
    var prep = try mem.PreparingMemory.prepareBorrowed(3, memory_plan, backing.slice());
    var prep_io = try PrepIo.prepare(&prep, .{});
    var io_topo = prep_io.seal();
    defer io_topo.deinit();
    var memory = prep.seal();
    defer memory.release();

    const Finalize = struct {
        fn run(stored: *const Inputs, _: *const Env) Unit {
            return Unit.fromBorrowed(Inputs, stored, struct {
                fn run(value: *const Inputs, env: *const Env) fx.Exit(void, E) {
                    if (env.state.owners.load(.acquire) == 0) env.state.invalid = true;
                    env.state.order[env.state.released] = value.marker;
                    env.state.released += 1;
                    return .{ .success = {} };
                }
            }.run);
        }
    };
    var state: State = .{};
    var scope = fx.Scope(E, CONTROL).init(try memory.allocator(CLEANUP), io_topo.controlIo());
    const env: Env = .{ .memory = memory, .io = io_topo, .state = &state, .scope = &scope };
    inline for (.{ 1, 2 }) |marker| {
        var captured = inputs(&state);
        captured.marker = marker;
        var described = fx.dsl.registerFinalizer(&env, &scope, captured, .{ .run = Finalize.run });
        comptime if (@TypeOf(described) != Unit) @compileError("registerFinalizer must return exact Effect");
        try std.testing.expect(fx.run(&env, described) == .success);
        described.deinit();
    }
    try std.testing.expectEqual(@as(usize, 0), state.released);
    var closed = fx.run(&env, fx.Dsl(E, Env).closeScope(&scope));
    defer closed.deinit();
    try std.testing.expect(closed == .success);
    scope.deinit();
    try std.testing.expectEqualSlices(usize, &.{ 2, 1 }, state.order[0..2]);
    try std.testing.expectEqual(@as(usize, 0), state.owners.load(.acquire));
}

test "RES-03 LIFE-05 pending finalizer retains capture through cancellation join and teardown" {
    const Finalize = struct {
        fn run(stored: *const Inputs, _: *const Env) Unit {
            return Unit.fromAsyncBorrowed(Inputs, stored, struct {
                fn start(value: *const Inputs, current: *const Env, tok: ?*const fx.Cancellation) fx.Exit(void, E) {
                    if (current.state.owners.load(.acquire) == 0) {
                        current.state.invalid = true;
                        return .{ .die = fx.Defect.init(.explicit, "capture ended before release start") };
                    }
                    if (value.marker != 31) current.state.invalid = true;
                    return current.gate.?.wait(tok);
                }
            }.start);
        }
    };
    inline for (.{ false, true }) |fail_release| {
        var backing: mem.StaticBacking(3, memory_plan) = .{};
        var prep = try mem.PreparingMemory.prepareBorrowed(3, memory_plan, backing.slice());
        var prep_io = try PrepIo.prepare(&prep, .{});
        var io_topo = prep_io.seal();
        defer io_topo.deinit();
        var memory = prep.seal();
        defer memory.release();

        var gate: Gate = .{ .io = io_topo.controlIo(), .result = if (fail_release) .{ .fail = .release } else .{ .success = {} } };
        var state: State = .{ .pending_gate = &gate };
        var scope = fx.Scope(E, CONTROL).init(try memory.allocator(CLEANUP), io_topo.controlIo());
        const env: Env = .{ .memory = memory, .io = io_topo, .state = &state, .scope = &scope, .gate = &gate };
        var described = fx.dsl.registerFinalizer(&env, &scope, inputs(&state), .{ .run = Finalize.run });
        try std.testing.expect(fx.run(&env, described) == .success);
        described.deinit();
        var pending = fx.runAsync(CONTROL, &env, fx.Dsl(E, Env).closeScope(&scope));
        defer pending.deinit();
        gate.started.waitUncancelable(io_topo.controlIo());
        try std.testing.expectEqual(@as(usize, 1), state.owners.load(.acquire));
        pending.request();
        gate.proceed.set(io_topo.controlIo());
        var closed = pending.join();
        try std.testing.expect(if (fail_release) closed == .finalization_failed else closed == .interrupted);
        closed.deinit();
        scope.deinit();
        try std.testing.expect(gate.joined.load(.acquire));
        try std.testing.expectEqual(@as(usize, 0), state.owners.load(.acquire));
        try std.testing.expect(!state.invalid);
    }
}

test "RES-02 CAP-04 captured using body retains inputs without taking a second resource owner" {
    var backing: mem.StaticBacking(3, memory_plan) = .{};
    var prep = try mem.PreparingMemory.prepareBorrowed(3, memory_plan, backing.slice());
    var prep_io = try PrepIo.prepare(&prep, .{});
    var io_topo = prep_io.seal();
    defer io_topo.deinit();
    var memory = prep.seal();
    defer memory.release();

    const Nested = struct {
        fn body(resource: fx.ResourceValue(u32), env: *const Env) fx.Effect(u32, E, Env) {
            return fx.dsl.usingCaptured(env, resource, inputs(env.state), .{ .body = combine });
        }
        fn combine(stored: *const Inputs, resource: fx.ResourceValue(u32), env: *const Env) fx.Effect(u32, E, Env) {
            const P = fx.Effect(u32, E, Env);
            const Captured = struct { stored: *const Inputs, resource: u32 };
            const callback = struct {
                fn run(value: *const Captured, current: *const Env) fx.Exit(u32, E) {
                    if (current.state.owners.load(.acquire) == 0) return .{ .die = fx.Defect.init(.explicit, "using inputs ended before deferred body") };
                    return .{ .success = value.stored.marker + value.resource };
                }
            }.run;
            return P.fromOwned(env, Captured{ .stored = stored, .resource = resource.value }, callback);
        }
    };
    const AcquireValue = fx.Effect(u32, E, Env);
    const described = comptime AcquireValue.succeed(7).acquireRelease(struct {
        fn body(value: u32, env: *const Env) AcquireValue {
            return Nested.body(.{ .value = value }, env);
        }
    }.body, struct {
        fn release(_: u32, _: fx.PrimaryOutcome(E)) Unit {
            return Unit.sync(struct {
                fn run(env: *const Env) void {
                    env.state.released += 1;
                }
            }.run);
        }
    }.release);
    var state: State = .{};
    var scope = fx.Scope(E, CONTROL).init(try memory.allocator(CLEANUP), io_topo.controlIo());
    const env: Env = .{ .memory = memory, .io = io_topo, .state = &state, .scope = &scope };
    try std.testing.expectEqual(@as(u32, 38), fx.run(&env, described).success);
    try std.testing.expectEqual(@as(usize, 1), state.released);
    try std.testing.expectEqual(@as(usize, 0), state.owners.load(.acquire));
    var closed = fx.run(&env, fx.Dsl(E, Env).closeScope(&scope));
    closed.deinit();
    scope.deinit();
}

test "RES-01 LIFE-01 captured resource roles preserve primary outcomes and exactly-once release" {
    const Named = struct {
        fn body(stored: *const Inputs, _: *Resource, _: *const Env) fx.Effect(u32, E, Env) {
            return fx.Effect(u32, E, Env).fromBorrowed(Inputs, stored, struct {
                fn run(value: *const Inputs, env: *const Env) fx.Exit(u32, E) {
                    if (env.state.owners.load(.acquire) == 0) return .{ .die = fx.Defect.init(.explicit, "resource capture ended during body") };
                    return switch (env.body_outcome) {
                        .success => .{ .success = value.marker },
                        .fail => .{ .fail = .body },
                        .die => .{ .die = fx.Defect.init(.explicit, "body defect") },
                        .interrupted => .interrupted,
                    };
                }
            }.run);
        }
        fn release(stored: *const Inputs, resource: *Resource, primary: fx.PrimaryOutcome(E), env: *const Env) Unit {
            env.state.primary = primary;
            return Scoped.release(stored, resource, env);
        }
    };
    inline for (std.meta.tags(OutcomeMode)) |mode| {
        inline for (.{ false, true }) |cleanup_failure| {
            var backing: mem.StaticBacking(3, memory_plan) = .{};
            var prep = try mem.PreparingMemory.prepareBorrowed(3, memory_plan, backing.slice());
            var prep_io = try PrepIo.prepare(&prep, .{});
            var io_topo = prep_io.seal();
            defer io_topo.deinit();
            var memory = prep.seal();
            defer memory.release();

            var state: State = .{};
            var scope = fx.Scope(E, CONTROL).init(try memory.allocator(CLEANUP), io_topo.controlIo());
            const env: Env = .{ .memory = memory, .io = io_topo, .state = &state, .scope = &scope, .body_outcome = mode, .fail_release = cleanup_failure };
            var described = fx.dsl.resourceCaptured(&env, inputs(&state), .{ .acquire = Scoped.acquire, .body = Named.body, .release = Named.release });
            comptime if (@TypeOf(described) != fx.Effect(u32, E, Env)) @compileError("resourceCaptured must return exact Effect");
            var result = fx.run(&env, described);
            described.deinit();
            defer result.deinit();
            var closed = fx.run(&env, fx.Dsl(E, Env).closeScope(&scope));
            closed.deinit();
            scope.deinit();
            try std.testing.expectEqual(state.acquired, state.released);
            try std.testing.expectEqual(@as(usize, 0), state.owners.load(.acquire));
            try std.testing.expect(!state.invalid);
            if (cleanup_failure) {
                try std.testing.expect(result == .finalization_failed);
                try std.testing.expectEqual(E.release, result.finalization_failed.first.release_failure);
            } else switch (mode) {
                .success => try std.testing.expectEqual(@as(u32, 31), result.success),
                .fail => try std.testing.expect(result == .fail and result.fail == .body),
                .die => try std.testing.expect(result == .die),
                .interrupted => try std.testing.expect(result == .interrupted),
            }
            try std.testing.expect(state.primary != null);
            switch (mode) {
                .success => try std.testing.expect(state.primary.? == .succeeded),
                .fail => try std.testing.expect(state.primary.? == .failed),
                .die => try std.testing.expect(state.primary.? == .defected),
                .interrupted => try std.testing.expect(state.primary.? == .was_interrupted),
            }
        }
    }
}

test "RES-03 CAP-12 named scoped body closes its registered resources with runtime inputs" {
    var backing: mem.StaticBacking(3, memory_plan) = .{};
    var prep = try mem.PreparingMemory.prepareBorrowed(3, memory_plan, backing.slice());
    var prep_io = try PrepIo.prepare(&prep, .{});
    var io_topo = prep_io.seal();
    defer io_topo.deinit();
    var memory = prep.seal();
    defer memory.release();

    const Body = struct {
        fn run(stored: *const Inputs, scope: *fx.Scope(E, CONTROL), env: *const Env) fx.Effect(u32, E, Env) {
            var acquired = fx.dsl.scopeAcquire(env, scope, .{ .borrowed = stored }, .{
                .acquire = struct {
                    fn acquire(value: anytype, current: *const Env) Acquire {
                        return Scoped.acquire(value.borrowed, current);
                    }
                }.acquire,
                .release = struct {
                    fn release(value: anytype, resource: *Resource, current: *const Env) Unit {
                        return Scoped.release(value.borrowed, resource, current);
                    }
                }.release,
            });
            return acquired.mapOwned(env, struct {
                fn value(resource: *Resource) u32 {
                    return resource.inputs.marker;
                }
            }.value);
        }
    };
    var state: State = .{};
    var scope = fx.Scope(E, CONTROL).init(try memory.allocator(CLEANUP), io_topo.controlIo());
    const env: Env = .{ .memory = memory, .io = io_topo, .state = &state, .scope = &scope };
    var described = fx.dsl.scopedCaptured(&env, inputs(&state), .{ .body = Body.run });
    var result = fx.run(&env, described);
    defer result.deinit();
    described.deinit();
    try std.testing.expectEqual(@as(u32, 31), result.success);
    try std.testing.expectEqual(@as(usize, 1), state.released);
    try std.testing.expectEqual(@as(usize, 0), state.owners.load(.acquire));
    try std.testing.expect(!state.invalid);
    var closed = fx.run(&env, fx.Dsl(E, Env).closeScope(&scope));
    closed.deinit();
    scope.deinit();
}

test "RES-05 explicit release type adapter generates the same resource binding" {
    var backing: mem.StaticBacking(3, memory_plan) = .{};
    var prep = try mem.PreparingMemory.prepareBorrowed(3, memory_plan, backing.slice());
    var prep_io = try PrepIo.prepare(&prep, .{});
    var io_topo = prep_io.seal();
    defer io_topo.deinit();
    var memory = prep.seal();
    defer memory.release();

    const Adapter = struct {
        pub fn release(_: u32, _: fx.PrimaryOutcome(E)) Unit {
            return Unit.sync(struct {
                fn run(env: *const Env) void {
                    env.state.released += 1;
                }
            }.run);
        }
    };
    const binding = comptime fx.dsl.resourceBinding(.{ .acquire = fx.Effect(u32, E, Env).succeed(9), .adapter = Adapter });
    const described = comptime fx.dsl.using(binding, .{ .body = struct {
        fn run(value: fx.ResourceValue(u32)) fx.Effect(u32, E, Env) {
            return fx.Effect(u32, E, Env).succeed(value.value);
        }
    }.run });
    var state: State = .{};
    var scope = fx.Scope(E, CONTROL).init(try memory.allocator(CLEANUP), io_topo.controlIo());
    const env: Env = .{ .memory = memory, .io = io_topo, .state = &state, .scope = &scope };
    try std.testing.expectEqual(@as(u32, 9), fx.run(&env, described).success);
    try std.testing.expectEqual(@as(usize, 1), state.released);
    var closed = fx.run(&env, fx.Dsl(E, Env).closeScope(&scope));
    closed.deinit();
    scope.deinit();
}

test "RES-01 named static resource roles match the direct bracket and expose primary outcome" {
    var backing: mem.StaticBacking(3, memory_plan) = .{};
    var prep = try mem.PreparingMemory.prepareBorrowed(3, memory_plan, backing.slice());
    var prep_io = try PrepIo.prepare(&prep, .{});
    var io_topo = prep_io.seal();
    defer io_topo.deinit();
    var memory = prep.seal();
    defer memory.release();

    const Roles = struct {
        fn body(value: u32) fx.Effect(u32, E, Env) {
            return fx.Effect(u32, E, Env).succeed(value + 2);
        }
        fn release(_: u32, primary: fx.PrimaryOutcome(E), env: *const Env) Unit {
            env.state.primary = primary;
            return Unit.sync(struct {
                fn run(current: *const Env) void {
                    current.state.released += 1;
                }
            }.run);
        }
    };
    const acquire = comptime fx.Effect(u32, E, Env).succeed(7);
    const named = comptime fx.dsl.resource(.{ .acquire = acquire, .body = Roles.body, .release = Roles.release });
    const direct = comptime acquire.acquireRelease(Roles.body, Roles.release);
    var state: State = .{};
    var scope = fx.Scope(E, CONTROL).init(try memory.allocator(CLEANUP), io_topo.controlIo());
    const env: Env = .{ .memory = memory, .io = io_topo, .state = &state, .scope = &scope };
    try std.testing.expectEqual(@as(usize, 0), state.released);
    try std.testing.expectEqual(fx.run(&env, direct).success, fx.run(&env, named).success);
    try std.testing.expectEqual(@as(usize, 2), state.released);
    try std.testing.expect(state.primary.? == .succeeded);
    var closed = fx.run(&env, fx.Dsl(E, Env).closeScope(&scope));
    closed.deinit();
    scope.deinit();
}

test "RES-02 CAP-08 canonical ResourceValue fields stay borrowed inside generated captures" {
    var backing: mem.StaticBacking(3, memory_plan) = .{};
    var prep = try mem.PreparingMemory.prepareBorrowed(3, memory_plan, backing.slice());
    var prep_io = try PrepIo.prepare(&prep, .{});
    var io_topo = prep_io.seal();
    defer io_topo.deinit();
    var memory = prep.seal();
    defer memory.release();

    const Buffer = struct {
        pub const effect_owned_payload = true;
        allocator: std.mem.Allocator,
        bytes: []u8,
        state: *State,
        pub fn deinit(self: *@This()) void {
            if (self.state.owners.swap(0, .acq_rel) != 1) {
                self.state.invalid = true;
                return;
            }
            self.allocator.free(self.bytes);
            self.state.released += 1;
        }
    };
    const Roles = struct {
        fn acquire(env: *const Env) fx.Exit(Buffer, E) {
            const alloc = env.memory.allocator(WORK) catch return .{ .die = fx.Defect.out_of_memory("work region unavailable") };
            const bytes = alloc.dupe(u8, "borrowed") catch return .{ .die = fx.Defect.out_of_memory("buffer allocation failed") };
            env.state.owners.store(1, .release);
            return .{ .success = .{ .allocator = alloc, .bytes = bytes, .state = env.state } };
        }
        fn body(value: Buffer, env: *const Env) fx.Effect(u32, E, Env) {
            return fx.dsl.owned(env, .{ .resource = fx.ResourceValue(Buffer){ .value = value } }, struct {
                fn run(captured: anytype, current: *const Env) fx.Effect(u32, E, Env) {
                    const P = fx.Effect(u32, E, Env);
                    if (current.state.owners.load(.acquire) != 1) return P.die(fx.Defect.init(.explicit, "resource owner ended before captured body"));
                    return P.succeed(@intCast(captured.resource.value.bytes.len));
                }
            }.run);
        }
        fn release(value: Buffer, _: fx.PrimaryOutcome(E), env: *const Env) Unit {
            if (env.state.owners.load(.acquire) != 1) env.state.invalid = true;
            return Unit.fromOwned(env, value, struct {
                fn run(_: *const Buffer, _: *const Env) fx.Exit(void, E) {
                    return .{ .success = {} };
                }
            }.run);
        }
    };
    const described = comptime fx.dsl.resource(.{ .acquire = fx.Effect(Buffer, E, Env).fromOutcome(Roles.acquire), .body = Roles.body, .release = Roles.release });
    var state: State = .{};
    var scope = fx.Scope(E, CONTROL).init(try memory.allocator(CLEANUP), io_topo.controlIo());
    const env: Env = .{ .memory = memory, .io = io_topo, .state = &state, .scope = &scope };
    var result = fx.run(&env, described);
    defer result.deinit();
    try std.testing.expect(result == .success);
    try std.testing.expectEqual(@as(u32, 8), result.success);
    try std.testing.expect(!state.invalid);
    try std.testing.expectEqual(@as(usize, 1), state.released);
    var closed = fx.run(&env, fx.Dsl(E, Env).closeScope(&scope));
    closed.deinit();
    scope.deinit();
}
