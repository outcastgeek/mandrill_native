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

const META_BYTES = mem.demand.partitionBytes(true, 3, &.{});
const WORK_BYTES = mem.demand.partitionBytes(false, 3, &.{
    mem.AllocationSpec.of(u64, 1024),
});
const CLEANUP_BYTES = mem.demand.partitionBytes(false, 3, &.{
    PrepIo.headerAllocationSpec(),
    PrepIo.taskPoolAllocationSpec(CONTROL),
    mem.AllocationSpec.of(u64, 256),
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

const Raw = struct { text: []const u8, number: i64 };
const Error = struct { message: []const u8 };

fn Gate(comptime A: type, comptime E: type) type {
    return struct {
        io: std.Io,
        started: std.Io.Event = .unset,
        proceed: std.Io.Event = .unset,
        cancelled: std.atomic.Value(bool) = .init(false),
        joined: std.atomic.Value(bool) = .init(false),
        result: fx.Exit(A, E),

        fn wait(self: *@This(), tok: ?*const fx.Cancellation) fx.Exit(A, E) {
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
}

const DecodeGate = Gate(Raw, Error);
const EncodeGate = Gate(usize, Error);

const Construction = struct {
    memory: mem.Memory,
    work_region: mem.RegionId = WORK,
    cleanup_region: mem.RegionId = CLEANUP,
};

const DecodeEnv = struct {
    memory: mem.Memory,
    io: IoTopo,
    work_region: mem.RegionId = WORK,
    cleanup_region: mem.RegionId = CLEANUP,
    gate: ?*DecodeGate = null,
    offset: i64,
    calls: *usize,
    cancel_after_success: bool = false,
    cancellation: *fx.Cancellation,
};

const EncodeEnv = struct {
    memory: mem.Memory,
    io: IoTopo,
    work_region: mem.RegionId = WORK,
    cleanup_region: mem.RegionId = CLEANUP,
    gate: ?*EncodeGate = null,
    offset: usize,
    calls: *usize,
    cancellation: *fx.Cancellation,
};

const Configuration = struct {
    pub const effect_owned_payload = true;
    allocator: std.mem.Allocator,
    bytes: []u8,
    live: *std.atomic.Value(usize),
    pub fn deinit(self: *@This()) void {
        self.allocator.free(self.bytes);
        _ = self.live.fetchSub(1, .acq_rel);
    }
    fn init(allocator: std.mem.Allocator, live: *std.atomic.Value(usize)) !@This() {
        const bytes = try allocator.dupe(u8, "captured codec configuration");
        _ = live.fetchAdd(1, .acq_rel);
        return .{ .allocator = allocator, .bytes = bytes, .live = live };
    }
};

const PureCallbacks = struct {
    fn decode(configuration: anytype, input: *const usize) fx.Result(Raw, Error) {
        configuration.calls.* += 1;
        if (input.* == 0) return .{ .err = .{ .message = configuration.owner.bytes } };
        return .{ .ok = .{ .text = configuration.owner.bytes, .number = @as(i64, @intCast(input.*)) + configuration.offset } };
    }
    fn encode(configuration: anytype, input: *const Raw) fx.Result(usize, Error) {
        configuration.calls.* += 1;
        if (input.number < configuration.offset) return .{ .err = .{ .message = configuration.owner.bytes } };
        return .{ .ok = @intCast(input.number - configuration.offset) };
    }
    fn contextualDecode(configuration: anytype, input: *const usize, env: *const DecodeEnv) fx.Effect(Raw, Error, DecodeEnv) {
        return Callbacks.decode(&configuration.owner, input, env);
    }
    fn contextualEncode(configuration: anytype, input: *const Raw, env: *const EncodeEnv) fx.Effect(usize, Error, EncodeEnv) {
        return Callbacks.encode(&configuration.owner, input, env);
    }
};

const WriterMode = enum { normal, failure, cleanup, limited, invalid, late_cancel };
const WriterEnv = struct {
    memory: mem.Memory,
    work_region: mem.RegionId = WORK,
    cleanup_region: mem.RegionId = CLEANUP,
    max_output: usize,
    cancellation: *fx.Cancellation,
};
const WriterCallbacks = struct {
    fn decode(_: anytype, input: *const std.json.Value) fx.Result(i64, fx.SchemaIssue.Issue) {
        return fx.JsonCodec.signed_integer.decodeDirect(input);
    }
    fn encode(_: anytype, input: *const i64) fx.Result(std.json.Value, fx.SchemaIssue.Issue) {
        return fx.JsonCodec.signed_integer.encodeDirect(input);
    }
    fn write(configuration: anytype, input: *const i64, output: *fx.JsonWriter.Writer) fx.Exit(void, fx.SchemaIssue.Issue) {
        configuration.calls.* += 1;
        std.debug.assert(configuration.owner.live.load(.acquire) == 1);
        const env: Construction = .{ .memory = configuration.mem_handle };
        if (configuration.mode == .failure) return .{ .fail = fx.SchemaIssue.Issue.init(&env, .encode, .{ .custom = configuration.owner.bytes }) };
        if (configuration.mode == .cleanup) return .{ .finalization_failed = .{
            .primary = .{ .failed = fx.SchemaIssue.Issue.init(&env, .encode, .{ .custom = configuration.owner.bytes }) },
            .first = .{ .release_failure = fx.SchemaIssue.Issue.init(&env, .encode, .{ .custom = configuration.owner.bytes }) },
        } };
        if (configuration.mode == .late_cancel) configuration.cancellation.request();
        const adjusted = input.* + configuration.offset;
        return fx.JsonCodec.signed_integer.writeJson(&adjusted, output);
    }
    fn limits(env: *const WriterEnv) fx.JsonWriter.Limits {
        return .{ .max_output_bytes = env.max_output, .max_json_depth = 4, .max_value_bytes = 32, .max_integer_digits = 16 };
    }
};

const Callbacks = struct {
    fn decode(configuration: *const Configuration, input: *const usize, env: *const DecodeEnv) fx.Effect(Raw, Error, DecodeEnv) {
        env.calls.* += 1;
        const P = fx.Effect(Raw, Error, DecodeEnv);
        if (env.gate) |gate| {
            if (gate.result == .success) gate.result.success = .{ .text = configuration.bytes, .number = @as(i64, @intCast(input.*)) + env.offset };
            if (gate.result == .fail) gate.result.fail.message = configuration.bytes;
            if (gate.result == .finalization_failed) {
                gate.result.finalization_failed.primary.failed.message = configuration.bytes;
                gate.result.finalization_failed.first.release_failure.message = configuration.bytes;
            }
            return P.fromAsync(struct {
                fn start(current: *const DecodeEnv, tok: ?*const fx.Cancellation) fx.Exit(Raw, Error) {
                    return current.gate.?.wait(tok);
                }
            }.start);
        }
        const Capture = struct { configuration: *const Configuration, input: *const usize };
        return P.fromOwned(env, Capture{ .configuration = configuration, .input = input }, struct {
            fn run(capture: *const Capture, current: *const DecodeEnv) fx.Exit(Raw, Error) {
                if (capture.input.* == 0) return .{ .fail = .{ .message = capture.configuration.bytes } };
                if (current.cancel_after_success) current.cancellation.request();
                return .{ .success = .{ .text = capture.configuration.bytes, .number = @as(i64, @intCast(capture.input.*)) + current.offset } };
            }
        }.run);
    }
    fn encode(configuration: *const Configuration, input: *const Raw, env: *const EncodeEnv) fx.Effect(usize, Error, EncodeEnv) {
        env.calls.* += 1;
        std.debug.assert(configuration.live.load(.acquire) == 1);
        if (env.gate) |gate| {
            if (gate.result == .success) gate.result.success = @as(usize, @intCast(input.number)) + env.offset;
            if (gate.result == .fail) gate.result.fail.message = configuration.bytes;
            if (gate.result == .finalization_failed) {
                gate.result.finalization_failed.primary.failed.message = configuration.bytes;
                gate.result.finalization_failed.first.release_failure.message = configuration.bytes;
            }
            return fx.Effect(usize, Error, EncodeEnv).fromAsync(struct {
                fn start(current: *const EncodeEnv, tok: ?*const fx.Cancellation) fx.Exit(usize, Error) {
                    return current.gate.?.wait(tok);
                }
            }.start);
        }
        return fx.Effect(usize, Error, EncodeEnv).fromBorrowed(Raw, input, struct {
            fn run(value: *const Raw, current: *const EncodeEnv) fx.Exit(usize, Error) {
                return .{ .success = @as(usize, @intCast(value.number)) + current.offset };
            }
        }.run);
    }
};

const metadata = fx.dsl.declareMetadata(.{ .kind = fx.dsl.CodecKind.contextual, .decode = Callbacks.decode, .encode = Callbacks.encode });
fn describe(env: *const Construction, configuration: Configuration) @TypeOf(fx.dsl.makeCodec(env, .{ .definition = metadata, .inputs = configuration })) {
    return fx.dsl.makeCodec(env, .{ .definition = metadata, .inputs = configuration });
}

test "CODEC-03 CODEC-04 DECL-03 CAP-02 captured codec infers independent environments and owns configuration through results and errors" {
    var backing: mem.StaticBacking(3, memory_plan) = .{};
    var prep = try mem.PreparingMemory.prepareBorrowed(3, memory_plan, backing.slice());
    var prep_io = try PrepIo.prepare(&prep, .{});
    var io_topo = prep_io.seal();
    defer io_topo.deinit();
    var memory = prep.seal();
    defer memory.release();

    var live: std.atomic.Value(usize) = .init(0);
    var calls: usize = 0;
    var cancellation: fx.Cancellation = .{};
    const construction: Construction = .{ .memory = memory };
    const work_alloc = try memory.allocator(WORK);
    const decoding: DecodeEnv = .{ .memory = memory, .io = io_topo, .offset = 5, .calls = &calls, .cancellation = &cancellation };
    const encoding: EncodeEnv = .{ .memory = memory, .io = io_topo, .offset = 7, .calls = &calls, .cancellation = &cancellation };
    var description = describe(&construction, try Configuration.init(work_alloc, &live));
    try std.testing.expectEqual(@as(usize, 0), calls);
    var made = fx.run(&construction, description);
    const C = @TypeOf(made).Success;
    comptime {
        if (@TypeOf(description) != fx.Effect(C, C.Error, Construction)) @compileError("codec creation must compose as exact Effect");
        if (C.DecodingEnvironment != DecodeEnv or C.EncodingEnvironment != EncodeEnv) @compileError("codec environments must remain independent");
    }
    description.deinit();
    var wire = made.success.representation(11);
    var decoded_description = made.success.decode(&wire);
    comptime {
        if (@TypeOf(decoded_description) != fx.Effect(C.Decoded, C.Error, DecodeEnv)) @compileError("codec decode must remain exact Effect");
    }
    var decoded = fx.run(&decoding, decoded_description);
    decoded_description.deinit();
    try std.testing.expectEqual(@as(i64, 16), decoded.success.value.number);
    var encoded_description = made.success.encode(&decoded.success);
    comptime {
        if (@TypeOf(encoded_description) != fx.Effect(C.Representation, C.Error, EncodeEnv)) @compileError("codec encode must remain exact Effect");
    }
    var encoded = fx.run(&encoding, encoded_description);
    encoded_description.deinit();
    try std.testing.expectEqual(@as(usize, 23), encoded.success.value);
    var bad_wire = made.success.representation(0);
    var bad_description = made.success.decode(&bad_wire);
    var failed = fx.run(&decoding, bad_description);
    bad_description.deinit();
    bad_wire.deinit();
    wire.deinit();
    made.deinit();
    encoded.deinit();
    try std.testing.expectEqual(@as(usize, 1), live.load(.acquire));
    try std.testing.expectEqualStrings("captured codec configuration", decoded.success.value.text);
    decoded.deinit();
    try std.testing.expectEqualStrings("captured codec configuration", failed.fail.value.message);
    failed.deinit();
    try std.testing.expectEqual(@as(usize, 0), live.load(.acquire));
    try std.testing.expectEqual(@as(usize, 3), calls);
}

test "CAP-04 CAP-10 CODEC-04 codec definition discard and reuse retain one noncloneable configuration" {
    var backing: mem.StaticBacking(3, memory_plan) = .{};
    var prep = try mem.PreparingMemory.prepareBorrowed(3, memory_plan, backing.slice());
    var memory = prep.seal();
    defer memory.release();

    var live: std.atomic.Value(usize) = .init(0);
    const env: Construction = .{ .memory = memory };
    const work_alloc = try memory.allocator(WORK);
    var unused = describe(&env, try Configuration.init(work_alloc, &live));
    unused.deinit();
    try std.testing.expectEqual(@as(usize, 0), live.load(.acquire));
    var description = describe(&env, try Configuration.init(work_alloc, &live));
    var first = fx.run(&env, description);
    var second = fx.run(&env, description);
    description.deinit();
    first.deinit();
    try std.testing.expectEqual(@as(usize, 1), live.load(.acquire));
    var copy = try second.success.clone();
    second.deinit();
    copy.deinit();
    try std.testing.expectEqual(@as(usize, 0), live.load(.acquire));
}

test "CODEC-04 CODEC-06 LIFE-11 LIFE-12 both captured directions retain configuration through pending outcomes and cancellation" {
    inline for (.{ true, false }) |decoding| {
        inline for (.{ .success, .fail, .die, .interrupted, .finalization_failed, .cancel }) |mode| {
            var backing: mem.StaticBacking(3, memory_plan) = .{};
            comptime @setEvalBranchQuota(20_000);
            var prep = try mem.PreparingMemory.prepareBorrowed(3, memory_plan, backing.slice());
            var prep_io = try PrepIo.prepare(&prep, .{});
            var io_topo = prep_io.seal();
            defer io_topo.deinit();
            var memory = prep.seal();
            defer memory.release();

            var live: std.atomic.Value(usize) = .init(0);
            var input_live: std.atomic.Value(usize) = .init(0);
            var calls: usize = 0;
            var cancellation: fx.Cancellation = .{};
            const PendingGate = if (decoding) DecodeGate else EncodeGate;
            var gate: PendingGate = .{
                .io = io_topo.controlIo(),
                .result = switch (mode) {
                    .success, .cancel => .{ .success = if (decoding) .{ .text = "", .number = 0 } else 0 },
                    .fail => .{ .fail = .{ .message = "" } },
                    .die => .{ .die = fx.Defect.init(.explicit, "pending codec defect") },
                    .interrupted => .interrupted,
                    .finalization_failed => .{ .finalization_failed = .{ .primary = .{ .failed = .{ .message = "" } }, .first = .{ .release_failure = .{ .message = "" } } } },
                    else => unreachable,
                },
            };
            const R = if (decoding) DecodeEnv else EncodeEnv;
            const env: R = .{ .memory = memory, .io = io_topo, .gate = &gate, .offset = 7, .calls = &calls, .cancellation = &cancellation };
            const construction: Construction = .{ .memory = memory };
            const work_alloc = try memory.allocator(WORK);
            var description = describe(&construction, try Configuration.init(work_alloc, &live));
            var made = fx.run(&construction, description);
            description.deinit();
            var input_description = describe(&construction, try Configuration.init(work_alloc, &input_live));
            var input_codec = fx.run(&construction, input_description);
            input_description.deinit();
            var input = if (decoding) input_codec.success.representation(11) else input_codec.success.value(.{ .text = "input", .number = 11 });
            input_codec.deinit();
            var operation = if (decoding) made.success.decode(&input) else made.success.encode(&input);
            var pending = fx.runAsync(CONTROL, &env, operation);
            operation.deinit();
            made.deinit();
            gate.started.waitUncancelable(io_topo.controlIo());
            try std.testing.expectEqual(@as(usize, 1), calls);
            try std.testing.expectEqual(@as(usize, 1), live.load(.acquire));
            if (mode == .cancel) pending.request();
            gate.proceed.set(io_topo.controlIo());
            var result = pending.join();
            pending.deinit();
            input.deinit();
            try std.testing.expect(gate.joined.load(.acquire));
            try std.testing.expectEqual(@as(usize, 0), input_live.load(.acquire));
            switch (mode) {
                .success => {
                    try std.testing.expect(result == .success);
                    if (decoding) try std.testing.expectEqualStrings("captured codec configuration", result.success.value.text);
                    try std.testing.expectEqual(@as(usize, 1), live.load(.acquire));
                },
                .fail => {
                    try std.testing.expect(result == .fail);
                    try std.testing.expectEqualStrings("captured codec configuration", result.fail.value.message);
                    try std.testing.expectEqual(@as(usize, 1), live.load(.acquire));
                },
                .finalization_failed => {
                    try std.testing.expect(result == .finalization_failed);
                    try std.testing.expectEqualStrings("captured codec configuration", result.finalization_failed.primary.failed.value.message);
                    try std.testing.expectEqualStrings("captured codec configuration", result.finalization_failed.first.release_failure.value.message);
                    try std.testing.expectEqual(@as(usize, 1), live.load(.acquire));
                },
                .die => try std.testing.expect(result == .die),
                .interrupted, .cancel => try std.testing.expect(result == .interrupted),
                else => unreachable,
            }
            result.deinit();
            try std.testing.expectEqual(@as(usize, 0), live.load(.acquire));
        }
    }
}

test "CODEC-03 CAP-11 captured codec storage and execution allocate in their own regional memory domains" {
    var origin_backing: mem.StaticBacking(3, memory_plan) = .{};
    var origin_prep = try mem.PreparingMemory.prepareBorrowed(3, memory_plan, origin_backing.slice());
    var origin_mem = origin_prep.seal();
    defer origin_mem.release();

    var exec_backing: mem.StaticBacking(3, memory_plan) = .{};
    var exec_prep = try mem.PreparingMemory.prepareBorrowed(3, memory_plan, exec_backing.slice());
    var exec_prep_io = try PrepIo.prepare(&exec_prep, .{});
    var exec_io = exec_prep_io.seal();
    defer exec_io.deinit();
    var exec_mem = exec_prep.seal();
    defer exec_mem.release();

    var live: std.atomic.Value(usize) = .init(0);
    var calls: usize = 0;
    var cancellation: fx.Cancellation = .{};
    const construction: Construction = .{ .memory = origin_mem };
    const Env = struct { decoding: DecodeEnv, encoding: EncodeEnv };
    const project = struct {
        fn decode(env: *const Env) *const DecodeEnv {
            return &env.decoding;
        }
        fn encode(env: *const Env) *const EncodeEnv {
            return &env.encoding;
        }
    };
    const env: Env = .{
        .decoding = .{ .memory = exec_mem, .io = exec_io, .offset = 5, .calls = &calls, .cancellation = &cancellation },
        .encoding = .{ .memory = exec_mem, .io = exec_io, .offset = 7, .calls = &calls, .cancellation = &cancellation },
    };
    const origin_alloc = try origin_mem.allocator(WORK);
    var description = describe(&construction, try Configuration.init(origin_alloc, &live));
    var made = fx.run(&construction, description);
    description.deinit();
    var wire = made.success.representation(11);
    var decode_description = made.success.decodeIn(&wire, project.decode);
    var decoded = fx.run(&env, decode_description);
    try std.testing.expect((try exec_mem.usage(WORK)).high_water_backing > 0);
    decode_description.deinit();
    var encode_description = made.success.encodeIn(&decoded.success, project.encode);
    var encoded = fx.run(&env, encode_description);
    encode_description.deinit();
    try std.testing.expectEqual(@as(usize, 23), encoded.success.value);
    encoded.deinit();
    decoded.deinit();
    wire.deinit();
    made.deinit();
    try std.testing.expectEqual(@as(usize, 0), live.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), (try origin_mem.usage(WORK)).active_allocations);
    try std.testing.expectEqual(@as(usize, 0), (try exec_mem.usage(WORK)).active_allocations);
}

test "CODEC-03 CODEC-04 captured pure codec preserves direct Result and exact environment free Effect" {
    var backing: mem.StaticBacking(3, memory_plan) = .{};
    var prep = try mem.PreparingMemory.prepareBorrowed(3, memory_plan, backing.slice());
    var memory = prep.seal();
    defer memory.release();

    var live: std.atomic.Value(usize) = .init(0);
    var calls: usize = 0;
    const creation: Construction = .{ .memory = memory };
    const work_alloc = try memory.allocator(WORK);
    var description = fx.dsl.makeCodec(&creation, .{ .definition = fx.dsl.declareMetadata(.{ .kind = fx.dsl.CodecKind.pure, .decode = PureCallbacks.decode, .encode = PureCallbacks.encode }), .inputs = .{ .owner = try Configuration.init(work_alloc, &live), .offset = @as(i64, 3), .calls = &calls } });
    try std.testing.expectEqual(@as(usize, 0), calls);
    var made = fx.run(&creation, description);
    const Codec = @TypeOf(made).Success;
    comptime if (!Codec.pure_decoding or !Codec.pure_encoding or Codec.DecodingEnvironment != void or Codec.EncodingEnvironment != void) @compileError("pure directions must preserve explicit purity and require no execution services");
    var input = made.success.representation(7);
    var decoded = made.success.decodeDirect(&input);
    try std.testing.expectEqual(@as(i64, 10), decoded.ok.value.number);
    var encoded = made.success.encodeDirect(&decoded.ok);
    try std.testing.expectEqual(@as(usize, 7), encoded.ok.value);
    var zero = made.success.representation(0);
    var rejected = made.success.decodeDirect(&zero);
    var lifted = made.success.decode(&input);
    comptime if (@TypeOf(lifted) != fx.Effect(Codec.Decoded, Codec.Error, void)) @compileError("captured pure lifting must use the exact existing Effect");
    const unit: void = {};
    var result = fx.run(&unit, lifted);
    try std.testing.expect(result == .success);
    lifted.deinit();
    description.deinit();
    made.deinit();
    input.deinit();
    zero.deinit();
    encoded.deinit();
    decoded.deinit();
    try std.testing.expectEqualStrings("captured codec configuration", result.success.value.text);
    try std.testing.expectEqualStrings("captured codec configuration", rejected.err.value.message);
    try std.testing.expectEqual(@as(usize, 1), live.load(.acquire));
    result.deinit();
    rejected.deinit();
    try std.testing.expectEqual(@as(usize, 0), live.load(.acquire));
}

test "CODEC-04 CODEC-07 captured explicit writer uses native bounds and retains configuration" {
    inline for (std.meta.tags(WriterMode)) |mode| {
        var backing: mem.StaticBacking(3, memory_plan) = .{};
        var prep = try mem.PreparingMemory.prepareBorrowed(3, memory_plan, backing.slice());
        var memory = prep.seal();
        defer memory.release();

        var live: std.atomic.Value(usize) = .init(0);
        var calls: usize = 0;
        var cancellation: fx.Cancellation = .{};
        const creation: Construction = .{ .memory = memory };
        const work_alloc = try memory.allocator(WORK);
        const env: WriterEnv = .{ .memory = memory, .max_output = if (mode == .invalid) 0 else if (mode == .limited) 1 else 64, .cancellation = &cancellation };
        var description = fx.dsl.makeCodec(&creation, .{
            .definition = fx.dsl.declareMetadata(.{ .kind = fx.dsl.CodecKind.pure, .decode = WriterCallbacks.decode, .encode = WriterCallbacks.encode, .writer = WriterCallbacks.write }),
            .inputs = .{ .owner = try Configuration.init(work_alloc, &live), .mem_handle = memory, .offset = @as(i64, 3), .calls = &calls, .mode = mode, .cancellation = &cancellation },
        });
        var made = fx.run(&creation, description);
        const Codec = @TypeOf(made).Success;
        comptime if (!Codec.has_explicit_writer) @compileError("explicit validated writer evidence must be preserved");
        var input = made.success.value(39);
        var program = made.success.writeWith(&input, WriterCallbacks.limits);
        comptime if (@TypeOf(program) != fx.Effect(fx.OwnedSlice(u8), Codec.Error, WriterEnv)) @compileError("writer must infer its caller environment and return exact Effect");
        try std.testing.expectEqual(@as(usize, 0), calls);
        var result = fx.run(&env, program);
        errdefer result.deinit();
        program.deinit();
        input.deinit();
        made.deinit();
        description.deinit();
        switch (mode) {
            .normal => {
                try std.testing.expectEqualStrings("42", result.success.items);
                try std.testing.expectEqual(@as(usize, 0), live.load(.acquire));
            },
            .failure => {
                try std.testing.expectEqualStrings("captured codec configuration", result.fail.value.kind.custom);
                try std.testing.expectEqual(@as(usize, 1), live.load(.acquire));
            },
            .cleanup => {
                try std.testing.expectEqualStrings("captured codec configuration", result.finalization_failed.primary.failed.value.kind.custom);
                try std.testing.expectEqualStrings("captured codec configuration", result.finalization_failed.first.release_failure.value.kind.custom);
                try std.testing.expectEqual(@as(usize, 1), live.load(.acquire));
            },
            .limited => try std.testing.expect(result.fail.value.kind == .size_limit),
            .invalid => try std.testing.expect(result.fail.value.kind == .invalid_value),
            .late_cancel => try std.testing.expect(result == .interrupted),
        }
        try std.testing.expectEqual(@as(usize, if (mode == .invalid) 0 else 1), calls);
        result.deinit();
        result = .interrupted;
        try std.testing.expectEqual(@as(usize, 0), live.load(.acquire));
    }
}

test "CODEC-04 CODEC-07 LIFE-11 captured writer separates construction storage from caller writer allocations" {
    var storage_backing: mem.StaticBacking(3, memory_plan) = .{};
    var storage_prep = try mem.PreparingMemory.prepareBorrowed(3, memory_plan, storage_backing.slice());
    var storage_mem = storage_prep.seal();
    defer storage_mem.release();

    var a_backing: mem.StaticBacking(3, memory_plan) = .{};
    var a_prep = try mem.PreparingMemory.prepareBorrowed(3, memory_plan, a_backing.slice());
    var a_mem = a_prep.seal();
    defer a_mem.release();

    var b_backing: mem.StaticBacking(3, memory_plan) = .{};
    var b_prep = try mem.PreparingMemory.prepareBorrowed(3, memory_plan, b_backing.slice());
    var b_mem = b_prep.seal();
    defer b_mem.release();

    var live: std.atomic.Value(usize) = .init(0);
    var calls: usize = 0;
    var cancellation: fx.Cancellation = .{};
    const creation: Construction = .{ .memory = storage_mem };
    const storage_alloc = try storage_mem.allocator(WORK);
    var description = fx.dsl.makeCodec(&creation, .{
        .definition = fx.dsl.declareMetadata(.{ .kind = fx.dsl.CodecKind.pure, .decode = WriterCallbacks.decode, .encode = WriterCallbacks.encode, .writer = WriterCallbacks.write }),
        .inputs = .{ .owner = try Configuration.init(storage_alloc, &live), .mem_handle = storage_mem, .offset = @as(i64, 3), .calls = &calls, .mode = WriterMode.normal, .cancellation = &cancellation },
    });
    var made = fx.run(&creation, description);
    var input = made.success.value(39);
    var program = made.success.writeWith(&input, WriterCallbacks.limits);
    const a: WriterEnv = .{ .memory = a_mem, .max_output = 64, .cancellation = &cancellation };
    const b: WriterEnv = .{ .memory = b_mem, .max_output = 64, .cancellation = &cancellation };
    var output_a = fx.run(&a, program);
    var output_b = fx.run(&b, program);
    program.deinit();
    input.deinit();
    made.deinit();
    description.deinit();
    try std.testing.expectEqual(@as(usize, 0), (try storage_mem.usage(WORK)).active_allocations);
    try std.testing.expectEqual(@as(usize, 0), live.load(.acquire));
    try std.testing.expectEqual(@as(usize, 2), calls);
    try std.testing.expectEqualStrings("42", output_a.success.items);
    try std.testing.expectEqualStrings("42", output_b.success.items);
    output_a.deinit();
    output_b.deinit();
    try std.testing.expectEqual(@as(usize, 0), (try a_mem.usage(WORK)).active_allocations);
    try std.testing.expectEqual(@as(usize, 0), (try b_mem.usage(WORK)).active_allocations);
}

test "CODEC-03 CODEC-04 captured direct validation invokes one pure encoder disposes its owning representation" {
    var backing: mem.StaticBacking(3, memory_plan) = .{};
    var prep = try mem.PreparingMemory.prepareBorrowed(3, memory_plan, backing.slice());
    var memory = prep.seal();
    defer memory.release();

    const Rep = struct {
        pub const effect_owned_payload = true;
        value: usize,
        live: *usize,
        configuration: *std.atomic.Value(usize),
        pub fn deinit(self: *@This()) void {
            std.debug.assert(self.configuration.load(.acquire) == 1);
            self.live.* -= 1;
        }
    };
    const Functions = struct {
        fn decode(_: anytype, input: *const Rep) fx.Result(usize, Error) {
            return .{ .ok = input.value };
        }
        fn contextualDecode(_: anytype, input: *const Rep, _: *const Construction) fx.Effect(usize, Error, Construction) {
            return fx.Effect(usize, Error, Construction).succeed(input.value);
        }
        fn encode(configuration: anytype, input: *const usize) fx.Result(Rep, Error) {
            configuration.calls.* += 1;
            if (input.* == 0) return .{ .err = .{ .message = configuration.owner.bytes } };
            configuration.representations.* += 1;
            return .{ .ok = .{ .value = input.*, .live = configuration.representations, .configuration = configuration.owner.live } };
        }
    };
    const creation: Construction = .{ .memory = memory };
    const work_alloc = try memory.allocator(WORK);
    inline for (.{ fx.dsl.CodecKind.pure, fx.dsl.CodecKind.pure_encode }) |kind| {
        var live: std.atomic.Value(usize) = .init(0);
        var calls: usize = 0;
        var representations: usize = 0;
        var description = fx.dsl.makeCodec(&creation, .{ .definition = fx.dsl.declareMetadata(.{ .kind = kind, .decode = if (kind == .pure) Functions.decode else Functions.contextualDecode, .encode = Functions.encode }), .inputs = .{ .owner = try Configuration.init(work_alloc, &live), .calls = &calls, .representations = &representations } });
        var made = fx.run(&creation, description);
        var value = made.success.value(7);
        var checked = made.success.validateDirect(&value);
        try std.testing.expect(checked == .ok);
        checked.deinit();
        try std.testing.expectEqual(@as(usize, 1), calls);
        try std.testing.expectEqual(@as(usize, 0), representations);
        value.value = 0;
        var rejected = made.success.validateDirect(&value);
        try std.testing.expectEqual(@as(usize, 2), calls);
        value.deinit();
        made.deinit();
        description.deinit();
        try std.testing.expectEqualStrings("captured codec configuration", rejected.err.value.message);
        try std.testing.expectEqual(@as(usize, 1), live.load(.acquire));
        rejected.deinit();
        try std.testing.expectEqual(@as(usize, 0), live.load(.acquire));
    }
}
