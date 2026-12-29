const std = @import("std");
const fx = @import("effect");
const mem = fx.memory;

const META: mem.RegionId = mem.RegionId.named("cap_meta");
const WORK: mem.RegionId = mem.RegionId.named("cap_work");
const CLEANUP: mem.RegionId = mem.RegionId.named("cap_cleanup");
const CPU_DOMAIN: fx.io.IoDomainId = fx.io.IoDomainId.named("cap_cpu");
const CONTROL_DOMAIN: fx.io.IoDomainId = fx.io.IoDomainId.named("cap_control");

const E = enum { expected };
const Env = struct {
    memory: mem.Memory,
    work_region: mem.RegionId,
    cleanup_region: mem.RegionId,
    live: *usize,
    cleaned: *usize,
    invalid: *bool,
    cancel_in_factory: bool = false,
    cancellation: *fx.Cancellation,
};
const P = fx.Effect(u16, E, Env);

const cap_meta_bytes = mem.demand.partitionBytes(true, 3, &.{});
const cap_work_bytes = mem.demand.partitionBytes(false, 3, &.{
    mem.AllocationSpec.of(u64, 65536),
});
const cap_cleanup_bytes = mem.demand.partitionBytes(false, 3, &.{
    mem.AllocationSpec.of(u64, 8192),
});
const cap_plan = mem.comptimePlan(3, .{
    .total = mem.Bytes.new(mem.demand.sumBytes(&.{ cap_meta_bytes, cap_work_bytes, cap_cleanup_bytes })),
    .policy = .bounded_allocation,
    .metadata_region = META,
    .partitions = .{
        .{ .id = META, .capacity = mem.Bytes.new(cap_meta_bytes) },
        .{ .id = WORK, .capacity = mem.Bytes.new(cap_work_bytes) },
        .{ .id = CLEANUP, .capacity = mem.Bytes.new(cap_cleanup_bytes) },
    },
});
var cap_backing: mem.StaticBacking(3, cap_plan) = .{};

const Object = struct {
    pub const effect_owned_payload = true;
    live: *usize,
    cleaned: *usize,
    invalid: *bool,
    pub fn deinit(self: *@This()) void {
        self.live.* -= 1;
    }
    pub fn call(self: *const @This(), env: *const Env) P {
        const first = P.deferBorrowed(@This(), self, stageOne);
        if (!env.cancel_in_factory) return first;
        const last = terminal(self, env);
        env.cancellation.request();
        return last;
    }
    fn valid(env: *const Env) bool {
        if (env.live.* == 1) return true;
        env.invalid.* = true;
        return false;
    }
    fn stageOne(self: *const @This(), env: *const Env) P {
        if (!valid(env)) return P.die(fx.Defect.init(.explicit, "capture owner ended before deferred stage"));
        return P.deferBorrowed(@This(), self, stageTwo);
    }
    fn stageTwo(self: *const @This(), env: *const Env) P {
        if (!valid(env)) return P.die(fx.Defect.init(.explicit, "capture owner ended before deferred stage"));
        return terminal(self, env);
    }
    fn terminal(self: *const @This(), env: *const Env) P {
        const Cleanup = struct {
            pub const effect_owned_payload = true;
            borrowed: *const Object,
            live: *usize,
            cleaned: *usize,
            invalid: *bool,
            pub fn deinit(value: *@This()) void {
                if (value.live.* != 1) {
                    value.invalid.* = true;
                    return;
                }
                if (value.borrowed.live != value.live) value.invalid.* = true;
                value.cleaned.* += 1;
            }
            fn run(value: *const @This(), current: *const Env) fx.Exit(u16, E) {
                if (!Object.valid(current)) return .{ .die = fx.Defect.init(.explicit, "capture owner ended before terminal callback") };
                if (value.borrowed.live != current.live) current.invalid.* = true;
                return .{ .success = 37 };
            }
        };
        return P.fromOwned(env, Cleanup{ .borrowed = self, .live = env.live, .cleaned = env.cleaned, .invalid = env.invalid }, Cleanup.run);
    }
};

