const std = @import("std");
const fx = @import("effect");
const mem = fx.memory;

const META: mem.RegionId = mem.RegionId.named("ru_meta");
const WORK: mem.RegionId = mem.RegionId.named("ru_work");
const CLEANUP: mem.RegionId = mem.RegionId.named("ru_cleanup");
const CONTROL_DOMAIN: fx.io.IoDomainId = fx.io.IoDomainId.named("ru_control");

const ru_io_plan = fx.io.comptimeIoPlan(1, .{
    .control = CONTROL_DOMAIN,
    .domains = .{.{
        .id = CONTROL_DOMAIN,
        .kind = .threaded,
        .capabilities = .{ .threaded = true, .control = true },
        .region = CLEANUP,
        .maximum_owned = 4,
    }},
});
const PrepIo = fx.io.PreparingIo(1, ru_io_plan);
const IoTopo = fx.io.IoTopology(1, ru_io_plan);

const ru_meta_bytes = mem.demand.partitionBytes(true, 3, &.{});
const ru_work_bytes = mem.demand.partitionBytes(false, 3, &.{
    mem.AllocationSpec.slice(u8, 256 * 1024, @alignOf(u64)),
});
const ru_cleanup_bytes = mem.demand.partitionBytes(false, 3, &.{
    PrepIo.headerAllocationSpec(),
    PrepIo.taskPoolAllocationSpec(CONTROL_DOMAIN),
    mem.AllocationSpec.slice(u8, 64 * 1024, @alignOf(u64)),
});
const ru_plan = mem.comptimePlan(3, .{
    .total = mem.Bytes.new(mem.demand.sumBytes(&.{ ru_meta_bytes, ru_work_bytes, ru_cleanup_bytes })),
    .policy = .bounded_allocation,
    .metadata_region = META,
    .partitions = .{
        .{ .id = META, .capacity = mem.Bytes.new(ru_meta_bytes) },
        .{ .id = WORK, .capacity = mem.Bytes.new(ru_work_bytes) },
        .{ .id = CLEANUP, .capacity = mem.Bytes.new(ru_cleanup_bytes) },
    },
});
var ru_backing: mem.StaticBacking(3, ru_plan) = .{};

const Env = struct {
    memory: mem.Memory,
    work_region: mem.RegionId,
    cleanup_region: mem.RegionId,
    io: IoTopo,
};
const limits: fx.JsonWriter.Limits = .{
    .max_output_bytes = 4096,
    .max_json_depth = 24,
    .max_value_bytes = 1024,
    .max_integer_digits = 64,
};
fn select(_: *const Env) fx.JsonWriter.Limits {
    return limits;
}

test "exact decimals preserve big integers and exact multipleOf with bounded issues" {
    var prep = try mem.PreparingMemory.prepareBorrowed(3, ru_plan, ru_backing.slice());
    var prep_io = try PrepIo.prepare(&prep, .{});
    var topo = prep_io.seal();
    defer topo.deinit();
    var memory = prep.seal();
    defer memory.release();

    const env: Env = .{ .memory = memory, .work_region = WORK, .cleanup_region = CLEANUP, .io = topo };
    const N = fx.JsonNumberCodec.Number;
    try std.testing.expectEqual(std.math.Order.eq, (try N.parse("1.20e2")).order(try N.parse("120")));
    try std.testing.expectEqual(std.math.Order.gt, (try N.parse("9007199254740993")).order(try N.parse("9007199254740992")));
    try std.testing.expectEqual(std.math.minInt(i64), try (try N.parse("-9223372036854775808")).toInteger(i64, 19));
    try std.testing.expect(try (try N.parse("1e1000000")).multipleOf(try N.parse("0.2"), &env, 64));
    try std.testing.expect(!try (try N.parse("1e-1000000")).multipleOf(try N.parse("0.2"), &env, 64));
    const Schema = fx.JsonNumberCodec.exact(Env, .{ .integer = false, .multiple_of = "0.1", .minimum = "0", .maximum_integer_digits = 32, .maximum_value_bytes = 128 });
    const Bounded = fx.JsonConstraints.withLimits(Schema, select);
    const input: std.json.Value = .{ .number_string = "9007199254740993.1" };
    var decoded = Bounded.decodeDirect(&env, &input);
    defer decoded.deinit();
    try std.testing.expect(decoded == .success);
    var encoded = Bounded.encodeBytesDirect(&env, &decoded.success);
    defer encoded.deinit();
    try std.testing.expect(encoded == .success);
    try std.testing.expectEqualStrings(input.number_string, encoded.success.items);
    const invalid: std.json.Value = .{ .number_string = "0.15" };
    var rejected = Schema.decodeDirect(&env, &invalid);
    defer rejected.deinit();
    try std.testing.expect(rejected == .fail and rejected.fail.detail != null);
}

