//! EX-05: business-key traversal, recorded activity replay, and compensation.
//! Runs strictly inside `R.memory` (`comptimePlan` + `StaticBacking`), `IoTopology`,
//! and runtime-owned `RunArenaPool` (zero sidecar replay arena, zero OS heap).
const std = @import("std");
const fx = @import("effect");
const mem = fx.memory;

const META: mem.RegionId = mem.RegionId.named("metadata");
const WORK: mem.RegionId = mem.RegionId.named("work_frames");
const CLEANUP: mem.RegionId = mem.RegionId.named("cleanup_frames");
const CONTROL: fx.io.IoDomainId = fx.io.IoDomainId.named("control");

const PARTITION_COUNT: usize = 3;
const CAPACITY: usize = 1;
const SCRATCH_BYTES_PER_RUN: usize = 1024;

pub const E = enum { identity, recording, compensation, business };
const W = fx.WorkflowBuilder(E, R);
const Engine = fx.WorkflowEngine(R, void, .@"volatile");
const C = fx.WorkflowCompensation;
const Journal = C.Journal(R, void, .@"volatile");
const Issue = fx.SchemaIssue.Issue;
const Raw = fx.WorkflowActivityRunError(Engine.Failure, Issue);
const Recorded = fx.WorkflowRecordedActivity(i64, void);
const Row = struct { id: []const u8, amount: i64 };

pub const io_plan = fx.io.plan(1, .{
    .control = CONTROL,
    .domains = .{
        .{
            .id = CONTROL,
            .kind = .threaded,
            .capabilities = .{ .threaded = true, .control = true },
            .region = CLEANUP,
            .maximum_owned = CAPACITY,
        },
    },
});
const PrepIo = fx.io.PreparingIo(1, io_plan);
pub const IoTopo = fx.io.IoTopology(1, io_plan);

pub const R = struct {
    memory: mem.Memory,
    io: IoTopo,
    work_region: mem.RegionId,
    cleanup_region: mem.RegionId,
    frames: mem.RunFrames,
    run_arenas: mem.RunArenaPool,
    engine: *const Engine = undefined,
    journal: *const Journal = undefined,
    execution: fx.WorkflowTypes.ExecutionId = undefined,
    activation: fx.WorkflowTypes.Activation = undefined,
    calls: *usize,
    undos: *usize,
};

const Inputs = struct { rows: []const Row, attempt: u64 = 1 };
const ActivityInputs = struct { amount: *const i64, key: []const u8, attempt: u64 };

const WorkFrame = struct {
    attempt: u64,
    amount: i64,
};

const META_BYTES = mem.demand.partitionBytes(true, PARTITION_COUNT, &.{});
const WORK_BYTES = mem.demand.partitionBytes(false, PARTITION_COUNT, &.{
    mem.FramePool(.work).storageSpec(16, @max(@sizeOf(WorkFrame), 2048), @max(@alignOf(WorkFrame), 16)),
    mem.RunArenaPool.storageSpec(CAPACITY, SCRATCH_BYTES_PER_RUN),
    mem.AllocationSpec.slice(u8, 65536, 16),
});
const CLEANUP_BYTES = mem.demand.partitionBytes(false, PARTITION_COUNT, &.{
    mem.FramePool(.cleanup).storageSpec(16, @max(@sizeOf(WorkFrame), 2048), @max(@alignOf(WorkFrame), 16)),
    mem.AllocationSpec.slice(u8, 16384, 16),
    PrepIo.headerAllocationSpec(),
    PrepIo.taskPoolAllocationSpec(CONTROL),
});
const TOTAL_BYTES = mem.demand.sumBytes(&.{ META_BYTES, WORK_BYTES, CLEANUP_BYTES });

const memory_plan = mem.comptimePlan(PARTITION_COUNT, .{
    .total = mem.Bytes.new(TOTAL_BYTES),
    .policy = .bounded_allocation,
    .metadata_region = META,
    .partitions = .{
        .{ .id = META, .capacity = mem.Bytes.new(META_BYTES) },
        .{ .id = WORK, .capacity = mem.Bytes.new(WORK_BYTES) },
        .{ .id = CLEANUP, .capacity = mem.Bytes.new(CLEANUP_BYTES) },
    },
});

var static_backing: mem.StaticBacking(PARTITION_COUNT, memory_plan) = .{};

fn castFailure(comptime A: type, value: anytype) fx.Exit(A, @TypeOf(value).Error) {
    return switch (value) {
        .success => unreachable,
        .fail => |problem| .{ .fail = problem },
        .die => |problem| .{ .die = problem },
        .interrupted => .interrupted,
        .finalization_failed => |problem| .{ .finalization_failed = problem },
    };
}

