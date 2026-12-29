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

const Construction = struct {
    memory: mem.Memory,
    work_region: mem.RegionId = WORK,
};

const Counts = struct { constructed: usize = 0 };
const Env = struct {
    memory: mem.Memory,
    work_region: mem.RegionId = WORK,
    cleanup_region: mem.RegionId = CLEANUP,
    io: IoTopo,
    live: *usize,
    counts: *Counts,
    bytes_seen: *?[]const u8,
    context_seen: *?*const fx.RpcContext,
    value: *i64,
};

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

const Owned = struct {
    pub const effect_owned_payload = true;
    allocator: std.mem.Allocator,
    bytes: []u8,
    live: *usize,
    fn init(allocator: std.mem.Allocator, live: *usize) !@This() {
        const bytes = try allocator.dupe(u8, "captured streaming configuration");
        live.* += 1;
        return .{ .allocator = allocator, .bytes = bytes, .live = live };
    }
    pub fn deinit(self: *@This()) void {
        self.allocator.free(self.bytes);
        self.live.* -= 1;
    }
};

const operation = fx.dsl.rpcStreamDefinition(.{
    .name = "captured.stream",
    .version = 1,
    .request = fx.JsonCodec.signed_integer,
    .chunk = fx.JsonCodec.signed_integer,
    .terminal = fx.JsonCodec.null_value,
    .failure = fx.JsonCodec.signed_integer,
});
const Event = @TypeOf(operation).Event;
const Stream = fx.Stream(Event, i64, Env);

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

const Callback = struct {
    fn handle(configuration: anytype, context: *const fx.RpcContext, request: *const i64, env: *const Env) Stream {
        std.debug.assert(configuration.offset == 25);
        env.counts.constructed += 1;
        env.bytes_seen.* = configuration.owner.bytes;
        env.context_seen.* = context;
        env.value.* = request.* + configuration.offset;
        shared_iter = .{ .events = .{ .{ .chunk = env.value.* }, .{ .terminal = {} } } };
        return Stream.fromIterable(EventIter, &shared_iter);
    }
};

test "RPC-02 DECL-03 CAP-02 runtime captured streaming handler infers channels and retains noncloneable configuration" {
    var h: Harness = .{};
    try h.init();
    defer h.deinit();

    var live: usize = 0;
    var counts: Counts = .{};
    var bytes_seen: ?[]const u8 = null;
    var context_seen: ?*const fx.RpcContext = null;
    var value: i64 = 0;
    const creation: Construction = .{ .memory = h.memory, .work_region = WORK };
    const env: Env = .{ .memory = h.memory, .work_region = WORK, .cleanup_region = CLEANUP, .io = h.io_topo, .live = &live, .counts = &counts, .bytes_seen = &bytes_seen, .context_seen = &context_seen, .value = &value };
    const work_alloc = try h.memory.allocator(WORK);
    var description = fx.dsl.makeRpcHandler(&creation, .{
        .definition = fx.dsl.declareMetadata(.{ .operation = operation, .handler = Callback.handle }),
        .inputs = .{ .owner = try Owned.init(work_alloc, &live), .offset = @as(i64, 25) },
    });
    try std.testing.expectEqual(@as(usize, 0), counts.constructed);
    var made = fx.run(&creation, description);
    description.deinit();
    const Handler = @TypeOf(made).Success;
    comptime if (@TypeOf(description) != fx.Effect(Handler, i64, Construction)) @compileError("stream handler construction must be an exact Effect with independent construction environment");
    var scope = fx.Scope(i64, CONTROL).init(work_alloc, h.io_topo.controlIo());
    const request: i64 = 17;
    var context = fx.RpcContext.empty;
    context.correlation = 43;
    var opening = made.success.openWith(&scope, context, &request);
    comptime if (@TypeOf(opening) != fx.Effect(fx.StreamReader(Event, i64, Env), i64, Env)) @compileError("captured stream opening must return the existing reader Effect");
    made.deinit();
    var opened = fx.run(&env, opening);
    opening.deinit();
    try std.testing.expectEqual(@as(usize, 1), live);
    var chunk = fx.run(&env, opened.success.pull());
    try std.testing.expectEqual(@as(i64, 42), chunk.success.inline_one.chunk);
    chunk.deinit();
    opened.deinit();
    var closed = fx.run(&env, fx.Dsl(i64, Env).closeScope(&scope));
    closed.deinit();
    scope.deinit();
    try std.testing.expectEqual(@as(usize, 0), live);
}