test "Unicode writer validates encode direction and issue wire owns its path" {
    var prep = try mem.PreparingMemory.prepareBorrowed(3, ru_plan, ru_backing.slice());
    var prep_io = try PrepIo.prepare(&prep, .{});
    var topo = prep_io.seal();
    defer topo.deinit();
    var memory = prep.seal();
    defer memory.release();

    const env: Env = .{ .memory = memory, .work_region = WORK, .cleanup_region = CLEANUP, .io = topo };
    const S = fx.JsonConstraints.String(Env, .{ .minimum_scalars = 1, .maximum_scalars = 1, .format = .none }, null);
    const text: []const u8 = "é";
    var program = fx.JsonCodec.requireWriter(S).writeWith(Env, &text, select);
    defer program.deinit();
    var encoded = fx.run(&env, program);
    defer encoded.deinit();
    try std.testing.expect(encoded == .success);
    try std.testing.expectEqualStrings("\"é\"", encoded.success.items);
    const too_long: []const u8 = "ab";
    var rejected = S.validateDirect(&env, &too_long);
    defer rejected.deinit();
    try std.testing.expect(rejected == .fail and rejected.fail.direction == .encode);
    try rejected.fail.prependPropertyName("name");
    const issue_limits: fx.SchemaIssueCodec.Limits = .{ .input_bytes = 4096, .issue_depth = 8, .issue_count = 8, .json = limits };
    var wire = fx.SchemaIssueCodec.encodeDirect(&env, &rejected.fail, issue_limits);
    defer wire.deinit();
    try std.testing.expect(wire == .success);
    var restored = fx.SchemaIssueCodec.decodeDirect(&env, wire.success.items, issue_limits);
    defer restored.deinit();
    try std.testing.expect(restored == .success);
    try std.testing.expectEqualStrings("name", restored.success.path.?[0].property_name.items);
}

test "alternatives distinguish ambiguity and anyOf retains typed matches" {
    var prep = try mem.PreparingMemory.prepareBorrowed(3, ru_plan, ru_backing.slice());
    var prep_io = try PrepIo.prepare(&prep, .{});
    var topo = prep_io.seal();
    defer topo.deinit();
    var memory = prep.seal();
    defer memory.release();

    const env: Env = .{ .memory = memory, .work_region = WORK, .cleanup_region = CLEANUP, .io = topo };
    const branches = .{ fx.JsonCodec.signed_integer, fx.JsonCodec.signed_integer };
    const One = fx.JsonAlternatives.oneOf(Env, branches, .{ .maximum_issues = 4, .limits = limits });
    const Any = fx.JsonConstraints.withLimits(fx.JsonAlternatives.anyOf(Env, branches, .{ .maximum_issues = 4, .limits = limits }), select);
    const input: std.json.Value = .{ .integer = 42 };
    var rejected = One.decodeDirect(&env, &input);
    defer rejected.deinit();
    try std.testing.expect(rejected == .fail);
    try std.testing.expectEqual(@as(usize, 2), rejected.fail.detail.?.alternatives.items.len);
    var accepted = Any.decodeDirect(&env, &input);
    defer accepted.deinit();
    try std.testing.expect(accepted == .success);
    var copied = try accepted.success.clone();
    defer copied.deinit();
    var output = Any.encodeBytesDirect(&env, &copied);
    defer output.deinit();
    try std.testing.expectEqualStrings("42", output.success.items);
}