fn Payload(comptime T: type) type {
    return struct {
        fn encode(value: *const T, env: *const R) fx.Exit(fx.OwnedSlice(u8), Issue) {
            const alloc = env.memory.allocator(env.work_region) catch {
                return .{ .die = fx.Defect.out_of_memory("missing work region allocator") };
            };
            const size: usize = if (T == void) 0 else if (T == i64) 8 else 1;
            const bytes = alloc.alloc(u8, size) catch {
                return .{ .die = fx.Defect.out_of_memory("payload encode allocation failed") };
            };
            if (comptime T == i64) {
                std.mem.writeInt(i64, @ptrCast(bytes.ptr), value.*, .little);
            } else if (comptime T != void) {
                bytes[0] = @backingInt(value.*);
            }
            return .{ .success = .{ .items = bytes, .allocator = alloc } };
        }

        fn decode(bytes: []const u8, _: *const R) fx.Exit(T, Issue) {
            if (comptime T == void) {
                return if (bytes.len == 0)
                    .{ .success = {} }
                else
                    .{ .fail = Issue.pure(.decode, .invalid_value) };
            }
            if (comptime T == i64) {
                return if (bytes.len == 8)
                    .{ .success = std.mem.readInt(i64, @ptrCast(bytes.ptr), .little) }
                else
                    .{ .fail = Issue.pure(.decode, .invalid_value) };
            }
            if (bytes.len != 1 or bytes[0] >= @typeInfo(T).@"enum".field_names.len) {
                return .{ .fail = Issue.pure(.decode, .invalid_value) };
            }
            return .{ .success = @fromBackingInt(@intCast(bytes[0])) };
        }
    };
}

fn OutcomeCodec(comptime A: type, comptime D: type) type {
    return struct {
        const Exit = fx.Exit(A, D);
        const codec = fx.TypedOutcomeCodec(A, D, R, R).init(
            Payload(A).encode,
            Payload(D).encode,
            Payload(A).decode,
            Payload(D).decode,
        );
        const limits: fx.StoredOutcome.Limits = .{
            .max_payload_bytes = 256,
            .max_cleanup_records = 8,
            .max_total_bytes = 1024,
        };

        fn encode(value: *const Exit, env: *const R) fx.Exit(fx.OwnedSlice(u8), Issue) {
            const prepared = codec.encodeDirect(env, value);
            if (prepared != .success) return castFailure(fx.OwnedSlice(u8), prepared);
            var stored = prepared.success;
            defer stored.deinit();
            return fx.StoredOutcome.encode(env, &stored, limits);
        }

        fn decode(bytes: []const u8, env: *const R) fx.Exit(Exit, Issue) {
            // Decode directly inside the run's sealed R.memory and runtime-owned RunArenaPool;
            // zero sidecar scratch arena is needed or permitted.
            var parsed = fx.StoredOutcome.decode(env, bytes, limits);
            if (parsed != .success) return castFailure(Exit, parsed);
            var decoded = codec.decodeDirect(env, parsed.success);
            if (decoded != .success) {
                parsed.deinit();
                return castFailure(Exit, decoded);
            }
            defer decoded.deinit();
            return .{ .success = decoded.success.value };
        }
    };
}

