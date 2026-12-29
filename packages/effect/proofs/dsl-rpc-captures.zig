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

const Gate = struct {
    started: std.Io.Event = .unset,
    proceed: std.Io.Event = .unset,
    outcome: fx.Exit([]const u8, []const u8),
};

const Env = struct {
    memory: mem.Memory,
    work_region: mem.RegionId = WORK,
    cleanup_region: mem.RegionId = CLEANUP,
    io: IoTopo,
    gate: ?*Gate = null,
    calls: *usize,
};
const Body = fx.Effect([]const u8, []const u8, Env);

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

    fn construction(self: *const Harness) Construction {
        return .{ .memory = self.memory, .work_region = WORK };
    }

    fn env(self: *const Harness, calls: *usize, gate: ?*Gate) Env {
        return .{
            .memory = self.memory,
            .work_region = WORK,
            .cleanup_region = CLEANUP,
            .io = self.io_topo,
            .gate = gate,
            .calls = calls,
        };
    }
};

const Owned = struct {
    pub const effect_owned_payload = true;
    allocator: std.mem.Allocator,
    bytes: []u8,
    live: *std.atomic.Value(usize),
    fn init(allocator: std.mem.Allocator, live: *std.atomic.Value(usize)) !@This() {
        const bytes = try allocator.dupe(u8, "runtime RPC configuration");
        _ = live.fetchAdd(1, .acq_rel);
        return .{ .allocator = allocator, .bytes = bytes, .live = live };
    }
    pub fn deinit(self: *@This()) void {
        self.allocator.free(self.bytes);
        _ = self.live.fetchSub(1, .acq_rel);
    }
};

const operation = fx.dsl.rpcUnaryDefinition(.{ .name = "captured.rpc", .version = 1, .request = fx.JsonCodec.signed_integer, .success = fx.JsonCodec.borrowed_string, .failure = fx.JsonCodec.borrowed_string });

const Callbacks = struct {
    fn handle(configuration: anytype, input: anytype, env: *const Env) Body {
        env.calls.* += 1;
        std.debug.assert(configuration.threshold == 37);
        const bytes = configuration.owned.bytes;
        if (env.gate) |gate| {
            switch (gate.outcome) {
                .success => gate.outcome.success = bytes,
                .fail => gate.outcome.fail = bytes,
                .finalization_failed => {
                    gate.outcome.finalization_failed.primary.failed = bytes;
                    gate.outcome.finalization_failed.first.release_failure = bytes;
                },
                else => {},
            }
            return Body.fromAsync(struct {
                fn start(current: *const Env, token: ?*const fx.Cancellation) fx.Exit([]const u8, []const u8) {
                    const io = current.io.controlIo();
                    const g = current.gate.?;
                    g.started.set(io);
                    g.proceed.waitUncancelable(io);
                    if (token) |t| if (t.isRequested()) return .interrupted;
                    return g.outcome;
                }
            }.start);
        }
        return if (input.* == 0) Body.fail(bytes) else Body.succeed(bytes);
    }
    fn contextual(configuration: anytype, context: *const fx.RpcContext, input: anytype, env: *const Env) Body {
        configuration.context_seen.?.* = context;
        return handle(configuration, input, env);
    }
};

fn make(construction: *const Construction, configuration: anytype, comptime callback: anytype) @TypeOf(fx.dsl.makeRpcHandler(construction, .{ .definition = fx.dsl.declareMetadata(.{ .operation = operation, .handler = callback }), .inputs = configuration })) {
    return fx.dsl.makeRpcHandler(construction, .{ .definition = fx.dsl.declareMetadata(.{ .operation = operation, .handler = callback }), .inputs = configuration });
}

test "RPC-01 DECL-03 CAP-02 CAP-04 generated unary handler captures noncloneable anonymous configuration and returned outcomes outlive all descriptions" {
    var h: Harness = .{};
    try h.init();
    defer h.deinit();

    var live: std.atomic.Value(usize) = .init(0);
    var calls: usize = 0;
    const construction = h.construction();
    const env = h.env(&calls, null);
    const work_alloc = try h.memory.allocator(WORK);
    var described = make(&construction, .{ .owned = try Owned.init(work_alloc, &live), .threshold = @as(usize, 37), .context_seen = @as(?**const fx.RpcContext, null) }, Callbacks.handle);
    try std.testing.expectEqual(@as(usize, 0), calls);
    var made = fx.run(&construction, described);
    const H = @TypeOf(made).Success;
    comptime {
        if (@TypeOf(described) != fx.Effect(H, H.Error, Construction)) @compileError("captured handler creation must remain exact Effect");
        if (H.Environment != Env) @compileError("handler R must be independent of construction services");
    }
    const input: i64 = 11;
    var invocation = made.success.invoke(&input);
    comptime if (@TypeOf(invocation) != fx.Effect(H.Success, H.Error, Env)) @compileError("captured invocation must compose as exact Effect");
    var result = fx.run(&env, invocation);
    invocation.deinit();
    const bad: i64 = 0;
    var failure = made.success.invoke(&bad);
    var failed = fx.run(&env, failure);
    failure.deinit();
    made.deinit();
    described.deinit();
    try std.testing.expectEqualStrings("runtime RPC configuration", result.success.value);
    result.deinit();
    try std.testing.expectEqualStrings("runtime RPC configuration", failed.fail.value);
    failed.deinit();
    try std.testing.expectEqual(@as(usize, 0), live.load(.acquire));
    try std.testing.expectEqual(@as(usize, 2), calls);
}