test "prefix uniqueness compares number values and object schemas encode named fields" {
    var prep = try mem.PreparingMemory.prepareBorrowed(3, ru_plan, ru_backing.slice());
    var prep_io = try PrepIo.prepare(&prep, .{});
    var topo = prep_io.seal();
    defer topo.deinit();
    var memory = prep.seal();
    defer memory.release();
    const alloc = try memory.allocator(WORK);

    const env: Env = .{ .memory = memory, .work_region = WORK, .cleanup_region = CLEANUP, .io = topo };
    const A = fx.JsonConstraints.withLimits(fx.JsonConstraints.Array(Env, fx.JsonCodec.signed_integer, .{ .minimum = 1, .maximum = 4, .unique = true }), select);
    var array = std.json.Array.init(alloc);
    defer array.deinit();
    try array.append(.{ .integer = 1 });
    try array.append(.{ .integer = 1 });
    const input: std.json.Value = .{ .array = array };
    var invalid = A.decodeDirect(&env, &input);
    defer invalid.deinit();
    try std.testing.expect(invalid == .fail);
    const O = fx.JsonConstraints.withLimits(fx.JsonConstraints.Object(Env, .{.{ .name = "answer", .codec = fx.JsonCodec.signed_integer, .required = true }}, null, .{}, null, .{ .minimum_properties = 1, .maximum_properties = 2 }, null), select);
    var object: std.json.ObjectMap = .{};
    defer object.deinit(alloc);
    try object.put(alloc, "answer", .{ .integer = 42 });
    const json: std.json.Value = .{ .object = object };
    var decoded = O.decodeDirect(&env, &json);
    defer decoded.deinit();
    try std.testing.expect(decoded == .success);
    var encoded = O.encodeBytesDirect(&env, &decoded.success);
    defer encoded.deinit();
    try std.testing.expectEqualStrings("{\"answer\":42}", encoded.success.items);
}

const NativeObject = struct {
    pub const Representation = std.json.Value;
    pub const Builder = struct { allocator: std.mem.Allocator, map: std.json.ObjectMap = .{} };
    pub fn count(input: *const Representation) usize {
        return if (input.* == .object) input.object.count() else 0;
    }
    pub fn nameAt(input: *const Representation, index: usize) []const u8 {
        return input.object.keys()[index];
    }
    pub fn find(input: *const Representation, name: []const u8) ?*const Representation {
        return if (input.* == .object) input.object.getPtr(name) else null;
    }
    pub fn init(env: *const Env, _: usize) fx.Exit(Builder, fx.SchemaIssue.Issue) {
        const alloc = env.memory.allocator(env.work_region) catch
            return .{ .die = fx.Defect.out_of_memory("native object region unavailable") };
        return .{ .success = .{ .allocator = alloc } };
    }
    pub fn put(_: *const Env, builder: *Builder, name: []const u8, value: *const Representation) fx.Exit(void, fx.SchemaIssue.Issue) {
        builder.map.put(builder.allocator, name, value.*) catch
            return .{ .die = fx.Defect.out_of_memory("native object put exhausted") };
        return .{ .success = {} };
    }
    pub fn finish(_: *const Env, builder: *Builder) fx.Exit(Representation, fx.SchemaIssue.Issue) {
        const value = builder.map;
        builder.map = .{};
        return .{ .success = .{ .object = value } };
    }
    pub fn discard(builder: *Builder) void {
        builder.map.deinit(builder.allocator);
    }
};

