const std = @import("std");
const fx = @import("effect");
const mem = fx.memory;

const META: mem.RegionId = mem.RegionId.named("metadata");
const WORK: mem.RegionId = mem.RegionId.named("work");
const CLEANUP: mem.RegionId = mem.RegionId.named("cleanup");
const CONTROL: fx.io.IoDomainId = fx.io.IoDomainId.named("control");
const WORKER: fx.io.IoDomainId = fx.io.IoDomainId.named("worker");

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
            .id = WORKER,
            .kind = .threaded,
            .capabilities = .{ .threaded = true, .cpu_parallel = true, .blocking_safe = true },
            .region = WORK,
            .maximum_owned = 4,
        },
    },
});
const PrepIo = fx.io.PreparingIo(2, io_plan);
const IoTopo = fx.io.IoTopology(2, io_plan);

const META_BYTES = mem.demand.partitionBytes(true, 3, &.{});
const WORK_BYTES = mem.demand.partitionBytes(false, 3, &.{
    PrepIo.taskPoolAllocationSpec(WORKER),
    mem.AllocationSpec.slice(u8, 32768, 16),
});
const CLEANUP_BYTES = mem.demand.partitionBytes(false, 3, &.{
    PrepIo.headerAllocationSpec(),
    PrepIo.taskPoolAllocationSpec(CONTROL),
    mem.AllocationSpec.slice(u8, 8192, 16),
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

const Harness = struct {
    backing: mem.StaticBacking(3, memory_plan) = .{},
    io_topo: IoTopo = undefined,
    memory: mem.Memory = undefined,

    fn init(self: *Harness) !void {
        var prep = try mem.PreparingMemory.prepareBorrowed(3, memory_plan, self.backing.slice());
        var prep_io = try PrepIo.prepare(&prep, .{});
        self.io_topo = prep_io.seal();
        self.memory = prep.seal();
    }

    fn deinit(self: *Harness) void {
        self.io_topo.deinit();
        self.memory.release();
    }
};

const Counts = struct {
    acquired: usize = 0,
    projected: usize = 0,
    constructed: usize = 0,
    environment_closed: usize = 0,
    release_calls: usize = 0,
    service_closed: usize = 0,
};

const Root = struct {
    memory: mem.Memory,
    work_region: mem.RegionId = WORK,
    cleanup_region: mem.RegionId = CLEANUP,
    io: IoTopo,
    counts: *Counts,
};

const Service = struct {
    pub const effect_owned_payload = true;
    counts: *Counts,
    value: i64,
    pub fn deinit(self: *@This()) void {
        std.debug.assert(self.counts.environment_closed == self.counts.projected);
        self.counts.service_closed += 1;
    }
};

const DomainScope = fx.Scope(i64, CONTROL);
const HandlerEnv = struct {
    pub const effect_owned_payload = true;
    memory: mem.Memory,
    work_region: mem.RegionId = WORK,
    cleanup_region: mem.RegionId = CLEANUP,
    io: IoTopo,
    counts: *Counts,
    service: *const Service,
    request: i64,
    scope_slot: *?*DomainScope,
    pub fn deinit(self: *@This()) void {
        std.debug.assert(self.counts.service_closed == 0);
        self.counts.environment_closed += 1;
    }
};

const operation = fx.dsl.rpcStreamDefinition(.{
    .name = "managed.stream",
    .version = 1,
    .request = fx.JsonCodec.signed_integer,
    .chunk = fx.JsonCodec.signed_integer,
    .terminal = fx.JsonCodec.null_value,
    .failure = fx.JsonCodec.signed_integer,
});
const Event = @TypeOf(operation).Event;
const Stream = fx.Stream(Event, i64, HandlerEnv);

const EventIter = struct {
    events: [2]Event,
    index: usize = 0,
    pub fn next(self: *EventIter) ?Event {
        if (self.index == self.events.len) return null;
        const ev = self.events[self.index];
        self.index += 1;
        return ev;
    }
};
var shared_iter: EventIter = .{ .events = .{ .{ .chunk = 0 }, .{ .terminal = {} } } };

const Streaming = struct {
    fn construct(_: *const i64, env: *const HandlerEnv) Stream {
        env.counts.constructed += 1;
        shared_iter = .{ .events = .{ .{ .chunk = env.service.value + env.request }, .{ .terminal = {} } } };
        return Stream.fromIterable(EventIter, &shared_iter);
    }
};
const handler = operation.handledBy(HandlerEnv, Streaming.construct);

fn Wire(comptime T: type) type {
    return struct {
        fn decode(_: *const fx.OwnedSlice(u8)) fx.Effect(T, fx.SchemaIssue.Issue, HandlerEnv) {
            return fx.Effect(T, fx.SchemaIssue.Issue, HandlerEnv).die(fx.Defect.init(.explicit, "wire decoding is outside this session proof"));
        }
        fn encode(_: *const T) fx.Effect(fx.OwnedSlice(u8), fx.SchemaIssue.Issue, HandlerEnv) {
            return fx.Effect(fx.OwnedSlice(u8), fx.SchemaIssue.Issue, HandlerEnv).die(fx.Defect.init(.explicit, "wire encoding is outside this session proof"));
        }
        const value = fx.RpcWireCodec(T, HandlerEnv).init(decode, encode);
    };
}

const Server = fx.RpcStreamServer(handler, Wire(i64).value, Wire(i64).value, Wire(void).value, Wire(i64).value, u8, struct {
    fn select(_: *const HandlerEnv) *const fx.RpcSession(HandlerEnv, u8) {
        unreachable;
    }
}.select, struct {
    fn select(_: *const HandlerEnv) fx.RpcSessionPolicy {
        unreachable;
    }
}.select);

const ConfigurationOwner = struct {
    pub const effect_owned_payload = true;
    allocator: std.mem.Allocator,
    bytes: []u8,
    live: *usize,
    fn create(allocator: std.mem.Allocator, live: *usize) !@This() {
        const bytes = try allocator.dupe(u8, "managed session");
        live.* += 1;
        return .{ .allocator = allocator, .bytes = bytes, .live = live };
    }
    pub fn deinit(self: *@This()) void {
        self.allocator.free(self.bytes);
        self.live.* -= 1;
    }
};

const Body = fx.Effect(u32, Server.Failure, HandlerEnv);
const Callbacks = struct {
    fn acquire(_: anytype, _: *const Root) fx.Effect(Service, u8, Root) {
        return fx.Effect(Service, u8, Root).fromOutcome(struct {
            fn create(env: *const Root) fx.Exit(Service, u8) {
                env.counts.acquired += 1;
                return .{ .success = .{ .counts = env.counts, .value = 41 } };
            }
        }.create);
    }
    fn project(configuration: anytype, service: *const Service, env: *const Root) HandlerEnv {
        env.counts.projected += 1;
        return .{
            .memory = env.memory,
            .work_region = env.work_region,
            .cleanup_region = env.cleanup_region,
            .io = env.io,
            .counts = env.counts,
            .service = service,
            .request = configuration.request,
            .scope_slot = configuration.scope_slot,
        };
    }
    fn use(configuration: anytype, scope: *DomainScope, env: *const HandlerEnv) Body {
        std.debug.assert(std.mem.eql(u8, configuration.owner.bytes, "managed session"));
        configuration.scope_slot.* = scope;
        const stream = Streaming.construct(&env.request, env);
        var collected = fx.run(env, stream.runCollect(4));
        defer collected.deinit();
        return switch (collected) {
            .success => |slice| Body.succeed(@intCast(slice.items.len)),
            .fail => |err| Body.fromOwnedOutcome(env, .{ .fail = .{ .domain = err } }),
            .die => |d| Body.die(d),
            .interrupted => Body.interrupted(),
            .finalization_failed => Body.fromOwnedOutcome(env, .{ .fail = .{ .domain = 0 } }),
        };
    }
    fn release(configuration: anytype, service: *const Service, _: anytype, env: *const Root) fx.Effect(void, u8, Root) {
        std.debug.assert(std.mem.eql(u8, configuration.owner.bytes, "managed session"));
        std.debug.assert(service.counts.environment_closed == service.counts.projected);
        env.counts.release_calls += 1;
        return fx.Effect(void, u8, Root).succeed({});
    }
};

test "RPC-04 RPC-05 managed RPC session runs stream server under sealed memory and releases in strict LIFO order" {
    var h: Harness = .{};
    try h.init();
    defer h.deinit();

    var live: usize = 0;
    var counts: Counts = .{};
    var scope_slot: ?*DomainScope = null;
    const env: Root = .{ .memory = h.memory, .work_region = WORK, .cleanup_region = CLEANUP, .io = h.io_topo, .counts = &counts };
    const work_alloc = try h.memory.allocator(WORK);
    var description = fx.dsl.withRpcSession(&env, .{
        .definition = fx.dsl.declareMetadata(.{ .server = Server, .acquire = Callbacks.acquire, .project = Callbacks.project, .use = Callbacks.use, .release = Callbacks.release }),
        .inputs = .{ .owner = try ConfigurationOwner.create(work_alloc, &live), .request = @as(i64, 1), .scope_slot = &scope_slot },
    });
    comptime if (@TypeOf(description) != fx.Effect(u32, fx.RpcMiddlewareFailure(Server.Failure, u8), Root)) @compileError("session must be an exact Effect");
    try std.testing.expectEqual(@as(usize, 0), counts.acquired);
    var result = fx.run(&env, description);
    description.deinit();
    defer result.deinit();
    try std.testing.expectEqual(@as(u32, 2), result.success);
    try std.testing.expectEqual(@as(usize, 1), counts.constructed);
    try std.testing.expectEqual(@as(usize, 1), counts.environment_closed);
    try std.testing.expectEqual(@as(usize, 1), counts.release_calls);
    try std.testing.expectEqual(@as(usize, 1), counts.service_closed);
    try std.testing.expectEqual(@as(usize, 0), live);
}

test "RPC-04 RPC-05 LIFE-07 managed RPC session rolls back every allocation failure" {
    const Check = struct {
        fn run(allocator: std.mem.Allocator) !void {
            const backing = try allocator.alloc(u8, TOTAL_BYTES);
            defer allocator.free(backing);
            var prep = try mem.PreparingMemory.prepareBorrowed(3, memory_plan, backing);
            var prep_io = try PrepIo.prepare(&prep, .{});
            var io_topo = prep_io.seal();
            defer io_topo.deinit();
            var memory = prep.seal();
            defer memory.release();

            var live: usize = 0;
            defer std.debug.assert(live == 0);
            var counts: Counts = .{};
            var scope_slot: ?*DomainScope = null;
            const env: Root = .{ .memory = memory, .work_region = WORK, .cleanup_region = CLEANUP, .io = io_topo, .counts = &counts };
            const work_alloc = try memory.allocator(WORK);
            var description = fx.dsl.withRpcSession(&env, .{
                .definition = fx.dsl.declareMetadata(.{ .server = Server, .acquire = Callbacks.acquire, .project = Callbacks.project, .use = Callbacks.use, .release = Callbacks.release }),
                .inputs = .{ .owner = try ConfigurationOwner.create(work_alloc, &live), .request = @as(i64, 1), .scope_slot = &scope_slot },
            });
            defer description.deinit();
            var result = fx.run(&env, description);
            defer result.deinit();
            try std.testing.expectEqual(counts.projected, counts.environment_closed);
            try std.testing.expectEqual(counts.acquired, counts.release_calls);
            try std.testing.expectEqual(counts.acquired, counts.service_closed);
            if (result == .die and result.die.kind == .out_of_memory) return error.OutOfMemory;
            try std.testing.expectEqual(@as(u32, 2), result.success);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Check.run, .{});
}
