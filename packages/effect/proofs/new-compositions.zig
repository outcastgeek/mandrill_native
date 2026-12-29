const std = @import("std");
const fx = @import("effect");
const mem = fx.memory;

const META: mem.RegionId = mem.RegionId.named("nc_meta");
const WORK: mem.RegionId = mem.RegionId.named("nc_work");
const CLEANUP: mem.RegionId = mem.RegionId.named("nc_cleanup");
const CONTROL_DOMAIN: fx.io.IoDomainId = fx.io.IoDomainId.named("nc_control");
const WORK_DOMAIN: fx.io.IoDomainId = fx.io.IoDomainId.named("nc_work");

const nc_io_plan = fx.io.comptimeIoPlan(2, .{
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
const PrepIo = fx.io.PreparingIo(2, nc_io_plan);
const IoTopo = fx.io.IoTopology(2, nc_io_plan);

const nc_meta_bytes = mem.demand.partitionBytes(true, 3, &.{});
const nc_work_bytes = mem.demand.partitionBytes(false, 3, &.{
    PrepIo.taskPoolAllocationSpec(WORK_DOMAIN),
    mem.AllocationSpec.slice(u8, 64 * 1024, @alignOf(u64)),
});
const nc_cleanup_bytes = mem.demand.partitionBytes(false, 3, &.{
    PrepIo.headerAllocationSpec(),
    PrepIo.taskPoolAllocationSpec(CONTROL_DOMAIN),
    mem.AllocationSpec.of(u64, 2048),
});
const nc_plan = mem.comptimePlan(3, .{
    .total = mem.Bytes.new(mem.demand.sumBytes(&.{ nc_meta_bytes, nc_work_bytes, nc_cleanup_bytes })),
    .policy = .bounded_allocation,
    .metadata_region = META,
    .partitions = .{
        .{ .id = META, .capacity = mem.Bytes.new(nc_meta_bytes) },
        .{ .id = WORK, .capacity = mem.Bytes.new(nc_work_bytes) },
        .{ .id = CLEANUP, .capacity = mem.Bytes.new(nc_cleanup_bytes) },
    },
});
var nc_backing: mem.StaticBacking(3, nc_plan) = .{};

const Env = struct {
    memory: mem.Memory,
    work_region: mem.RegionId,
    cleanup_region: mem.RegionId,
    io: IoTopo,
};

const ByteCodec = struct {
    pub fn encode(value: *const u8, env: *const Env) fx.Exit(fx.OwnedSlice(u8), fx.SchemaIssue.Issue) {
        const alloc = env.memory.allocator(env.work_region) catch
            return .{ .die = fx.Defect.out_of_memory("byte codec region unavailable") };
        const bytes = alloc.alloc(u8, @sizeOf(u8)) catch
            return .{ .die = fx.Defect.out_of_memory("byte codec allocation failed") };
        bytes[0] = value.*;
        return .{ .success = .{ .items = bytes, .allocator = alloc } };
    }

    pub fn decode(bytes: []const u8, _: *const Env) fx.Exit(u8, fx.SchemaIssue.Issue) {
        if (bytes.len != @sizeOf(u8))
            return .{ .fail = fx.SchemaIssue.Issue.pure(.decode, .invalid_value) };
        return .{ .success = bytes[0] };
    }
};

test "memory cluster records fenced chunks and releases owned pages" {
    var prep = try mem.PreparingMemory.prepareBorrowed(3, nc_plan, nc_backing.slice());
    var prep_io = try PrepIo.prepare(&prep, .{});
    var topo = prep_io.seal();
    defer topo.deinit();
    var memory = prep.seal();
    defer memory.release();
    const alloc = try memory.allocator(WORK);

    const R = struct {
        memory: mem.Memory,
        work_region: mem.RegionId,
        io: IoTopo,
        instant: fx.WallInstant,
    };
    const Clock = struct {
        fn now(env: *const R) fx.WallInstant {
            return env.instant;
        }
    };
    const env: R = .{ .memory = memory, .work_region = WORK, .io = topo, .instant = .{ .unix_nanoseconds = 0 } };
    var ownership = fx.MemoryClusterOwnership(R, Clock.now).init(alloc, topo.controlIo());
    defer ownership.deinit();
    var messages = fx.MemoryClusterMessageStore(R, Clock.now).init(alloc, topo.controlIo(), ownership.fence());
    defer messages.deinit();
    var entity_key = fx.PrimaryKey.encodeDirect(alloc, "entity", &.{.{ .text = "entity" }});
    defer entity_key.deinit();
    try std.testing.expect(entity_key == .success);
    var request_key = fx.PrimaryKey.encodeDirect(alloc, "request", &.{.{ .text = "request" }});
    defer request_key.deinit();
    try std.testing.expect(request_key == .success);
    const entity: fx.ClusterTypes.EntityAddress = .{ .group = "group", .entity_key = entity_key.success.items };
    const address: fx.ClusterTypes.Address = .{ .group = entity.group, .entity_key = entity.entity_key, .request_key = request_key.success.items };
    const until: fx.Deadline = .{ .at = .{ .unix_nanoseconds = 100 } };

    const owner = ownership.capability();
    var acquire_effect = owner.vtable.acquire(owner.userdata, &env, entity, "worker", .{ .until = until });
    defer acquire_effect.deinit();
    var acquired = fx.run(&env, acquire_effect);
    defer acquired.deinit();
    try std.testing.expect(acquired == .success and acquired.success == .acquired);

    const store = messages.capability();
    var accept_effect = store.vtable.accept(store.userdata, &env, .{
        .address = address,
        .definition_version = 1,
        .encoded_request = "request-body",
        .retention_until = until,
    });
    defer accept_effect.deinit();
    var accepted = fx.run(&env, accept_effect);
    defer accepted.deinit();
    try std.testing.expect(accepted == .success and accepted.success == .accepted);

    const lease = acquired.success.acquired.token();
    var claim_effect = store.vtable.claim(store.userdata, &env, entity, .{ .owner_id = lease.owner_id, .generation = lease.generation }, .{
        .max_messages = 1,
        .lease_until = .{ .at = .{ .unix_nanoseconds = 50 } },
    });
    defer claim_effect.deinit();
    var claimed = fx.run(&env, claim_effect);
    defer claimed.deinit();
    try std.testing.expect(claimed == .success and claimed.success == .claimed);
    try std.testing.expectEqual(@as(usize, 1), claimed.success.claimed.items.len);
    const claim = claimed.success.claimed.items[0].token();

    var append_effect = store.vtable.append_chunk(store.userdata, &env, claim, 1, "first");
    defer append_effect.deinit();
    var appended = fx.run(&env, append_effect);
    defer appended.deinit();
    try std.testing.expect(appended == .success and appended.success == .recorded);
    var duplicate_effect = store.vtable.append_chunk(store.userdata, &env, claim, 1, "first");
    defer duplicate_effect.deinit();
    var duplicate = fx.run(&env, duplicate_effect);
    defer duplicate.deinit();
    try std.testing.expect(duplicate == .success and duplicate.success == .already_recorded);
    var read_effect = store.vtable.read_chunks(store.userdata, &env, address, 0, .{ .max_chunks = 1, .max_encoded_bytes = 16 });
    defer read_effect.deinit();
    var page = fx.run(&env, read_effect);
    defer page.deinit();
    try std.testing.expect(page == .success and page.success == .available);
    try std.testing.expectEqualStrings("first", page.success.available.chunks.items[0].encoded.items);
    var ack_effect = store.vtable.acknowledge_chunk(store.userdata, &env, address, 1);
    defer ack_effect.deinit();
    var acknowledged = fx.run(&env, ack_effect);
    defer acknowledged.deinit();
    try std.testing.expect(acknowledged == .success and acknowledged.success == .acknowledged);
}

test "schema binary and incremental NDJSON round trip with owned buffers" {
    var prep = try mem.PreparingMemory.prepareBorrowed(3, nc_plan, nc_backing.slice());
    var memory = prep.seal();
    defer memory.release();
    const alloc = try memory.allocator(WORK);

    const Case = union(enum) { ready: u8, pending: void };
    const Payload = struct { accepted: bool, count: u32, note: ?[]const u8, case: Case };
    const Codec = fx.TypedBinary.Codec(Payload, "proof.payload.v1");
    const limits: fx.TypedBinary.Limits = .{
        .frame = .{ .max_schema_name_bytes = 32, .max_payload_bytes = 256, .max_frame_bytes = 300 },
        .max_collection_items = 64,
        .max_depth = 8,
    };
    const input: Payload = .{ .accepted = true, .count = 7, .note = "hello", .case = .{ .ready = 9 } };
    var encoded = Codec.encode(alloc, &input, limits);
    defer encoded.deinit();
    try std.testing.expect(encoded == .success);
    var decoded = Codec.decode(alloc, encoded.success.items, limits);
    defer decoded.deinit();
    try std.testing.expect(decoded == .success);
    try std.testing.expect(decoded.success.value.accepted);
    try std.testing.expectEqual(input.count, decoded.success.value.count);
    try std.testing.expectEqualStrings(input.note.?, decoded.success.value.note.?);
    try std.testing.expect(decoded.success.value.case == .ready);
    try std.testing.expectEqual(input.case.ready, decoded.success.value.case.ready);

    const line_limits: fx.Ndjson.Limits = .{ .max_record_bytes = 64, .max_buffered_bytes = 128 };
    var line = fx.Ndjson.encodeOne(alloc, "{\"value\":7}", line_limits);
    defer line.deinit();
    try std.testing.expect(line == .success);
    const opened = fx.Ndjson.Decoder.init(alloc, line_limits);
    var decoder = switch (opened) {
        .success => |value| value,
        else => return error.DecoderCreationFailed,
    };
    defer decoder.deinit();
    const halfway = line.success.items.len / 2;
    try std.testing.expect(decoder.feed(line.success.items[0..halfway]) == .success);
    var pending = decoder.next();
    defer pending.deinit();
    try std.testing.expect(pending == .success and pending.success == .need_more);
    try std.testing.expect(decoder.feed(line.success.items[halfway..]) == .success);
    var record = decoder.next();
    defer record.deinit();
    try std.testing.expect(record == .success and record.success == .record);
    try std.testing.expectEqualStrings("{\"value\":7}", record.success.record.items);
}

test "hydration preserves encoded identity, version and revision without leaks" {
    var prep = try mem.PreparingMemory.prepareBorrowed(3, nc_plan, nc_backing.slice());
    var prep_io = try PrepIo.prepare(&prep, .{});
    var topo = prep_io.seal();
    defer topo.deinit();
    var memory = prep.seal();
    defer memory.release();
    const alloc = try memory.allocator(WORK);

    const env: Env = .{ .memory = memory, .work_region = WORK, .cleanup_region = CLEANUP, .io = topo };
    const created = fx.AtomRegistry(CONTROL_DOMAIN).create(&env, fx.ReactiveGraphLimits{
        .max_nodes = 8,
        .max_dependencies_per_node = 4,
    }, 8, 8);
    const registry = switch (created) {
        .success => |value| value,
        else => return error.RegistryCreationFailed,
    };
    defer registry.deinit();

    const encoded = fx.PrimaryKey.encodeDirect(alloc, "proof-atom", &.{.{ .text = "value" }});
    var key = switch (encoded) {
        .success => |value| value,
        else => return error.KeyEncodingFailed,
    };
    defer key.deinit();

    const State = fx.ReactiveHydration.State(u8, Env, CONTROL_DOMAIN, 1, ByteCodec);
    const initialized = State.init(&env, registry, key.items, 1, 8, 8, 1);
    var state = switch (initialized) {
        .success => |value| value,
        else => return error.HydrationCreationFailed,
    };
    defer state.deinit();

    const captured = state.snapshot(&env);
    var previous = switch (captured) {
        .success => |value| value,
        else => return error.SnapshotFailed,
    };
    defer previous.deinit();

    var updated = state.set(2);
    defer updated.deinit();
    try std.testing.expect(updated == .success);
    var stale = state.restore(&env, &previous);
    defer stale.deinit();
    try std.testing.expect(stale == .fail and stale.fail == .stale);
}

const ClusterEnv = struct {
    memory: mem.Memory,
    work_region: mem.RegionId,
    io: std.Io,
    store: *const fx.ClusterMessageStore(@This(), void, .@"volatile"),
    engine: *const fx.WorkflowEngine(@This(), void, .@"volatile"),
    signal: *const fx.WorkflowDurableDeferred(@This(), void, .@"volatile"),
    clock: *const fx.WorkflowDurableClock(@This(), void, .@"volatile"),
    claim: *const fx.ClusterClaimedMessage,
};
const ClusterSelectors = struct {
    fn store(env: *const ClusterEnv) *const fx.ClusterMessageStore(ClusterEnv, void, .@"volatile") {
        return env.store;
    }
    fn engine(env: *const ClusterEnv) *const fx.WorkflowEngine(ClusterEnv, void, .@"volatile") {
        return env.engine;
    }
    fn signal(env: *const ClusterEnv) *const fx.WorkflowDurableDeferred(ClusterEnv, void, .@"volatile") {
        return env.signal;
    }
    fn clock(env: *const ClusterEnv) *const fx.WorkflowDurableClock(ClusterEnv, void, .@"volatile") {
        return env.clock;
    }
    fn retention(_: *const ClusterEnv) fx.Deadline {
        return .never;
    }
    fn request(command: *const fx.ClusterWorkflowCommand) []const u8 {
        return command.execution().encoded;
    }
    fn claim(env: *const ClusterEnv) *const fx.ClusterClaimedMessage {
        return env.claim;
    }
};
const ClusterBridge = fx.ClusterWorkflowEngine(
    ClusterEnv,
    void,
    void,
    void,
    void,
    void,
    .@"volatile",
    .@"volatile",
    .@"volatile",
    .@"volatile",
    ClusterSelectors.store,
    ClusterSelectors.engine,
    ClusterSelectors.signal,
    ClusterSelectors.clock,
    ClusterSelectors.retention,
    "workflow-proof",
    1,
    ClusterSelectors.request,
    ClusterCodec,
);
const ClusterCodec = struct {
    pub fn encodeCommand(_: *const fx.ClusterWorkflowCommand, _: *const ClusterEnv) fx.Exit(fx.OwnedSlice(u8), void) {
        return .{ .die = fx.Defect.out_of_memory("command encode stub") };
    }
    pub fn decodeCommand(_: []const u8, _: *const ClusterEnv) fx.Exit(fx.ClusterWorkflowCommand, void) {
        return .{ .die = fx.Defect.out_of_memory("command decode stub") };
    }
    pub fn encodeOutcome(_: *const ClusterBridge.Recorded, _: *const ClusterEnv) fx.Exit(fx.OwnedSlice(u8), void) {
        return .{ .die = fx.Defect.out_of_memory("outcome encode stub") };
    }
    pub fn decodeOutcome(_: []const u8, _: *const ClusterEnv) fx.Exit(ClusterBridge.Recorded, void) {
        return .{ .die = fx.Defect.out_of_memory("outcome decode stub") };
    }
};

test "cluster workflow rejects a foreign claim before provider dispatch" {
    var prep = try mem.PreparingMemory.prepareBorrowed(3, nc_plan, nc_backing.slice());
    var prep_io = try PrepIo.prepare(&prep, .{});
    var topo = prep_io.seal();
    defer topo.deinit();
    var memory = prep.seal();
    defer memory.release();
    const alloc = try memory.allocator(WORK);

    const empty = struct {
        fn bytes(a: std.mem.Allocator, data: []const u8) !fx.OwnedSlice(u8) {
            return .{ .items = try a.dupe(u8, data), .allocator = a };
        }
    }.bytes;
    var claim: fx.ClusterClaimedMessage = .{
        .group = try empty(alloc, "foreign"),
        .entity_key = try empty(alloc, ""),
        .request_key = try empty(alloc, ""),
        .encoded_request = try empty(alloc, ""),
        .definition_version = 1,
        .owner_id = try empty(alloc, ""),
        .generation = 1,
        .delivery_attempt = 1,
    };
    defer claim.deinit();
    const env: ClusterEnv = .{
        .memory = memory,
        .work_region = WORK,
        .io = topo.controlIo(),
        .store = undefined,
        .engine = undefined,
        .signal = undefined,
        .clock = undefined,
        .claim = &claim,
    };
    const running = ClusterBridge.serveClaim(ClusterSelectors.claim);
    var result = fx.run(&env, running);
    defer result.deinit();
    try std.testing.expect(result == .fail and result.fail == .invalid_identity);
}

const StreamEnv = struct {
    memory: mem.Memory,
    work_region: mem.RegionId,
    io: IoTopo,
    state: *fx.ReactiveQueryState(u8, void, CONTROL_DOMAIN),
    emitted: *bool,
    request: u8,
};
const StreamClient = struct {
    pub const Request = u8;
    pub const Event = u8;
    pub const Failure = void;
    pub const Stream = fx.Stream(Event, Failure, StreamEnv);

    pub fn stream(comptime select_request: fn (*const StreamEnv) *const Request) Stream {
        _ = select_request;
        const Acquire = fx.Effect(void, Failure, StreamEnv);
        return Stream.fromManagedPull(Acquire.succeed({}), struct {
            fn pull(_: void) fx.Effect(fx.Chunk(Event), Failure, StreamEnv) {
                return fx.Effect(fx.Chunk(Event), Failure, StreamEnv).fromOutcome(struct {
                    fn next(env: *const StreamEnv) fx.Exit(fx.Chunk(Event), Failure) {
                        if (env.emitted.*) return .{ .success = .end };
                        env.emitted.* = true;
                        const alloc = env.memory.allocator(env.work_region) catch
                            return .{ .die = fx.Defect.out_of_memory("stream work region unavailable") };
                        const values = alloc.alloc(Event, 1) catch
                            return .{ .die = fx.Defect.out_of_memory("stream chunk allocation failed") };
                        values[0] = env.request;
                        return .{ .success = .{ .owned = .{ .items = values, .allocator = alloc } } };
                    }
                }.next);
            }
        }.pull, struct {
            fn release(_: void) fx.Effect(void, Failure, StreamEnv) {
                return fx.Effect(void, Failure, StreamEnv).succeed({});
            }
        }.release);
    }
};
const StreamSelectors = struct {
    fn request(env: *const StreamEnv) *const u8 {
        return &env.request;
    }
    fn state(env: *const StreamEnv) *fx.ReactiveQueryState(u8, void, CONTROL_DOMAIN) {
        return env.state;
    }
};

test "RPC stream events publish into query state without leaks" {
    var prep = try mem.PreparingMemory.prepareBorrowed(3, nc_plan, nc_backing.slice());
    var prep_io = try PrepIo.prepare(&prep, .{});
    var topo = prep_io.seal();
    defer topo.deinit();
    var memory = prep.seal();
    defer memory.release();
    const alloc = try memory.allocator(WORK);

    var emitted = false;
    var env: StreamEnv = .{ .memory = memory, .work_region = WORK, .io = topo, .state = undefined, .emitted = &emitted, .request = 7 };
    var source = switch (fx.InvalidationRegistry(CONTROL_DOMAIN).init(&env, 8, 8)) {
        .success => |value| value,
        else => return error.InvalidationCreationFailed,
    };
    defer source.deinit();
    var key = switch (fx.PrimaryKey.encodeDirect(alloc, "stream-proof", &.{.{ .text = "query" }})) {
        .success => |value| value,
        else => return error.KeyEncodingFailed,
    };
    defer key.deinit();
    var state = switch (fx.ReactiveQueryState(u8, void, CONTROL_DOMAIN).init(&env, &source, key.items, 8, 8, 8)) {
        .success => |value| value,
        else => return error.QueryCreationFailed,
    };
    defer state.deinit();
    env.state = &state;
    const program = fx.ReactiveRpc.streamIntoQuery(StreamClient, StreamEnv, StreamSelectors.request, StreamSelectors.state);
    var result = fx.run(&env, program);
    defer result.deinit();
    try std.testing.expect(result == .success and result.success == .completed);
    var observed = state.read();
    defer observed.deinit();
    try std.testing.expect(observed == .success and observed.success == .success);
    try std.testing.expectEqual(@as(u8, 7), observed.success.success);
}