test "native record executes pure children on caller trampoline and domain optional stays pure" {
    var prep = try mem.PreparingMemory.prepareBorrowed(3, ru_plan, ru_backing.slice());
    var prep_io = try PrepIo.prepare(&prep, .{});
    var topo = prep_io.seal();
    defer topo.deinit();
    var memory = prep.seal();
    defer memory.release();
    const alloc = try memory.allocator(WORK);

    const env: Env = .{ .memory = memory, .work_region = WORK, .cleanup_region = CLEANUP, .io = topo };
    const Application = struct { answer: i64, optional: ?i64 };
    const Record = fx.NativeRecordBuilder(Application, NativeObject, Env, Env).fields(.{
        fx.NativeField.required("answer", fx.JsonCodec.signed_integer),
        fx.NativeField.optional("optional", fx.JsonCodec.signed_integer),
    }).build(true);
    var object: std.json.ObjectMap = .{};
    defer object.deinit(alloc);
    try object.put(alloc, "answer", .{ .integer = 42 });
    const input: std.json.Value = .{ .object = object };
    var program = Record.decode(&input);
    defer program.deinit();
    var decoded = fx.run(&env, program);
    defer decoded.deinit();
    try std.testing.expect(decoded == .success and decoded.success.optional == null);
    var encoding = Record.encode(&decoded.success);
    var checked = encoding.mapOwned(&env, struct {
        fn verify(value: std.json.Value, run_env: *const Env) bool {
            const a = run_env.memory.allocator(run_env.work_region) catch return false;
            var obj = value;
            defer obj.object.deinit(a);
            return obj == .object and obj.object.get("answer") != null and obj.object.get("answer").?.integer == 42;
        }
    }.verify);
    defer checked.deinit();
    var encoded = fx.run(&env, checked);
    defer encoded.deinit();
    try std.testing.expect(encoded == .success and encoded.success);
}

test "regional memory owns decoded metadata and domain-tagged callback pubsub rejects after shutdown" {
    var prep = try mem.PreparingMemory.prepareBorrowed(3, ru_plan, ru_backing.slice());
    var prep_io = try PrepIo.prepare(&prep, .{});
    var topo = prep_io.seal();
    defer topo.deinit();
    var memory = prep.seal();
    defer memory.release();
    const alloc = try memory.allocator(WORK);

    const env: Env = .{ .memory = memory, .work_region = WORK, .cleanup_region = CLEANUP, .io = topo };
    const Enumeration = fx.JsonConstraints.withLimits(fx.JsonConstraints.Enumeration(Env, &.{"known"}, .preserve), select);
    const input: std.json.Value = .{ .string = "future" };
    var value = Enumeration.decodeDirect(&env, &input);
    defer value.deinit();
    try std.testing.expect(value == .success and value.success.known_index == null);

    var callback = try fx.CallbackPubSub(u32, CONTROL_DOMAIN).prepare(alloc, topo.controlIo(), 2, 2, .reject);
    defer callback.deinit(alloc);
    try std.testing.expect(try callback.publish(42));
    callback.close();
    try std.testing.expect(!(callback.publish(43) catch false));
}