test "RPC-02 LIFE-07 captured streaming construction releases initialized storage at every allocation failure" {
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
            var bytes_seen: ?[]const u8 = null;
            var context_seen: ?*const fx.RpcContext = null;
            var value: i64 = 0;
            const creation: Construction = .{ .memory = memory, .work_region = WORK };
            const env: Env = .{ .memory = memory, .work_region = WORK, .cleanup_region = CLEANUP, .io = io_topo, .live = &live, .counts = &counts, .bytes_seen = &bytes_seen, .context_seen = &context_seen, .value = &value };
            const work_alloc = try memory.allocator(WORK);
            var described = fx.dsl.makeRpcHandler(&creation, .{
                .definition = fx.dsl.declareMetadata(.{ .operation = operation, .handler = Callback.handle }),
                .inputs = .{ .owner = try Owned.init(work_alloc, &live), .offset = @as(i64, 25) },
            });
            defer described.deinit();
            var made = fx.run(&creation, described);
            defer made.deinit();
            if (made == .die and made.die.kind == .out_of_memory) return error.OutOfMemory;
            var scope = fx.Scope(i64, CONTROL).init(work_alloc, io_topo.controlIo());
            const request: i64 = 17;
            var context = fx.RpcContext.empty;
            context.correlation = 43;
            var opening = made.success.openWith(&scope, context, &request);
            defer opening.deinit();
            var opened = fx.run(&env, opening);
            defer opened.deinit();
            var closed = fx.run(&env, fx.Dsl(i64, Env).closeScope(&scope));
            closed.deinit();
            scope.deinit();
            if (opened == .die and opened.die.kind == .out_of_memory) return error.OutOfMemory;
            try std.testing.expect(opened == .success);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Check.run, .{});
}

test "RPC-02 CAP-04 unused captured stream opening and rejected closed scope run no handler and discard captures" {
    inline for (.{ false, true }) |execute| {
        var h: Harness = .{};
        try h.init();
        defer h.deinit();

        var live: usize = 0;
        var counts: Counts = .{};
        var bytes_seen: ?[]const u8 = null;
        var context_seen: ?*const fx.RpcContext = null;
        var value: i64 = 0;
        const creation: Construction = .{ .memory = h.memory, .work_region = WORK };
        const env: Env = .{ .memory = h.memory, .work_region = WORK, .cleanup_region = CLEANUP, .io = h.io_topo, .live = &live, .counts = &counts, .bytes_seen = &bytes_seen, .context_seen = &context_seen, .value = &value };
        const work_alloc = try h.memory.allocator(WORK);
        var described = fx.dsl.makeRpcHandler(&creation, .{
            .definition = fx.dsl.declareMetadata(.{ .operation = operation, .handler = Callback.handle }),
            .inputs = .{ .owner = try Owned.init(work_alloc, &live), .offset = @as(i64, 25) },
        });
        var made = fx.run(&creation, described);
        described.deinit();
        var scope = fx.Scope(i64, CONTROL).init(work_alloc, h.io_topo.controlIo());
        var closed = fx.run(&env, fx.Dsl(i64, Env).closeScope(&scope));
        closed.deinit();
        const request: i64 = 17;
        var opening = made.success.open(&scope, &request);
        made.deinit();
        if (execute) {
            var rejected = fx.run(&env, opening);
            defer rejected.deinit();
            try std.testing.expect(rejected == .die);
        }
        opening.deinit();
        scope.deinit();
        try std.testing.expectEqual(@as(usize, 0), counts.constructed);
        try std.testing.expectEqual(@as(usize, 0), live);
    }
}
