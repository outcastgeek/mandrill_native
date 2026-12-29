const std = @import("std");
const fx = @import("effect");
const mem = fx.memory;
const p = fx.dsl.program;

const E = enum { expected };
const META: mem.RegionId = mem.RegionId.named("meta");
const WORK: mem.RegionId = mem.RegionId.named("work");
const CLEANUP: mem.RegionId = mem.RegionId.named("cleanup");
const CONTROL: fx.io.IoDomainId = fx.io.IoDomainId.named("control");
const CPU: fx.io.IoDomainId = fx.io.IoDomainId.named("cpu");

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
            .id = CPU,
            .kind = .threaded,
            .capabilities = .{ .threaded = true, .cpu_parallel = true, .blocking_safe = true },
            .region = WORK,
            .maximum_owned = 4,
        },
    },
});
const PrepIo = fx.io.PreparingIo(2, io_plan);
const IoTopo = fx.io.IoTopology(2, io_plan);

const Gate = struct {
    io: std.Io,
    started: std.Io.Event = .unset,
    proceed: std.Io.Event = .unset,
    result: fx.Exit(void, E),

    fn wait(self: *Gate, tok: ?*const fx.Cancellation) fx.Exit(void, E) {
        self.started.set(self.io);
        self.proceed.waitUncancelable(self.io);
        if (tok) |t| if (t.isRequested()) return .interrupted;
        return self.result;
    }
};

const State = struct {
    alive: std.atomic.Value(bool) = .init(false),
    invalid: std.atomic.Value(bool) = .init(false),
    releases: std.atomic.Value(usize) = .init(0),
    sequence: [2]u8 = .{ 0, 0 },
    count: usize = 0,
};

const Env = struct {
    memory: mem.Memory,
    io: IoTopo,
    work_region: mem.RegionId = WORK,
    cleanup_region: mem.RegionId = CLEANUP,
    fail_body: bool = false,
    state: *State,
    gate: *Gate,
};

const Earlier = struct {
    pub const effect_owned_payload = true;
    allocator: std.mem.Allocator,
    bytes: []u8,
    state: *State,
    pub fn deinit(self: *@This()) void {
        self.state.sequence[self.state.count] = 2;
        self.state.count += 1;
        self.state.alive.store(false, .release);
        self.allocator.free(self.bytes);
    }
};
const Resource = struct { allocator: std.mem.Allocator, earlier: *const Earlier, state: *State };
const Unit = fx.Effect(void, E, Env);