test "workflow reset compares terminal reply revision atomically and preserves replay" {
    var prep = try mem.PreparingMemory.prepareBorrowed(3, ru_plan, ru_backing.slice());
    var prep_io = try PrepIo.prepare(&prep, .{});
    var topo = prep_io.seal();
    defer topo.deinit();
    var memory = prep.seal();
    defer memory.release();
    const alloc = try memory.allocator(WORK);

    const env: Env = .{ .memory = memory, .work_region = WORK, .cleanup_region = CLEANUP, .io = topo };
    const Time = struct {
        fn now(_: *const Env) fx.WallInstant {
            return .{ .unix_nanoseconds = 0 };
        }
    };
    var wf = fx.MemoryWorkflowEngine(Env, Time.now).init(alloc, topo.controlIo());
    defer wf.deinit();
    const engine = wf.capability();
    var identity = fx.PrimaryKey.encodeDirect(alloc, "checkpoint-test", &.{.{ .text = "run" }});
    defer identity.deinit();
    try std.testing.expect(identity == .success);
    const execution: fx.WorkflowTypes.ExecutionId = .{ .encoded = identity.success.items };
    const definition: fx.WorkflowTypes.Definition = .{
        .name = "checkpoint-test",
        .version = 1,
        .payload_schema_version = 1,
        .success_schema_version = 1,
        .error_schema_version = 1,
    };
    var submit = engine.vtable.submit(engine.userdata, &env, .{ .execution = execution, .definition = definition, .encoded_payload = "payload" });
    defer submit.deinit();
    var submitted = fx.run(&env, submit);
    defer submitted.deinit();
    try std.testing.expect(submitted == .success);
    var activate = engine.vtable.activate(engine.userdata, &env, execution, "owner", .{ .lease_until = .{ .at = .{ .unix_nanoseconds = 1000000 } } });
    defer activate.deinit();
    var active = fx.run(&env, activate);
    defer active.deinit();
    try std.testing.expect(active == .success and active.success == .activated);
    const activation = active.success.activated.activation();
    var complete = engine.vtable.complete(engine.userdata, &env, activation, "typed-failure-checkpoint");
    defer complete.deinit();
    var completed = fx.run(&env, complete);
    defer completed.deinit();
    try std.testing.expect(completed == .success and completed.success == .committed);
    var poll = engine.vtable.poll(engine.userdata, &env, execution);
    var summarized_poll = poll.mapOwned(&env, struct {
        fn summarize(res: @TypeOf(poll).Success) struct { is_completed: bool, revision: u64, items: ?fx.OwnedSlice(u8) } {
            var owned = res;
            defer owned.deinit();
            return switch (owned) {
                .completed => |cp| .{ .is_completed = true, .revision = cp.revision, .items = .{ .items = cp.allocator.dupe(u8, cp.items) catch @panic("clone failed"), .allocator = cp.allocator } },
                else => .{ .is_completed = false, .revision = 0, .items = null },
            };
        }
    }.summarize);
    defer summarized_poll.deinit();
    var observed = fx.run(&env, summarized_poll);
    defer observed.deinit();
    try std.testing.expect(observed == .success and observed.success.is_completed);
    const checkpoint = observed.success;
    var reset = engine.vtable.resume_execution(engine.userdata, &env, .{ .execution = execution, .expected_revision = checkpoint.revision, .expected_terminal_reply = checkpoint.items.?.items });
    defer reset.deinit();
    var reset_result = fx.run(&env, reset);
    defer reset_result.deinit();
    try std.testing.expect(reset_result == .success and reset_result.success == .recorded);
    var stale = engine.vtable.resume_execution(engine.userdata, &env, .{ .execution = execution, .expected_revision = checkpoint.revision, .expected_terminal_reply = checkpoint.items.?.items });
    defer stale.deinit();
    var stale_result = fx.run(&env, stale);
    defer stale_result.deinit();
    try std.testing.expect(stale_result == .success and stale_result.success == .stale_revision);
}

fn streamEnvelope(alloc: std.mem.Allocator, correlation: u64, kind: fx.RpcEnvelope.Kind, sequence: u64, payload: []const u8) !fx.RpcEnvelope.Envelope {
    const operation = try alloc.dupe(u8, "stream");
    errdefer alloc.free(operation);
    const bytes = try alloc.dupe(u8, payload);
    errdefer alloc.free(bytes);
    return .{
        .version = 1,
        .kind = kind,
        .correlation = correlation,
        .sequence = sequence,
        .operation = .{ .items = operation, .allocator = alloc },
        .metadata = try alloc.alloc(fx.RpcEnvelope.Metadata, 0),
        .payload = .{ .items = bytes, .allocator = alloc },
        .allocator = alloc,
    };
}