test "CAP-04 LIFE-07 explicit owned capture allocates strictly from sealed memory and cleans rejected storage" {
    var prep = try mem.PreparingMemory.prepareBorrowed(3, cap_plan, cap_backing.slice());
    var memory = prep.seal();
    defer memory.release();

    const CapEnv = struct { memory: mem.Memory, work_region: mem.RegionId, answer: u16, calls: *usize };
    const Out = fx.Effect(u16, E, CapEnv);
    const Input = struct {
        pub const effect_owned_payload = true;
        released: *usize,
        fn run(_: *const @This(), env: *const CapEnv) fx.Exit(u16, E) {
            env.calls.* += 1;
            return .{ .success = env.answer };
        }
        pub fn deinit(self: *@This()) void {
            self.released.* += 1;
        }
    };
    var released: usize = 0;
    var calls: usize = 0;
    const first: CapEnv = .{ .memory = memory, .work_region = WORK, .answer = 17, .calls = &calls };
    const second: CapEnv = .{ .memory = memory, .work_region = WORK, .answer = 29, .calls = &calls };
    var described = Out.fromOwned(&first, Input{ .released = &released }, Input.run);
    try std.testing.expectEqual(@as(usize, 0), calls);
    try std.testing.expectEqual(@as(u16, 17), fx.run(&first, described).success);
    try std.testing.expectEqual(@as(u16, 29), fx.run(&second, described).success);
    try std.testing.expectEqual(@as(usize, 0), released);
    described.deinit();
    try std.testing.expectEqual(@as(usize, 1), released);

    var unexecuted = Out.fromOwned(&first, Input{ .released = &released }, Input.run);
    unexecuted.deinit();
    try std.testing.expectEqual(@as(usize, 2), released);

    const empty_work = comptime mem.demand.partitionBytes(false, 2, &.{});
    const empty_meta = comptime mem.demand.partitionBytes(true, 2, &.{});
    const empty_plan = comptime mem.comptimePlan(2, .{
        .total = mem.Bytes.new(mem.demand.sumBytes(&.{ empty_meta, empty_work })),
        .policy = .bounded_allocation,
        .metadata_region = META,
        .partitions = .{
            .{ .id = META, .capacity = mem.Bytes.new(empty_meta) },
            .{ .id = WORK, .capacity = mem.Bytes.new(empty_work) },
        },
    });
    var empty_backing: mem.StaticBacking(2, empty_plan) = .{};
    var empty_prep = try mem.PreparingMemory.prepareBorrowed(2, empty_plan, empty_backing.slice());
    var empty_memory = empty_prep.seal();
    defer empty_memory.release();
    const empty_env: CapEnv = .{ .memory = empty_memory, .work_region = WORK, .answer = 17, .calls = &calls };
    var rejected = Out.fromOwned(&empty_env, Input{ .released = &released }, Input.run);
    defer rejected.deinit();
    const outcome = fx.run(&first, rejected);
    try std.testing.expect(outcome == .die and outcome.die.kind == .out_of_memory);
    try std.testing.expectEqual(@as(usize, 3), released);
    try std.testing.expectEqual(@as(usize, 2), calls);
}