const META_BYTES = mem.demand.partitionBytes(true, 3, &.{});
const WORK_BYTES = mem.demand.partitionBytes(false, 3, &.{
    PrepIo.taskPoolAllocationSpec(CPU),
    mem.AllocationSpec.of(u64, 64),
});
const CLEANUP_BYTES = mem.demand.partitionBytes(false, 3, &.{
    PrepIo.headerAllocationSpec(),
    PrepIo.taskPoolAllocationSpec(CONTROL),
    mem.AllocationSpec.of(u64, 32),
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

const Steps = struct {
    fn earlier(_: anytype) fx.Effect(Earlier, E, Env) {
        return fx.Effect(Earlier, E, Env).fromOutcome(struct {
            fn run(env: *const Env) fx.Exit(Earlier, E) {
                const alloc = env.memory.allocator(WORK) catch return .{ .die = fx.Defect.out_of_memory("work region unavailable") };
                const bytes = alloc.dupe(u8, "alive") catch return .{ .die = fx.Defect.out_of_memory("earlier bytes allocation failed") };
                env.state.alive.store(true, .release);
                return .{ .success = .{ .allocator = alloc, .bytes = bytes, .state = env.state } };
            }
        }.run);
    }
    fn acquire(ctx: anytype) fx.Effect(*Resource, E, Env) {
        return fx.Dsl(E, Env).outcomeBorrowed(&ctx.earlier, struct {
            fn run(value: *const Earlier, env: *const Env) fx.Exit(*Resource, E) {
                const alloc = env.memory.allocator(WORK) catch return .{ .die = fx.Defect.out_of_memory("work region unavailable") };
                const resource = alloc.create(Resource) catch return .{ .die = fx.Defect.out_of_memory("resource allocation failed") };
                resource.* = .{ .allocator = alloc, .earlier = value, .state = env.state };
                return .{ .success = resource };
            }
        }.run);
    }
    fn release(resource: *Resource) Unit {
        return Unit.deferBorrowed(Resource, resource, struct {
            fn build(value: *const Resource, env: *const Env) Unit {
                const Owner = struct {
                    pub const effect_owned_payload = true;
                    resource: *Resource,
                    state: *State,
                    pub fn deinit(self: *@This()) void {
                        if (!self.state.alive.load(.acquire)) {
                            self.state.invalid.store(true, .release);
                        } else if (!std.mem.eql(u8, self.resource.earlier.bytes, "alive")) {
                            self.state.invalid.store(true, .release);
                        }
                        self.state.sequence[self.state.count] = 1;
                        self.state.count += 1;
                        _ = self.state.releases.fetchAdd(1, .acq_rel);
                        self.resource.allocator.destroy(self.resource);
                    }
                    fn pending(_: *const @This(), _: *const Env) Unit {
                        return Unit.fromAsync(struct {
                            fn start(current: *const Env, tok: ?*const fx.Cancellation) fx.Exit(void, E) {
                                return current.gate.wait(tok);
                            }
                        }.start);
                    }
                };
                return fx.Dsl(E, Env).owned(env, Owner{ .resource = @constCast(value), .state = env.state }, Owner.pending);
            }
        }.build);
    }
    fn result(ctx: anytype) fx.Effect(u32, E, Env) {
        return if (ctx.env.fail_body) fx.Effect(u32, E, Env).fail(.expected) else fx.Effect(u32, E, Env).succeed(7);
    }
};

const Program = p.compile(void, E, Env, .{
    p.effect("earlier", .{ .run = Steps.earlier }),
    p.resource("resource", .{ .acquire = Steps.acquire, .release = Steps.release }),
    p.effect("result", .{ .run = Steps.result }),
});

const Mode = enum { success, body_failure, cancellation, release_failure };
fn exercise(mode: Mode) !void {
    var backing: mem.StaticBacking(3, memory_plan) = .{};
    var prep = try mem.PreparingMemory.prepareBorrowed(3, memory_plan, backing.slice());
    var prep_io = try PrepIo.prepare(&prep, .{});
    var io_topo = prep_io.seal();
    defer io_topo.deinit();
    var memory = prep.seal();
    defer memory.release();

    var state: State = .{};
    var gate: Gate = .{
        .io = io_topo.controlIo(),
        .result = if (mode == .release_failure) .{ .fail = .expected } else .{ .success = {} },
    };
    const env: Env = .{
        .memory = memory,
        .io = io_topo,
        .state = &state,
        .gate = &gate,
        .fail_body = mode == .body_failure,
    };
    const input: void = {};
    var pending = fx.runAsync(CONTROL, &env, Program.toEffect(&input));
    defer pending.deinit();
    gate.started.waitUncancelable(io_topo.controlIo());
    try std.testing.expect(state.alive.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), state.releases.load(.acquire));
    if (mode == .cancellation) pending.request();
    gate.proceed.set(io_topo.controlIo());
    var result = pending.join();
    defer result.deinit();
    switch (mode) {
        .success => try std.testing.expectEqual(@as(u32, 7), result.success),
        .body_failure => try std.testing.expect(result == .fail and result.fail == .expected),
        .cancellation => try std.testing.expect(result == .interrupted),
        .release_failure => try std.testing.expect(result == .finalization_failed),
    }
    try std.testing.expect(!state.invalid.load(.acquire));
    try std.testing.expect(!state.alive.load(.acquire));
    try std.testing.expectEqualSlices(u8, &.{ 1, 2 }, &state.sequence);
    try std.testing.expectEqual(@as(usize, 1), state.releases.load(.acquire));
}

test "PROG-01 PROG-04 PROG-05 RES-01 LIFE-01 suspended release retains earlier slots on success failure cancellation and cleanup failure" {
    inline for (std.meta.tags(Mode)) |mode| try exercise(mode);
}