test "RPC normal EOF drains accepted replies with per correlation decode isolation" {
    var prep = try mem.PreparingMemory.prepareBorrowed(3, ru_plan, ru_backing.slice());
    var prep_io = try PrepIo.prepare(&prep, .{});
    var topo = prep_io.seal();
    defer topo.deinit();
    var memory = prep.seal();
    defer memory.release();
    const alloc = try memory.allocator(WORK);

    const env: Env = .{ .memory = memory, .work_region = WORK, .cleanup_region = CLEANUP, .io = topo };
    var registry = fx.RpcStreamRegistry(Env, CONTROL_DOMAIN).init(&env, alloc, 2, 3).success;
    defer registry.deinit();
    const bad = registry.register(1, "stream", 1).success;
    defer registry.unregister(bad);
    const good = registry.register(2, "stream", 1).success;
    defer registry.unregister(good);
    var first = registry.deliver(try streamEnvelope(alloc, 1, .stream_chunk, 0, "\"bad\""));
    defer first.deinit();
    var second = registry.deliver(try streamEnvelope(alloc, 2, .stream_chunk, 0, "42"));
    defer second.deinit();
    var last = registry.deliver(try streamEnvelope(alloc, 2, .stream_end, 1, "null"));
    defer last.deinit();
    registry.stopIntake();
    var denied = registry.register(3, "stream", 1);
    defer denied.deinit();
    try std.testing.expect(denied == .fail and denied.fail == .closed);
    var taking_bad = bad.take();
    var bad_payload = taking_bad.mapOwned(&env, struct {
        fn extract(env_val: fx.RpcEnvelope.Envelope) fx.OwnedSlice(u8) {
            var owned = env_val;
            defer owned.deinit();
            return owned.payload.clone() catch @panic("clone failed");
        }
    }.extract);
    defer bad_payload.deinit();
    var bad_frame = fx.run(&env, bad_payload);
    defer bad_frame.deinit();
    var bad_json = try std.json.parseFromSlice(std.json.Value, alloc, bad_frame.success.items, .{});
    defer bad_json.deinit();
    var bad_decode = fx.JsonCodec.signed_integer.decodeDirect(&bad_json.value);
    defer bad_decode.deinit();
    try std.testing.expect(bad_decode == .err);
    var taking_good = good.take();
    var good_payload = taking_good.mapOwned(&env, struct {
        fn extract(env_val: fx.RpcEnvelope.Envelope) fx.OwnedSlice(u8) {
            var owned = env_val;
            defer owned.deinit();
            return owned.payload.clone() catch @panic("clone failed");
        }
    }.extract);
    defer good_payload.deinit();
    var good_frame = fx.run(&env, good_payload);
    defer good_frame.deinit();
    try std.testing.expect(good_frame == .success);
    try std.testing.expectEqualStrings("42", good_frame.success.items);
    var terminal = good.take();
    var terminal_kind = terminal.mapOwned(&env, struct {
        fn kind(env_val: fx.RpcEnvelope.Envelope) fx.RpcEnvelope.Kind {
            var owned = env_val;
            defer owned.deinit();
            return owned.kind;
        }
    }.kind);
    defer terminal_kind.deinit();
    var drained = fx.run(&env, terminal_kind);
    defer drained.deinit();
    try std.testing.expect(drained == .success and drained.success == .stream_end);
}

test "reactivity watches observe fresh subscription generations and can reenter invalidation" {
    var prep = try mem.PreparingMemory.prepareBorrowed(3, ru_plan, ru_backing.slice());
    var prep_io = try PrepIo.prepare(&prep, .{});
    var topo = prep_io.seal();
    defer topo.deinit();
    var memory = prep.seal();
    defer memory.release();
    const alloc = try memory.allocator(WORK);

    const env: Env = .{ .memory = memory, .work_region = WORK, .cleanup_region = CLEANUP, .io = topo };
    var registry = fx.InvalidationRegistry(CONTROL_DOMAIN).init(&env, 4, 8).success;
    defer registry.deinit();
    var key = fx.PrimaryKey.encodeDirect(alloc, "watch", &.{.{ .text = "key" }});
    defer key.deinit();
    const watch = registry.watch(key.success.items).success;
    defer watch.deinit();
    var first = registry.invalidateBatch(&.{key.success.items});
    defer first.deinit();
    var notice_program = @TypeOf(watch.*).next(Env, watch);
    defer notice_program.deinit();
    var notice = fx.run(&env, notice_program);
    defer notice.deinit();
    try std.testing.expect(notice == .success and notice.success == .changed);
    const newer = registry.watch(key.success.items).success;
    defer newer.deinit();
    var second = registry.invalidateBatch(&.{key.success.items});
    defer second.deinit();
    var next_program = @TypeOf(newer.*).next(Env, newer);
    defer next_program.deinit();
    var next = fx.run(&env, next_program);
    defer next.deinit();
    try std.testing.expect(next == .success and next.success.changed > notice.success.changed);
    var reentered = registry.generation(key.success.items);
    defer reentered.deinit();
    try std.testing.expect(reentered == .success and reentered.success == next.success.changed);
}