test "CAP-08 LIFE-09 generated captures own nested canonical Effect descriptions" {
    var prep = try mem.PreparingMemory.prepareBorrowed(3, cap_plan, cap_backing.slice());
    var memory = prep.seal();
    defer memory.release();

    const Runtime = struct { memory: mem.Memory, work_region: mem.RegionId };
    const Out = fx.Effect(u16, E, Runtime);
    const Owned = struct {
        pub const effect_owned_payload = true;
        live: *usize,
        calls: *usize,
        pub fn deinit(self: *@This()) void {
            self.live.* -= 1;
        }
        fn run(self: *const @This(), _: *const Runtime) fx.Exit(u16, E) {
            self.calls.* += 1;
            return .{ .success = 37 };
        }
    };
    const Stored = struct { source: Out };
    const Use = struct {
        fn body(stored: *const Stored, _: *const Runtime) Out {
            return stored.source.borrow();
        }
    };
    inline for (.{ .unexecuted, .reused, .cloned }) |mode| {
        var live: usize = 1;
        var calls: usize = 0;
        const env: Runtime = .{ .memory = memory, .work_region = WORK };
        const source = Out.fromOwned(&env, Owned{ .live = &live, .calls = &calls }, Owned.run);
        var captured = fx.dsl.owned(&env, Stored{ .source = source }, Use.body);
        for (0..if (mode == .unexecuted) @as(usize, 0) else 2) |_| {
            var result = fx.run(&env, captured);
            defer result.deinit();
            try std.testing.expect(result == .success and result.success == 37);
            try std.testing.expectEqual(@as(usize, 1), live);
        }
        if (mode == .cloned) {
            var copied = try fx.dsl.ownership.cloneValue(Stored{ .source = source });
            captured.deinit();
            try std.testing.expectEqual(@as(usize, 1), live);
            var result = fx.run(&env, copied.source);
            defer result.deinit();
            try std.testing.expect(result == .success and result.success == 37);
            fx.dsl.ownership.discard(&copied);
        } else captured.deinit();
        try std.testing.expectEqual(@as(usize, 0), live);
        try std.testing.expectEqual(@as(usize, if (mode == .unexecuted) 0 else if (mode == .reused) 2 else 3), calls);
    }
}

fn make(env: *const Env) P {
    env.live.* += 1;
    return fx.Dsl(E, Env).object(env, Object{ .live = env.live, .cleaned = env.cleaned, .invalid = env.invalid });
}

test "CAP-04 LIFE-09 returned deferred chain retains solely job-owned capture through description cleanup" {
    var prep = try mem.PreparingMemory.prepareBorrowed(3, cap_plan, cap_backing.slice());
    var memory = prep.seal();
    defer memory.release();

    var live: usize = 0;
    var cleaned: usize = 0;
    var invalid = false;
    var cancellation: fx.Cancellation = .{};
    const env: Env = .{ .memory = memory, .work_region = WORK, .cleanup_region = CLEANUP, .live = &live, .cleaned = &cleaned, .invalid = &invalid, .cancellation = &cancellation };
    var unexecuted = make(&env);
    unexecuted.deinit();
    try std.testing.expectEqual(@as(usize, 0), live);
    try std.testing.expectEqual(@as(usize, 0), cleaned);
    const described = comptime P.deferEffect(make);
    try std.testing.expectEqual(@as(u16, 37), fx.run(&env, described).success);
    try std.testing.expectEqual(@as(usize, 0), live);
    try std.testing.expectEqual(@as(usize, 1), cleaned);
    try std.testing.expect(!invalid);
}

test "CAP-04 LIFE-07 late cancellation disposes returned description before capture" {
    var prep = try mem.PreparingMemory.prepareBorrowed(3, cap_plan, cap_backing.slice());
    var memory = prep.seal();
    defer memory.release();

    var live: usize = 0;
    var cleaned: usize = 0;
    var invalid = false;
    var cancellation: fx.Cancellation = .{};
    const env: Env = .{ .memory = memory, .work_region = WORK, .cleanup_region = CLEANUP, .live = &live, .cleaned = &cleaned, .invalid = &invalid, .cancellation = &cancellation, .cancel_in_factory = true };
    try std.testing.expect(fx.run(&env, comptime P.deferEffect(make)) == .interrupted);
    try std.testing.expectEqual(@as(usize, 0), live);
    try std.testing.expectEqual(@as(usize, 1), cleaned);
    try std.testing.expect(!invalid);
}