pub const Calls = struct {
    fn activityError(raw: Raw) E {
        var owned = raw;
        owned.deinit();
        return .recording;
    }
    fn journalError(_: Journal.Failure) E {
        return .compensation;
    }
    fn compensationError(raw: C.RunError(Journal.Failure, Issue)) E {
        var owned = raw;
        owned.deinit();
        return .compensation;
    }
    fn undoEngine(env: *const R) *const Engine {
        return env.engine;
    }
    fn journal(env: *const R) *const Journal {
        return env.journal;
    }

    pub fn now(_: *const R) fx.WallInstant {
        return .{ .unix_nanoseconds = 1 };
    }

    fn handler(amount: *const i64, env: *const R) fx.Effect(i64, void, R) {
        env.calls.* += 1;
        return fx.Effect(i64, void, R).succeed(amount.* * 2);
    }

    fn engine(_: *const ActivityInputs, env: *const R) *const Engine {
        return env.engine;
    }

    fn activation(_: *const ActivityInputs, env: *const R) fx.WorkflowTypes.Activation {
        return env.activation;
    }

    fn activity(input: *const ActivityInputs, _: *const R) fx.WorkflowTypes.ActivityId {
        return .{ .encoded = input.key, .attempt = input.attempt };
    }

    fn payload(input: *const ActivityInputs, _: *const R) *const i64 {
        return input.amount;
    }

    fn identityError(_: W.TraversalError) E {
        return .identity;
    }

    fn execution(_: *const Inputs, env: *const R) fx.WorkflowTypes.ExecutionId {
        return env.execution;
    }

    fn items(input: *const Inputs, _: *const R) []const Row {
        return input.rows;
    }

    fn row(input: *const Inputs, value: *const Row, iteration: *const W.Iteration, env: *const R) W.OwnedStep(Recorded) {
        return W.activityCaptured(
            env,
            ActivityInputs{ .amount = &value.amount, .key = iteration.key, .attempt = input.attempt },
            .{
                .handler = activity_definition,
                .engine = engine,
                .activation = activation,
                .activity = activity,
                .payload = payload,
                .encode_exit = OutcomeCodec(i64, void).encode,
                .decode_exit = OutcomeCodec(i64, void).decode,
                .map_error = activityError,
            },
        );
    }

    fn undo(_: *const i64, env: *const R) fx.Effect(void, void, R) {
        env.undos.* += 1;
        return fx.Effect(void, void, R).succeed({});
    }

    fn undoActivation(env: *const R) fx.WorkflowTypes.Activation {
        return env.activation;
    }

    fn undoActivity(env: *const R) fx.WorkflowTypes.ActivityId {
        return .{ .encoded = env.execution.encoded, .attempt = 1 };
    }

    fn undoPayload(_: *const R) *const i64 {
        return &@as(i64, 0);
    }

    fn unit(result: fx.WorkflowRecordedActivity(void, void)) void {
        var owned = result;
        defer owned.deinit();
    }

    fn compensationIdentity(env: *const R) C.Identity {
        return .{ .execution = env.execution, .name = "release-reservation", .version = 1 };
    }

    fn compensationAttempt(env: *const R) C.Attempt {
        return .{ .identity = compensationIdentity(env), .ordinal = 1, .attempt = 1 };
    }
};

const activity_definition = fx.dsl.activity(.{
    .name = "invoice-line",
    .version = 1,
    .payload = fx.JsonCodec.signed_integer,
    .success = fx.JsonCodec.signed_integer,
    .failure = fx.JsonCodec.null_value,
    .handler = Calls.handler,
});

pub fn invoice(env: *const R, input: Inputs) fx.Effect(fx.OwnedSlice(Recorded), E, R) {
    var traversal = W.forEach(env, input, .{
        .name = "invoice-lines",
        .version = 1,
        .key_field = "id",
        .execution = Calls.execution,
        .items = Calls.items,
        .body = Calls.row,
        .map_error = Calls.identityError,
    });
    return traversal.intoEffect();
}

const undo_definition = fx.dsl.activity(.{
    .name = "release-reservation",
    .version = 1,
    .payload = fx.JsonCodec.signed_integer,
    .success = fx.JsonCodec.null_value,
    .failure = fx.JsonCodec.null_value,
    .handler = Calls.undo,
});
const undo = W.map(
    W.activityMapped(
        undo_definition,
        void,
        Issue,
        .@"volatile",
        Calls.undoEngine,
        Calls.undoActivation,
        Calls.undoActivity,
        Calls.undoPayload,
        OutcomeCodec(void, void).encode,
        OutcomeCodec(void, void).decode,
        Calls.activityError,
    ),
    Calls.unit,
);
const registration = W.registerCompensation(void, .@"volatile", Calls.journal, Calls.compensationIdentity, Calls.journalError);
const compensation = W.recordedCompensation(
    undo,
    void,
    Issue,
    .@"volatile",
    Calls.journal,
    Calls.compensationAttempt,
    OutcomeCodec(void, E).encode,
    OutcomeCodec(void, E).decode,
    Calls.compensationError,
);

