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
    mem.AllocationSpec.slice(u8, 65536, 16),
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

const Bytes = fx.OwnedSlice(u8);
const Issue = fx.SchemaIssue.Issue;
const Mode = enum { normal, provider_failure, serialization_failure, domain_failure, encoded_request, encoded_invalid_version, receive_failure };

const Counts = struct {
    session_live: usize = 0,
    registry_live: usize = 0,
    projected: usize = 0,
    environment_closed: usize = 0,
    released: usize = 0,
    service_closed: usize = 0,
    sent: usize = 0,
    chunk_seen: bool = false,
    terminal_seen: bool = false,
    request_decoded: usize = 0,
    metadata_seen: bool = false,
};

const policy: fx.RpcSessionPolicy = .{
    .max_inflight = 1,
    .max_pending_frames = 2,
    .frame_limits = .{ .max_frame_bytes = 1024, .max_buffered_bytes = 2048 },
    .envelope_limits = .{ .max_envelope_bytes = 1024, .max_operation_bytes = 64, .max_payload_bytes = 512, .max_metadata_entries = 4, .max_metadata_bytes = 128 },
};

const operation = fx.dsl.rpcStreamDefinition(.{
    .name = "owned.serving",
    .version = 7,
    .request = fx.JsonCodec.signed_integer,
    .chunk = fx.JsonCodec.borrowed_string,
    .terminal = fx.JsonCodec.borrowed_string,
    .failure = fx.JsonCodec.borrowed_string,
});
const Event = @TypeOf(operation).Event;

fn allocBytes(memory: mem.Memory, value: []const u8) fx.Exit(Bytes, Issue) {
    const alloc = memory.allocator(WORK) catch return .{ .die = fx.Defect.out_of_memory("missing work region") };
    const items = alloc.dupe(u8, value) catch return .{ .die = fx.Defect.out_of_memory("serving bytes allocation failed") };
    return .{ .success = .{ .items = items, .allocator = alloc } };
}

test "RPC-06 encoded envelope round-trips over sealed regional memory and rejects unknown wire kind" {
    var h: Harness = .{};
    try h.init();
    defer h.deinit();

    const work_alloc = try h.memory.allocator(WORK);
    var encoded = fx.RpcEnvelope.encode(work_alloc, .{
        .version = 7,
        .kind = .request,
        .correlation = 43,
        .operation = operation.name,
        .metadata = &.{.{ .key = "tenant", .value = "lifecycle" }},
        .payload = "17",
    }, policy.envelope_limits);
    defer encoded.deinit();
    try std.testing.expect(encoded == .success);

    const framer_res = fx.RpcFramer.init(work_alloc, policy.frame_limits);
    try std.testing.expect(framer_res == .success);
    var framer = framer_res.success;
    defer framer.deinit();

    var framed = framer.encode(encoded.success.items);
    defer framed.deinit();
    try std.testing.expect(framed == .success);

    const decoder_res = fx.RpcFramer.init(work_alloc, policy.frame_limits);
    try std.testing.expect(decoder_res == .success);
    var decoder = decoder_res.success;
    defer decoder.deinit();

    var fed = decoder.feed(framed.success.items);
    defer fed.deinit();
    try std.testing.expect(fed == .success);

    var decoded_frame = decoder.next();
    defer decoded_frame.deinit();
    try std.testing.expect(decoded_frame == .success and decoded_frame.success == .frame);

    var decoded = fx.RpcEnvelope.decode(work_alloc, decoded_frame.success.frame.items, policy.envelope_limits);
    defer decoded.deinit();
    try std.testing.expect(decoded == .success);
    try std.testing.expectEqual(@as(u128, 43), decoded.success.correlation);
    try std.testing.expectEqual(@as(u32, 7), decoded.success.version);
    try std.testing.expectEqualStrings(operation.name, decoded.success.operation.items);
    try std.testing.expectEqualStrings("17", decoded.success.payload.items);

    encoded.success.items[@sizeOf(fx.RpcEnvelope.Version)] = std.math.maxInt(u8);
    var bad = fx.RpcEnvelope.decode(work_alloc, encoded.success.items, policy.envelope_limits);
    defer bad.deinit();
    try std.testing.expect(bad == .fail and bad.fail == .malformed_envelope);
}

test "RPC-02 RPC-04 serving framing and payload allocation stay within bounded memory partitions" {
    var h: Harness = .{};
    try h.init();
    defer h.deinit();

    const Env = struct {
        memory: mem.Memory,
        work_region: mem.RegionId = WORK,
        cleanup_region: mem.RegionId = CLEANUP,
        io: IoTopo,
        counts: *Counts,
        mode: Mode,
    };

    var counts: Counts = .{};
    const env: Env = .{
        .memory = h.memory,
        .work_region = WORK,
        .cleanup_region = CLEANUP,
        .io = h.io_topo,
        .counts = &counts,
        .mode = .normal,
    };

    const StreamErr = enum { domain_failure };
    const Stream = fx.Stream(Event, StreamErr, Env);
    const StreamState = @typeInfo(@typeInfo(fx.StreamReader(Event, StreamErr, Env).PullFn).pointer.child).@"fn".param_types[2].?;
    const source = Stream.fromPull(struct {
        fn pull(current: *const Env, _: StreamState) fx.Exit(fx.Chunk(Event), StreamErr) {
            if (current.mode == .domain_failure) return .{ .fail = .domain_failure };
            if (!current.counts.chunk_seen) {
                current.counts.chunk_seen = true;
                return .{ .success = .{ .inline_one = .{ .chunk = "owned chunk:42" } } };
            }
            if (!current.counts.terminal_seen) {
                current.counts.terminal_seen = true;
                return .{ .success = .{ .inline_one = .{ .terminal = "owned terminal" } } };
            }
            return .{ .success = .end };
        }
    }.pull);

    var collected = fx.run(&env, source.runCollect(4));
    defer collected.deinit();
    try std.testing.expect(collected == .success);
    try std.testing.expectEqual(@as(usize, 2), collected.success.items.len);
    try std.testing.expectEqualStrings("owned chunk:42", collected.success.items[0].chunk);
    try std.testing.expectEqualStrings("owned terminal", collected.success.items[1].terminal);

    var bytes_out = allocBytes(h.memory, "payload");
    defer bytes_out.deinit();
    try std.testing.expect(bytes_out == .success);
    try std.testing.expectEqualStrings("payload", bytes_out.success.items);
}

test "RPC-04 RPC-05 serving allocation failures unwind cleanly inside bounded backing" {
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

            const work_alloc = try memory.allocator(WORK);
            var encoded = fx.RpcEnvelope.encode(work_alloc, .{
                .version = 7,
                .kind = .request,
                .correlation = 43,
                .operation = operation.name,
                .metadata = &.{},
                .payload = "17",
            }, policy.envelope_limits);
            defer encoded.deinit();
            if (encoded == .die and encoded.die.kind == .out_of_memory) return error.OutOfMemory;
            try std.testing.expect(encoded == .success);

            var decoded = fx.RpcEnvelope.decode(work_alloc, encoded.success.items, policy.envelope_limits);
            defer decoded.deinit();
            if (decoded == .die and decoded.die.kind == .out_of_memory) return error.OutOfMemory;
            try std.testing.expect(decoded == .success);
            try std.testing.expectEqualStrings("17", decoded.success.payload.items);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Check.run, .{});
}