test "LIFE-10 generated retained roots release a long job-owned chain iteratively" {
    const depth: usize = 10_000;
    const CountEnv = struct { memory: mem.Memory, work_region: mem.RegionId, remaining: *usize, live: *usize };
    const Out = fx.Effect(usize, void, CountEnv);
    const c_meta = comptime mem.demand.partitionBytes(true, 2, &.{});
    const c_work = comptime mem.demand.partitionBytes(false, 2, &.{
        mem.AllocationSpec.of(Out.Job, depth * 3),
    });
    const c_plan = comptime mem.comptimePlan(2, .{
        .total = mem.Bytes.new(mem.demand.sumBytes(&.{ c_meta, c_work })),
        .policy = .bounded_allocation,
        .metadata_region = META,
        .partitions = .{
            .{ .id = META, .capacity = mem.Bytes.new(c_meta) },
            .{ .id = WORK, .capacity = mem.Bytes.new(c_work) },
        },
    });
    var c_backing: mem.StaticBacking(2, c_plan) = .{};
    var prep = try mem.PreparingMemory.prepareBorrowed(2, c_plan, c_backing.slice());
    var memory = prep.seal();
    defer memory.release();

    const Link = struct {
        pub const effect_owned_payload = true;
        live: *usize,
        pub fn deinit(self: *@This()) void {
            self.live.* -= 1;
        }
        pub fn call(_: *const @This(), _: *const CountEnv) Out {
            return Out.deferEffect(next);
        }
        fn next(env: *const CountEnv) Out {
            if (env.remaining.* == 0) return Out.succeed(17);
            env.remaining.* -= 1;
            env.live.* += 1;
            return fx.Dsl(void, CountEnv).object(env, @This(){ .live = env.live });
        }
    };
    var remaining: usize = depth;
    var live: usize = 0;
    const env: CountEnv = .{ .memory = memory, .work_region = WORK, .remaining = &remaining, .live = &live };
    try std.testing.expectEqual(@as(usize, 17), fx.run(&env, comptime Out.deferEffect(Link.next)).success);
    try std.testing.expectEqual(@as(usize, 0), live);
}

test "CAP-06 CAP-07 CAP-10 checked aliases consume once on configured IoTopology CPU domain" {
    const io_plan = comptime fx.io.comptimeIoPlan(2, .{
        .control = CONTROL_DOMAIN,
        .domains = .{
            .{
                .id = CPU_DOMAIN,
                .kind = .threaded,
                .capabilities = .{ .threaded = true, .cpu_parallel = true },
                .region = WORK,
                .maximum_owned = 4,
            },
            .{
                .id = CONTROL_DOMAIN,
                .kind = .threaded,
                .capabilities = .{ .threaded = true, .control = true },
                .region = CLEANUP,
                .maximum_owned = 2,
            },
        },
    });
    const PrepIo = fx.io.PreparingIo(2, io_plan);
    const IoTopo = fx.io.IoTopology(2, io_plan);

    const w_meta = comptime mem.demand.partitionBytes(true, 3, &.{});
    const w_work = comptime mem.demand.partitionBytes(false, 3, &.{
        PrepIo.taskPoolAllocationSpec(CPU_DOMAIN),
        mem.AllocationSpec.of(u64, 512),
    });
    const w_cleanup = comptime mem.demand.partitionBytes(false, 3, &.{
        PrepIo.headerAllocationSpec(),
        PrepIo.taskPoolAllocationSpec(CONTROL_DOMAIN),
    });
    const w_plan = comptime mem.comptimePlan(3, .{
        .total = mem.Bytes.new(mem.demand.sumBytes(&.{ w_meta, w_work, w_cleanup })),
        .policy = .bounded_allocation,
        .metadata_region = META,
        .partitions = .{
            .{ .id = META, .capacity = mem.Bytes.new(w_meta) },
            .{ .id = WORK, .capacity = mem.Bytes.new(w_work) },
            .{ .id = CLEANUP, .capacity = mem.Bytes.new(w_cleanup) },
        },
    });
    var w_backing: mem.StaticBacking(3, w_plan) = .{};
    var prep = try mem.PreparingMemory.prepareBorrowed(3, w_plan, w_backing.slice());
    var prep_io = try PrepIo.prepare(&prep, .{});
    var topo = prep_io.seal();
    defer topo.deinit();
    var memory = prep.seal();
    defer memory.release();
    const work_alloc = try memory.allocator(WORK);

    const Input = struct {
        pub const effect_owned_payload = true;
        released: *usize,
        pub fn deinit(self: *@This()) void {
            self.released.* += 1;
        }
    };
    const WorkerEnv = struct { memory: mem.Memory, work_region: mem.RegionId, io: IoTopo };
    const Worker = struct {
        fn run(value: Input, _: *const WorkerEnv) fx.Exit(u32, E) {
            var moved = value;
            moved.deinit();
            return .{ .success = 29 };
        }
    };
    var released: usize = 0;
    const owner = try fx.dsl.captures.OneShot(Input).create(work_alloc, .{ .released = &released });
    defer owner.deinit();
    const one = owner.handle();
    const alias = one;
    const env: WorkerEnv = .{ .memory = memory, .work_region = WORK, .io = topo };
    const described = alias.onCpu(CPU_DOMAIN, Worker.run);
    comptime {
        if (@TypeOf(described) != fx.Effect(u32, E, WorkerEnv)) @compileError("one-shot operation must be exact inferred Effect");
    }
    try std.testing.expectEqual(@as(u32, 29), fx.run(&env, described).success);
    try std.testing.expect(!owner.isAvailable());
    const reused = fx.run(&env, one.effect(Worker.run));
    try std.testing.expect(reused == .die and reused.die.kind == .invalid_configuration);
    try std.testing.expectEqual(@as(usize, 1), released);
}