test "RPC-01 LIFE-11 LIFE-12 captured unary invocation retains configuration across every pending outcome and cancellation" {
    inline for (.{ .success, .fail, .die, .interrupted, .finalization_failed, .cancel }) |mode| {
        var h: Harness = .{};
        try h.init();
        defer h.deinit();

        const ctrl_io = h.io_topo.controlIo();
        var live: std.atomic.Value(usize) = .init(0);
        var calls: usize = 0;
        var gate: Gate = .{ .outcome = switch (mode) {
            .success, .cancel => .{ .success = "" },
            .fail => .{ .fail = "" },
            .die => .{ .die = fx.Defect.init(.explicit, "RPC handler defect") },
            .interrupted => .interrupted,
            .finalization_failed => .{ .finalization_failed = .{ .primary = .{ .failed = "" }, .first = .{ .release_failure = "" } } },
            else => unreachable,
        } };
        const construction = h.construction();
        const env = h.env(&calls, &gate);
        const work_alloc = try h.memory.allocator(WORK);
        var described = make(&construction, .{ .owned = try Owned.init(work_alloc, &live), .threshold = @as(usize, 37), .context_seen = @as(?**const fx.RpcContext, null) }, Callbacks.handle);
        var made = fx.run(&construction, described);
        described.deinit();
        const input: i64 = 11;
        var invocation = made.success.invoke(&input);
        var pending = fx.runAsync(WORKER, &env, invocation);
        invocation.deinit();
        made.deinit();
        gate.started.waitUncancelable(ctrl_io);
        try std.testing.expectEqual(@as(usize, 1), live.load(.acquire));
        if (mode == .cancel) pending.request();
        gate.proceed.set(ctrl_io);
        var result = pending.join();
        pending.deinit();
        switch (mode) {
            .success => try std.testing.expectEqualStrings("runtime RPC configuration", result.success.value),
            .fail => try std.testing.expectEqualStrings("runtime RPC configuration", result.fail.value),
            .finalization_failed => {
                try std.testing.expectEqualStrings("runtime RPC configuration", result.finalization_failed.primary.failed.value);
                try std.testing.expectEqualStrings("runtime RPC configuration", result.finalization_failed.first.release_failure.value);
            },
            .die => try std.testing.expect(result == .die),
            .interrupted, .cancel => try std.testing.expect(result == .interrupted),
            else => unreachable,
        }
        result.deinit();
        try std.testing.expectEqual(@as(usize, 1), calls);
        try std.testing.expectEqual(@as(usize, 0), live.load(.acquire));
    }
}

test "RPC-01 LIFE-07 every captured handler construction invocation and failure allocation unwinds initialized owners" {
    const Check = struct {
        fn run(allocator: std.mem.Allocator, input: i64) !void {
            const backing = try allocator.alloc(u8, TOTAL_BYTES);
            defer allocator.free(backing);
            var prep = try mem.PreparingMemory.prepareBorrowed(3, memory_plan, backing);
            var prep_io = try PrepIo.prepare(&prep, .{});
            var io_topo = prep_io.seal();
            defer io_topo.deinit();
            var memory = prep.seal();
            defer memory.release();

            var live: std.atomic.Value(usize) = .init(0);
            defer std.debug.assert(live.load(.acquire) == 0);
            var calls: usize = 0;
            const construction: Construction = .{ .memory = memory, .work_region = WORK };
            const env: Env = .{ .memory = memory, .work_region = WORK, .cleanup_region = CLEANUP, .io = io_topo, .calls = &calls };
            const work_alloc = try memory.allocator(WORK);
            var described = make(&construction, .{ .owned = try Owned.init(work_alloc, &live), .threshold = @as(usize, 37), .context_seen = @as(?**const fx.RpcContext, null) }, Callbacks.handle);
            defer described.deinit();
            var made = fx.run(&construction, described);
            defer made.deinit();
            if (made == .die and made.die.kind == .out_of_memory) return error.OutOfMemory;
            var invocation = made.success.invoke(&input);
            defer invocation.deinit();
            var result = fx.run(&env, invocation);
            defer result.deinit();
            if (result == .die and result.die.kind == .out_of_memory) return error.OutOfMemory;
            if (input == 0) try std.testing.expectEqualStrings("runtime RPC configuration", result.fail.value) else try std.testing.expectEqualStrings("runtime RPC configuration", result.success.value);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Check.run, .{@as(i64, 11)});
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Check.run, .{@as(i64, 0)});
}

