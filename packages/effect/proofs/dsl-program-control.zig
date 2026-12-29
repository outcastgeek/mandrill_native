const std = @import("std");
const fx = @import("effect");
const mem = fx.memory;
const p = fx.dsl.program;

const E = enum { expected };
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

const Counts = struct {
    live: usize = 0,
    created: usize = 0,
    yes: usize = 0,
    no: usize = 0,
    later: usize = 0,
    active: [2]bool = .{ false, false },
    released: [2]u8 = .{ 0, 0 },
    releases: usize = 0,
};

const Env = struct {
    memory: mem.Memory,
    io: IoTopo,
    work_region: mem.RegionId = WORK,
    cleanup_region: mem.RegionId = CLEANUP,
    counts: *Counts,
    choose: bool,
    input: u32 = 41,
};

const META_BYTES = mem.demand.partitionBytes(true, 3, &.{});
const WORK_BYTES = mem.demand.partitionBytes(false, 3, &.{
    mem.AllocationSpec.of(u64, 128),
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

const Token = struct {
    pub const effect_owned_payload = true;
    pub const effect_output_owner_witness = true;
    counts: *Counts,
    pub fn deinit(self: *@This()) void {
        self.counts.live -= 1;
    }
};
const Value = struct { token: Token, number: u32 };
const Choice = union(enum) { left: Value, right: u32 };

fn make(env: *const Env, number: u32) Value {
    env.counts.live += 1;
    env.counts.created += 1;
    return .{ .token = .{ .counts = env.counts }, .number = number };
}

const Branches = struct {
    fn first(_: anytype) fx.Effect(Value, E, Env) {
        return fx.Effect(Value, E, Env).fromOutcome(struct {
            fn run(current: *const Env) fx.Exit(Value, E) {
                return .{ .success = make(current, current.input) };
            }
        }.run);
    }
    fn branchValue(ctx: anytype) fx.Effect(Value, E, Env) {
        std.debug.assert(ctx.previous.number == ctx.env.input and ctx.env.counts.live == 1);
        if (ctx.env.choose) {
            ctx.env.counts.yes += 1;
            return fx.Effect(Value, E, Env).fromOwnedSuccess(ctx.env, make(ctx.env, ctx.previous.number + 1));
        }
        ctx.env.counts.no += 1;
        return fx.Effect(Value, E, Env).fromOwnedSuccess(ctx.env, make(ctx.env, ctx.previous.number + 2));
    }
    fn branchTagged(ctx: anytype) fx.Effect(Choice, E, Env) {
        std.debug.assert(ctx.previous.number == ctx.env.input and ctx.env.counts.live == 1);
        if (ctx.env.choose) {
            ctx.env.counts.yes += 1;
            return fx.Effect(Choice, E, Env).fromOwnedSuccess(ctx.env, .{ .left = make(ctx.env, ctx.previous.number + 3) });
        }
        ctx.env.counts.no += 1;
        return fx.Effect(Choice, E, Env).fromOwnedSuccess(ctx.env, .{ .right = ctx.previous.number + 4 });
    }
    const OwningProgram = p.compile(void, E, Env, .{
        p.effect("previous", .{ .run = first }),
        p.effect("answer", .{ .run = branchValue }),
    });
    const TaggedProgram = p.compile(void, E, Env, .{
        p.effect("previous", .{ .run = first }),
        p.effect("answer", .{ .run = branchTagged }),
    });
};

test "PROG-02 CAP-08 selected owning branches and explicit tagged joins transfer one result and release prior slots" {
    var backing: mem.StaticBacking(3, memory_plan) = .{};
    var prep = try mem.PreparingMemory.prepareBorrowed(3, memory_plan, backing.slice());
    var prep_io = try PrepIo.prepare(&prep, .{});
    var io_topo = prep_io.seal();
    defer io_topo.deinit();
    var memory = prep.seal();
    defer memory.release();

    const input: void = {};
    inline for (.{ false, true }) |selected| {
        var counts: Counts = .{};
        const env: Env = .{ .memory = memory, .io = io_topo, .counts = &counts, .choose = selected };
        var result = Branches.OwningProgram.run(&env, &input);
        defer result.deinit();
        try std.testing.expectEqual(@as(u32, if (selected) 42 else 43), result.success.number);
        try std.testing.expectEqual(@as(usize, 1), counts.live);
        try std.testing.expectEqual(@as(usize, 2), counts.created);
        try std.testing.expectEqual(@as(usize, @intFromBool(selected)), counts.yes);
        try std.testing.expectEqual(@as(usize, @intFromBool(!selected)), counts.no);
    }
    inline for (.{ false, true }) |selected| {
        var counts: Counts = .{};
        const env: Env = .{ .memory = memory, .io = io_topo, .counts = &counts, .choose = selected };
        var result = Branches.TaggedProgram.run(&env, &input);
        defer result.deinit();
        if (selected) {
            try std.testing.expectEqual(@as(u32, 44), result.success.left.number);
        } else try std.testing.expectEqual(@as(u32, 45), result.success.right);
        try std.testing.expectEqual(@as(usize, @intFromBool(selected)), counts.live);
        try std.testing.expectEqual(@as(usize, @intFromBool(selected)), counts.yes);
        try std.testing.expectEqual(@as(usize, @intFromBool(!selected)), counts.no);
    }
}

const Lease = struct { allocator: std.mem.Allocator, counts: *Counts, id: u8 };
const Regions = struct {
    fn acquire(comptime id: u8) fx.Effect(*Lease, E, Env) {
        return fx.Effect(*Lease, E, Env).fromOutcome(struct {
            fn run(env: *const Env) fx.Exit(*Lease, E) {
                const alloc = env.memory.allocator(WORK) catch return .{ .die = fx.Defect.out_of_memory("work region unavailable") };
                const lease = alloc.create(Lease) catch return .{ .die = fx.Defect.out_of_memory("lease allocation failed") };
                std.debug.assert(!env.counts.active[id - 1]);
                if (id == 2) std.debug.assert(env.counts.active[0]);
                lease.* = .{ .allocator = alloc, .counts = env.counts, .id = id };
                env.counts.active[id - 1] = true;
                return .{ .success = lease };
            }
        }.run);
    }
    fn outer(_: anytype) fx.Effect(*Lease, E, Env) {
        return acquire(1);
    }
    fn inner(_: anytype) fx.Effect(*Lease, E, Env) {
        return acquire(2);
    }
    fn release(lease: *Lease) fx.Effect(void, E, Env) {
        return fx.Effect(void, E, Env).fromBorrowed(Lease, lease, struct {
            fn run(current: *const Lease, _: *const Env) fx.Exit(void, E) {
                const counts = current.counts;
                std.debug.assert(counts.active[current.id - 1]);
                if (current.id == 2) std.debug.assert(counts.active[0]);
                counts.active[current.id - 1] = false;
                counts.released[counts.releases] = current.id;
                counts.releases += 1;
                current.allocator.destroy(@constCast(current));
                return .{ .success = {} };
            }
        }.run);
    }
    fn value(ctx: anytype) u32 {
        if (ctx.env.choose) return 41;
        ctx.env.counts.later += 1;
        return 99;
    }
    const InnerProgram = p.compile(void, E, Env, .{
        p.resource("inner", .{ .acquire = inner, .release = release }),
        p.native("value", .{ .run = value }),
    });
    fn nested(_: anytype) fx.Effect(u32, E, Env) {
        const input: void = {};
        return InnerProgram.toEffect(&input);
    }
    fn after(ctx: anytype) fx.Effect(u32, E, Env) {
        std.debug.assert(ctx.outer.value.id == 1 and ctx.env.counts.active[0] and !ctx.env.counts.active[1]);
        std.debug.assert(ctx.env.counts.releases == 1 and ctx.env.counts.released[0] == 2);
        return fx.Effect(u32, E, Env).succeed(ctx.nested);
    }
    const OuterProgram = p.compile(void, E, Env, .{
        p.resource("outer", .{ .acquire = outer, .release = release }),
        p.effect("nested", .{ .run = nested }),
        p.effect("answer", .{ .run = after }),
    });
};

test "PROG-04 RES-01 inner program drains its lexical resource before outer work resumes and preserves the outer lease" {
    var backing: mem.StaticBacking(3, memory_plan) = .{};
    var prep = try mem.PreparingMemory.prepareBorrowed(3, memory_plan, backing.slice());
    var prep_io = try PrepIo.prepare(&prep, .{});
    var io_topo = prep_io.seal();
    defer io_topo.deinit();
    var memory = prep.seal();
    defer memory.release();

    const input: void = {};
    inline for (.{ false, true }) |selected| {
        var counts: Counts = .{};
        const env: Env = .{ .memory = memory, .io = io_topo, .counts = &counts, .choose = selected };
        var result = Regions.OuterProgram.run(&env, &input);
        defer result.deinit();
        try std.testing.expectEqual(@as(u32, if (selected) 41 else 99), result.success);
        try std.testing.expectEqualSlices(u8, &.{ 2, 1 }, &counts.released);
        try std.testing.expectEqual(@as(usize, 2), counts.releases);
        try std.testing.expectEqual(@as(usize, @intFromBool(!selected)), counts.later);
    }
    try std.testing.expectEqual(@as(usize, 0), (try memory.usage(WORK)).active_allocations);
}

const Gate = struct {
    io: std.Io,
    started: std.Io.Event = .unset,
    proceed: std.Io.Event = .unset,
    cancelled: std.atomic.Value(bool) = .init(false),
    joined: std.atomic.Value(bool) = .init(false),
    result: fx.Exit(void, E),

    fn wait(self: *Gate, tok: ?*const fx.Cancellation) fx.Exit(void, E) {
        self.started.set(self.io);
        self.proceed.waitUncancelable(self.io);
        self.joined.store(true, .release);
        if (tok) |t| if (t.isRequested()) {
            self.cancelled.store(true, .release);
            return .interrupted;
        };
        return self.result;
    }
};

const RunEnv = struct {
    memory: mem.Memory,
    io: IoTopo,
    work_region: mem.RegionId = WORK,
    cleanup_region: mem.RegionId = CLEANUP,
    counts: *Counts,
    input: u32,
    gate: *Gate,
};

const Waiting = struct {
    fn first(_: anytype) fx.Effect(Value, E, RunEnv) {
        return fx.Effect(Value, E, RunEnv).fromOutcome(struct {
            fn run(env: *const RunEnv) fx.Exit(Value, E) {
                env.counts.live += 1;
                env.counts.created += 1;
                return .{ .success = .{ .token = .{ .counts = env.counts }, .number = env.input } };
            }
        }.run);
    }
    fn wait(ctx: anytype) fx.Effect(u32, E, RunEnv) {
        var pending = fx.Effect(void, E, RunEnv).fromAsync(struct {
            fn start(current: *const RunEnv, tok: ?*const fx.Cancellation) fx.Exit(void, E) {
                return current.gate.wait(tok);
            }
        }.start);
        return pending.flatMapCapturedOwned(ctx.env, u32, ctx.previous.number, struct {
            fn afterWait(stored: *const u32, _: void, current: *const RunEnv) fx.Effect(u32, E, RunEnv) {
                std.debug.assert(stored.* == current.input and current.counts.live == 1);
                return fx.Effect(u32, E, RunEnv).succeed(stored.*);
            }
        }.afterWait);
    }
    const Program = p.compile(void, E, RunEnv, .{
        p.effect("previous", .{ .run = first }),
        p.effect("answer", .{ .run = wait }),
    });
};

test "PROG-05 PROG-08 LIFE-12 one compiled program isolates owning bindings across concurrent suspended runs" {
    var backing: mem.StaticBacking(3, memory_plan) = .{};
    var prep = try mem.PreparingMemory.prepareBorrowed(3, memory_plan, backing.slice());
    var prep_io = try PrepIo.prepare(&prep, .{});
    var io_topo = prep_io.seal();
    defer io_topo.deinit();
    var memory = prep.seal();
    defer memory.release();

    const io = io_topo.controlIo();
    var first_gate: Gate = .{ .io = io, .result = .{ .success = {} } };
    var second_gate: Gate = .{ .io = io, .result = .{ .success = {} } };
    var first_counts: Counts = .{};
    var second_counts: Counts = .{};
    const first_env: RunEnv = .{ .memory = memory, .io = io_topo, .counts = &first_counts, .input = 17, .gate = &first_gate };
    const second_env: RunEnv = .{ .memory = memory, .io = io_topo, .counts = &second_counts, .input = 29, .gate = &second_gate };
    const input: void = {};
    var first = fx.runAsync(CONTROL, &first_env, Waiting.Program.toEffect(&input));
    var first_active = true;
    defer if (first_active) first.deinit();
    first_gate.started.waitUncancelable(io);
    var second = fx.runAsync(CONTROL, &second_env, Waiting.Program.toEffect(&input));
    var second_active = true;
    defer if (second_active) second.deinit();
    second_gate.started.waitUncancelable(io);
    try std.testing.expectEqual(@as(usize, 1), first_counts.live);
    try std.testing.expectEqual(@as(usize, 1), second_counts.live);
    second_gate.proceed.set(io);
    var result = second.join();
    defer result.deinit();
    second.deinit();
    second_active = false;
    try std.testing.expectEqual(@as(u32, 29), result.success);
    try std.testing.expectEqual(@as(usize, 0), second_counts.live);
    try std.testing.expectEqual(@as(usize, 1), first_counts.live);
    try std.testing.expect(!first_gate.joined.load(.acquire));
    first.request();
    first_gate.proceed.set(io);
    first.deinit();
    first_active = false;
    try std.testing.expect(first_gate.joined.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), first_counts.live);
    try std.testing.expectEqual(@as(usize, 1), first_counts.created);
    try std.testing.expectEqual(@as(usize, 1), second_counts.created);
}

const CancelEnv = struct {
    memory: mem.Memory,
    io: IoTopo,
    work_region: mem.RegionId = WORK,
    cleanup_region: mem.RegionId = CLEANUP,
    cancellation: *fx.Cancellation,
    counts: *Counts,
};

const CancelSteps = struct {
    fn produce(ctx: anytype) fx.Effect(Value, E, CancelEnv) {
        ctx.env.counts.live += 1;
        ctx.env.counts.created += 1;
        ctx.env.cancellation.request();
        return fx.Effect(Value, E, CancelEnv).fromOwnedSuccess(ctx.env, .{ .token = .{ .counts = ctx.env.counts }, .number = 1 });
    }
    fn later(ctx: anytype) fx.Effect(u32, E, CancelEnv) {
        ctx.env.counts.later += 1;
        return fx.Effect(u32, E, CancelEnv).succeed(9);
    }
    fn acquire(ctx: anytype) fx.Effect(*Counts, E, CancelEnv) {
        return fx.Effect(*Counts, E, CancelEnv).succeed(ctx.env.counts);
    }
    fn release(counts: *Counts) fx.Effect(void, E, CancelEnv) {
        return fx.Effect(void, E, CancelEnv).fromBorrowed(Counts, counts, struct {
            fn close(current: *const Counts, _: *const CancelEnv) fx.Exit(void, E) {
                std.debug.assert(current.live == 0);
                @constCast(current).releases += 1;
                return .{ .success = {} };
            }
        }.close);
    }
    const Binding = p.compile(void, E, CancelEnv, .{
        p.effect("produced", .{ .run = produce }),
        p.effect("answer", .{ .run = later }),
    });
    const Scoped = p.compile(void, E, CancelEnv, .{
        p.resource("lease", .{ .acquire = acquire, .release = release }),
        p.effect("produced", .{ .run = produce }),
        p.effect("answer", .{ .run = later }),
    });
};

test "PROG-02 CAP-08 LIFE-01 cancellation discards owning succeed terminals before lexical release" {
    var backing: mem.StaticBacking(3, memory_plan) = .{};
    var prep = try mem.PreparingMemory.prepareBorrowed(3, memory_plan, backing.slice());
    var prep_io = try PrepIo.prepare(&prep, .{});
    var io_topo = prep_io.seal();
    defer io_topo.deinit();
    var memory = prep.seal();
    defer memory.release();

    const input: void = {};
    inline for (.{ CancelSteps.Binding, CancelSteps.Scoped }, 0..) |Program, index| {
        var counts: Counts = .{};
        var cancellation: fx.Cancellation = .{};
        const env: CancelEnv = .{ .memory = memory, .io = io_topo, .cancellation = &cancellation, .counts = &counts };
        var result = Program.run(&env, &input);
        defer result.deinit();
        try std.testing.expect(result == .interrupted);
        try std.testing.expectEqual(@as(usize, 0), counts.live);
        try std.testing.expectEqual(@as(usize, 1), counts.created);
        try std.testing.expectEqual(@as(usize, 0), counts.later);
        try std.testing.expectEqual(@as(usize, index), counts.releases);
    }
}