test "CAP-08 composite moved retained borrowed optional and variant ownership follows active fields" {
    var prep = try mem.PreparingMemory.prepareBorrowed(3, cap_plan, cap_backing.slice());
    var memory = prep.seal();
    defer memory.release();

    const Payload = struct {
        pub const effect_owned_payload = true;
        count: *usize,
        pub fn deinit(self: *@This()) void {
            self.count.* += 1;
        }
    };
    const Shared = struct {
        refs: std.atomic.Value(usize) = .init(1),
        fn retain(self: *@This()) *@This() {
            _ = self.refs.fetchAdd(1, .monotonic);
            return self;
        }
        fn release(value: **@This()) void {
            _ = value.*.refs.fetchSub(1, .acq_rel);
        }
    };
    var shared: Shared = .{};
    var released: usize = 0;
    var input: u16 = 7;
    var live: usize = 0;
    var cleaned: usize = 0;
    var invalid = false;
    var cancellation: fx.Cancellation = .{};
    const env: Env = .{ .memory = memory, .work_region = WORK, .cleanup_region = CLEANUP, .live = &live, .cleaned = &cleaned, .invalid = &invalid, .cancellation = &cancellation };
    const Variant = union(enum) { plain: u8, owned: Payload };
    const Record = struct {
        fn read(value: anytype, _: *const Env) u16 {
            return value.borrowed.*;
        }
    };
    var described = fx.Dsl(E, Env).syncOwned(&env, .{
        .moved = Payload{ .count = &released },
        .shared = fx.dsl.ownership.retained(&shared, .{ .retain = Shared.retain, .release = Shared.release, .synchronization = fx.dsl.ownership.Synchronization.thread_safe }),
        .borrowed = &input,
        .optional = @as(?Payload, .{ .count = &released }),
        .variant = Variant{ .owned = .{ .count = &released } },
    }, Record.read);
    try std.testing.expectEqual(@as(usize, 2), shared.refs.load(.acquire));
    try std.testing.expectEqual(@as(u16, 7), fx.run(&env, described).success);
    described.deinit();
    try std.testing.expectEqual(@as(usize, 3), released);
    try std.testing.expectEqual(@as(usize, 1), shared.refs.load(.acquire));
}