test "RPC-01 CAP-04 pending pointer context stays in generated storage after handler and description release" {
    var h: Harness = .{};
    try h.init();
    defer h.deinit();

    const ctrl_io = h.io_topo.controlIo();
    var live: std.atomic.Value(usize) = .init(0);
    var calls: usize = 0;
    var seen: *const fx.RpcContext = undefined;
    var gate: Gate = .{ .outcome = .{ .success = "" } };
    const construction = h.construction();
    const env = h.env(&calls, &gate);
    const work_alloc = try h.memory.allocator(WORK);
    var described = make(&construction, .{ .owned = try Owned.init(work_alloc, &live), .threshold = @as(usize, 37), .context_seen = @as(?**const fx.RpcContext, &seen) }, Callbacks.contextual);
    var made = fx.run(&construction, described);
    described.deinit();
    const input: i64 = 11;
    var invocation = made.success.invokeWith(.{ .correlation = 19, .metadata = &.{.{ .key = "trace", .value = "held context" }} }, &input);
    var pending = fx.runAsync(WORKER, &env, invocation);
    invocation.deinit();
    made.deinit();
    gate.started.waitUncancelable(ctrl_io);
    try std.testing.expectEqual(@as(u128, 19), seen.correlation.?);
    try std.testing.expectEqualStrings("held context", seen.metadata[0].value);
    gate.proceed.set(ctrl_io);
    var result = pending.join();
    pending.deinit();
    try std.testing.expectEqualStrings("runtime RPC configuration", result.success.value);
    result.deinit();
    try std.testing.expectEqual(@as(usize, 0), live.load(.acquire));
}

test "RPC-01 DECL-03 DECL-04 runtime registry consumes declaration records once and owns results after the complete scope ends" {
    var h: Harness = .{};
    try h.init();
    defer h.deinit();

    const Use = struct {
        fn run(registry: anytype, inputs: anytype, _: *const Env) @TypeOf(registry.invoke(operation, inputs.request)) {
            std.debug.assert(registry.resolve("captured.rpc", 1) == .ok);
            std.debug.assert(registry.resolve("unknown", 1) == .err);
            return registry.invoke(operation, inputs.request);
        }
    };
    var live: std.atomic.Value(usize) = .init(0);
    var calls: usize = 0;
    const env = h.env(&calls, null);
    const work_alloc = try h.memory.allocator(WORK);
    var described = fx.dsl.withRpcRegistry(&env, .{
        .definition = fx.dsl.declareMetadata(.{ .use = Use.run }),
        .inputs = .{ .bindings = .{.{
            .definition = fx.dsl.declareMetadata(.{ .operation = operation, .handler = Callbacks.handle }),
            .inputs = .{ .owned = try Owned.init(work_alloc, &live), .threshold = @as(usize, 37) },
        }}, .request = @as(i64, 11) },
    });
    try std.testing.expectEqual(@as(usize, 0), calls);
    var result = fx.run(&env, described);
    described.deinit();
    try std.testing.expectEqualStrings("runtime RPC configuration", result.success.value);
    try std.testing.expectEqual(@as(usize, 1), live.load(.acquire));
    result.deinit();
    try std.testing.expectEqual(@as(usize, 0), live.load(.acquire));
    try std.testing.expectEqual(@as(usize, 1), calls);
}