fn check() !void {
    var preparing = try mem.PreparingMemory.prepareBorrowed(PARTITION_COUNT, memory_plan, static_backing.slice());
    var preparing_io = try PrepIo.prepare(&preparing, .{});

    const work_frames = try preparing.workFrames(WORK, 16, @max(@sizeOf(WorkFrame), 2048), @max(@alignOf(WorkFrame), 16));
    const cleanup_frames = try preparing.cleanupFrames(CLEANUP, 16, @max(@sizeOf(WorkFrame), 2048), @max(@alignOf(WorkFrame), 16));
    const run_frames: mem.RunFrames = .{ .work = work_frames, .cleanup = cleanup_frames };
    const run_arenas = try preparing.runArenas(WORK, CAPACITY, SCRATCH_BYTES_PER_RUN);

    var io_topology = preparing_io.seal();
    defer io_topology.deinit();
    var memory = preparing.seal();
    defer memory.release();

    const baseline_work = (try memory.usage(WORK)).active_allocations;
    const baseline_cleanup = (try memory.usage(CLEANUP)).active_allocations;

    {
        var calls: usize = 0;
        var undos: usize = 0;
        var env: R = .{
            .memory = memory,
            .io = io_topology,
            .work_region = WORK,
            .cleanup_region = CLEANUP,
            .frames = run_frames,
            .run_arenas = run_arenas,
            .calls = &calls,
            .undos = &undos,
        };

        var wf_memory = fx.MemoryWorkflowEngine(R, Calls.now).init(try env.memory.allocator(WORK), io_topology.controlIo());
        defer wf_memory.deinit();
        const engine = wf_memory.capability();
        env.engine = &engine;

        var compensation_memory = fx.MemoryWorkflowCompensation(R).init(try env.memory.allocator(WORK), io_topology.controlIo());
        defer compensation_memory.deinit();
        const journal = compensation_memory.capability();
        env.journal = &journal;

        var key = fx.PrimaryKey.encodeDirect(try env.memory.allocator(WORK), "invoice", &.{.{ .text = "invoice-42" }});
        defer key.deinit();
        if (key != .success) return error.Defect;
        env.execution = .{ .encoded = key.success.items };

        const definition: fx.WorkflowTypes.Definition = .{
            .name = "invoice",
            .version = 1,
            .payload_schema_version = 1,
            .success_schema_version = 1,
            .error_schema_version = 1,
        };

        var submitting = engine.vtable.submit(engine.userdata, &env, .{
            .definition = definition,
            .execution = env.execution,
            .encoded_payload = "invoice-42",
        });
        defer submitting.deinit();
        var submitted = fx.runFramed(&env, submitting, run_frames, run_arenas);
        defer submitted.deinit();
        try std.testing.expect(submitted == .success);

        var activating = engine.vtable.activate(
            engine.userdata,
            &env,
            env.execution,
            "invoice-worker",
            .{ .lease_until = .{ .at = .{ .unix_nanoseconds = 1000 } } },
        );
        defer activating.deinit();
        var activated = fx.runFramed(&env, activating, run_frames, run_arenas);
        defer activated.deinit();
        try std.testing.expect(activated == .success and activated.success == .activated);
        env.activation = activated.success.activated.activation();

        const rows = [_]Row{ .{ .id = "book", .amount = 12 }, .{ .id = "pen", .amount = 3 } };
        var description = invoice(&env, .{ .rows = &rows });
        var first = fx.runFramed(&env, description, run_frames, run_arenas);
        description.deinit();
        defer first.deinit();
        try std.testing.expect(first == .success);
        try std.testing.expectEqual(@as(usize, 2), calls);
        try std.testing.expectEqual(@as(i64, 24), first.success.items[0].exit.success);

        const reordered = [_]Row{ rows[1], rows[0] };
        var again = invoice(&env, .{ .rows = &reordered });
        var replay = fx.runFramed(&env, again, run_frames, run_arenas);
        again.deinit();
        defer replay.deinit();
        try std.testing.expect(replay == .success);
        try std.testing.expectEqual(@as(usize, 2), calls);
        try std.testing.expect(replay.success.items[0].source == .replayed);
        try std.testing.expectEqual(@as(i64, 6), replay.success.items[0].exit.success);

        const duplicates = [_]Row{ rows[0], rows[0] };
        var invalid = invoice(&env, .{ .rows = &duplicates });
        var rejected = fx.runFramed(&env, invalid, run_frames, run_arenas);
        invalid.deinit();
        defer rejected.deinit();
        try std.testing.expect(rejected == .fail and rejected.fail == .identity);
        try std.testing.expectEqual(@as(usize, 2), calls);

        var registering = W.run(registration);
        defer registering.deinit();
        var registered = fx.runFramed(&env, registering, run_frames, run_arenas);
        defer registered.deinit();
        try std.testing.expect(registered == .success);

        var compensating = W.run(compensation);
        defer compensating.deinit();
        var undone = fx.runFramed(&env, compensating, run_frames, run_arenas);
        defer undone.deinit();
        try std.testing.expect(undone == .success and undone.success.source == .executed);

        var repeated = fx.runFramed(&env, compensating, run_frames, run_arenas);
        defer repeated.deinit();
        try std.testing.expect(repeated == .success and repeated.success.source == .replayed);
        try std.testing.expectEqual(@as(usize, 1), undos);
    }

    try std.testing.expectEqual(@as(usize, 0), run_arenas.usage().active);
    try std.testing.expectEqual(baseline_work, (try memory.usage(WORK)).active_allocations);
    try std.testing.expectEqual(baseline_cleanup, (try memory.usage(CLEANUP)).active_allocations);
}

pub fn main() !void {
    try check();
}

test "EX-05 WF-03 WF-04 WF-05 durable traversal replays reordered rows and compensates using RunArenaPool" {
    try check();
}