test "ASYNC-05 CAP-05 thread_safe retained captures cross concurrent workers without business cloning" {
    const io_plan = comptime fx.io.comptimeIoPlan(2, .{
        .control = CONTROL_DOMAIN,
        .domains = .{
            .{
                .id = CPU_DOMAIN,
                .kind = .threaded,
                .capabilities = .{ .threaded = true, .cpu_parallel = true },
                .region = WORK,
                .maximum_owned = 4,
            },
            .{
                .id = CONTROL_DOMAIN,
                .kind = .threaded,
                .capabilities = .{ .threaded = true, .control = true },
                .region = CLEANUP,
                .maximum_owned = 2,
            },
        },
    });
    const PrepIo = fx.io.PreparingIo(2, io_plan);
    const IoTopo = fx.io.IoTopology(2, io_plan);

    const w_meta = comptime mem.demand.partitionBytes(true, 3, &.{});
    const w_work = comptime mem.demand.partitionBytes(false, 3, &.{
        PrepIo.taskPoolAllocationSpec(CPU_DOMAIN),
        mem.AllocationSpec.of(u64, 2048),
    });
    const w_cleanup = comptime mem.demand.partitionBytes(false, 3, &.{
        PrepIo.headerAllocationSpec(),
        PrepIo.taskPoolAllocationSpec(CONTROL_DOMAIN),
    });
    const w_plan = comptime mem.comptimePlan(3, .{
        .total = mem.Bytes.new(mem.demand.sumBytes(&.{ w_meta, w_work, w_cleanup })),
        .policy = .bounded_allocation,
        .metadata_region = META,
        .partitions = .{
            .{ .id = META, .capacity = mem.Bytes.new(w_meta) },
            .{ .id = WORK, .capacity = mem.Bytes.new(w_work) },
            .{ .id = CLEANUP, .capacity = mem.Bytes.new(w_cleanup) },
        },
    });
    var w_backing: mem.StaticBacking(3, w_plan) = .{};
    var prep = try mem.PreparingMemory.prepareBorrowed(3, w_plan, w_backing.slice());
    var prep_io = try PrepIo.prepare(&prep, .{});
    var topo = prep_io.seal();
    defer topo.deinit();
    var memory = prep.seal();
    defer memory.release();
    const work_alloc = try memory.allocator(WORK);

    const Shared = struct {
        refs: std.atomic.Value(usize) = .init(1),
        calls: std.atomic.Value(u32) = .init(0),
        fn retain(self: *@This()) *@This() {
            _ = self.refs.fetchAdd(1, .monotonic);
            return self;
        }
        fn release(self: **@This()) void {
            _ = self.*.refs.fetchSub(1, .acq_rel);
        }
    };
    const WorkerEnv = struct { memory: mem.Memory, work_region: mem.RegionId, io: IoTopo };
    const Worker = struct {
        fn run(value: anytype, _: *const WorkerEnv) fx.Exit(u32, E) {
            var moved = value;
            const result = moved.value.calls.fetchAdd(1, .acq_rel);
            moved.deinit();
            return .{ .success = result };
        }
    };
    var shared: Shared = .{};
    const operations = .{ .retain = Shared.retain, .release = Shared.release, .synchronization = fx.dsl.ownership.Synchronization.thread_safe };
    const a = fx.dsl.ownership.retained(&shared, operations);
    const b = fx.dsl.ownership.retained(&shared, operations);
    const first = try fx.dsl.captures.OneShot(@TypeOf(a)).create(work_alloc, a);
    defer first.deinit();
    const second = try fx.dsl.captures.OneShot(@TypeOf(b)).create(work_alloc, b);
    defer second.deinit();
    const env: WorkerEnv = .{ .memory = memory, .work_region = WORK, .io = topo };
    const children = [_]fx.Effect(u32, E, WorkerEnv){
        first.handle().onCpu(CPU_DOMAIN, Worker.run),
        second.handle().onCpu(CPU_DOMAIN, Worker.run),
    };
    var result = fx.run(&env, fx.Effect(u32, E, WorkerEnv).allConcurrent(CPU_DOMAIN, 2, @as([]const fx.Effect(u32, E, WorkerEnv), &children)));
    defer result.deinit();
    try std.testing.expect(result == .success);
    try std.testing.expectEqual(@as(u32, 2), shared.calls.load(.acquire));
    try std.testing.expectEqual(@as(usize, 1), shared.refs.load(.acquire));
}