test "RPC-01 DECL-04 runtime registry admits retained handlers alongside original static bindings without changing protocol identity" {
    var h: Harness = .{};
    try h.init();
    defer h.deinit();

    const Legacy = struct {
        fn handle(_: *const i64, _: *const Env) Body {
            return Body.succeed("static RPC reply");
        }
    };
    const old = comptime fx.dsl.rpcUnary(.{ .name = "static.rpc", .version = 1, .request = fx.JsonCodec.signed_integer, .success = fx.JsonCodec.borrowed_string, .failure = fx.JsonCodec.borrowed_string, .handler = Legacy.handle });
    const Use = struct {
        fn run(registry: anytype, inputs: anytype, _: *const Env) @TypeOf(registry.invoke(operation, inputs.request)) {
            std.debug.assert(registry.resolve("static.rpc", 1).ok == 1);
            return registry.invoke(operation, inputs.request);
        }
        fn useStatic(registry: anytype, inputs: anytype, _: *const Env) @TypeOf(registry.invoke(old.operation, inputs.request)) {
            return registry.invoke(old.operation, inputs.request);
        }
    };
    var live: std.atomic.Value(usize) = .init(0);
    var calls: usize = 0;
    const construction = h.construction();
    const env = h.env(&calls, null);
    const work_alloc = try h.memory.allocator(WORK);
    var creation = make(&construction, .{ .owned = try Owned.init(work_alloc, &live), .threshold = @as(usize, 37) }, Callbacks.handle);
    var made = fx.run(&construction, creation);
    creation.deinit();
    var described = fx.dsl.withRpcRegistry(&env, .{
        .definition = fx.dsl.declareMetadata(.{ .use = Use.run }),
        .inputs = .{ .bindings = .{ made.success.retain(), fx.dsl.rpcStatic(old) }, .request = @as(i64, 11) },
    });
    made.deinit();
    var result = fx.run(&env, described);
    described.deinit();
    try std.testing.expectEqualStrings("runtime RPC configuration", result.success.value);
    result.deinit();
    try std.testing.expectEqual(@as(usize, 0), live.load(.acquire));
    var static_description = fx.dsl.withRpcRegistry(&env, .{
        .definition = fx.dsl.declareMetadata(.{ .use = Use.useStatic }),
        .inputs = .{ .bindings = .{ .{
            .definition = fx.dsl.declareMetadata(.{ .operation = operation, .handler = Callbacks.handle }),
            .inputs = .{ .owned = try Owned.init(work_alloc, &live), .threshold = @as(usize, 37) },
        }, fx.dsl.rpcStatic(old) }, .request = @as(i64, 11) },
    });
    var static_result = fx.run(&env, static_description);
    static_description.deinit();
    try std.testing.expectEqualStrings("static RPC reply", static_result.success.value);
    static_result.deinit();
    try std.testing.expectEqual(@as(usize, 0), live.load(.acquire));
}

test "RPC-01 LIFE-11 runtime registry value requests have stable owned addresses beyond callback scope and descriptor disposal" {
    var h: Harness = .{};
    try h.init();
    defer h.deinit();

    const Issue = fx.SchemaIssue.Issue;
    const Bytes = struct {
        fn decode(input: *const std.json.Value) fx.Result([4]u8, Issue) {
            if (input.* != .string or input.string.len != 4) return .{ .err = Issue.pure(.decode, .invalid_value) };
            var result: [4]u8 = undefined;
            @memcpy(&result, input.string);
            return .{ .ok = result };
        }
        fn encode(input: *const [4]u8) fx.Result(std.json.Value, Issue) {
            return .{ .ok = .{ .string = input[0..] } };
        }
    };
    const request_codec = comptime fx.dsl.codec(.{ .kind = .pure, .decode = Bytes.decode, .encode = Bytes.encode });
    const bytes_operation = comptime fx.dsl.rpcUnaryDefinition(.{ .name = "request.bytes", .version = 1, .request = request_codec, .success = fx.JsonCodec.borrowed_string, .failure = fx.JsonCodec.borrowed_string });
    const Callback = struct {
        fn handle(_: anytype, request: *const [4]u8, _: *const Env) Body {
            return Body.succeed(request[0..]);
        }
        fn use(registry: anytype, inputs: anytype, _: *const Env) @TypeOf(registry.invoke(bytes_operation, inputs.request)) {
            return registry.invoke(bytes_operation, inputs.request);
        }
    };
    var calls: usize = 0;
    const env = h.env(&calls, null);
    var described = fx.dsl.withRpcRegistry(&env, .{
        .definition = fx.dsl.declareMetadata(.{ .use = Callback.use }),
        .inputs = .{ .bindings = .{.{
            .definition = fx.dsl.declareMetadata(.{ .operation = bytes_operation, .handler = Callback.handle }),
            .inputs = .{},
        }}, .request = @as([4]u8, .{ 'k', 'e', 'p', 't' }) },
    });
    var result = fx.run(&env, described);
    described.deinit();
    try std.testing.expectEqualStrings("kept", result.success.value);
    var copy = try result.clone();
    try std.testing.expect(copy == .success);
    result.deinit();
    try std.testing.expectEqualStrings("kept", copy.success.value);
    copy.deinit();
}
