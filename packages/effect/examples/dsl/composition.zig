//! COMP-09/10: ordinary Effect composition across the existing domain boundaries
//! strictly inside budgeted `R.memory` (`comptimePlan` + `StaticBacking`) and
//! segmented `IoTopology`, using `fx.dsl.env`, `fx.dsl.err`, and `RunArenaPool`.
//! Zero OS heap, zero sidecar scratch arena, zero ambient allocators.
const std = @import("std");
const fx = @import("effect");
const mem = fx.memory;
const invoices = @import("workflow.zig");
const prices = @import("atoms.zig");
const projections = @import("activation_projection.zig");
const withdrawals = @import("withdrawal.zig");
const rpc = @import("rpc_session.zig");

const META: mem.RegionId = mem.RegionId.named("metadata");
const POOLS: mem.RegionId = mem.RegionId.named("pools");
const WORK: mem.RegionId = mem.RegionId.named("work_frames");
const CLEANUP: mem.RegionId = mem.RegionId.named("cleanup_frames");
const OUTPUTS: mem.RegionId = mem.RegionId.named("outputs");

const RPC_DOMAIN: fx.io.IoDomainId = fx.io.IoDomainId.named("rpc");
const CONTROL: fx.io.IoDomainId = fx.io.IoDomainId.named("control");

const PARTITION_COUNT: usize = 5;
const CAPACITY: usize = 4;
const SESSION_BUF_BYTES: usize = 64;
const SCRATCH_BYTES_PER_RUN: usize = 1024;

const Error = enum { schema, transaction, workflow, atom, activation, rpc };

const io_plan = fx.io.plan(2, .{
    .control = CONTROL,
    .domains = .{
        .{
            .id = RPC_DOMAIN,
            .kind = .threaded,
            .capabilities = .{ .threaded = true, .cpu_parallel = true, .blocking_safe = true },
            .region = POOLS,
            .maximum_owned = CAPACITY,
        },
        .{
            .id = CONTROL,
            .kind = .threaded,
            .capabilities = .{ .threaded = true, .control = true },
            .region = CLEANUP,
            .maximum_owned = CAPACITY,
        },
    },
});
const PrepIo = fx.io.PreparingIo(2, io_plan);
const IoTopo = fx.io.IoTopology(2, io_plan);
const ControlPrepIo = fx.io.PreparingIo(1, invoices.io_plan);

const R = struct {
    memory: mem.Memory,
    io: IoTopo,
    work_region: mem.RegionId,
    cleanup_region: mem.RegionId,
    frames: mem.RunFrames,
    run_arenas: mem.RunArenaPool,
    workflow: invoices.R,
    atom: prices.R,
    activation: projections.R,
    transaction: withdrawals.Environment,
    primary: *fx.TransactionRef(u32),
    reserve: *fx.TransactionRef(u32),
    audit: *fx.TransactionRef(u32),
    rpc: rpc.Root,
};

const Out = fx.Effect(i64, Error, R);
const Record = fx.dsl.schemaRecord(R, .{
    .fields = .{ .amount = .{ .codec = fx.JsonCodec.signed_integer, .presence = .required } },
    .policy = .{ .unknown_fields = .reject, .duplicate_fields = .reject, .issues = .first },
});

const WorkFrame = struct {
    amount: i64,
    withdrawn: u32,
};

const META_BYTES = mem.demand.partitionBytes(true, PARTITION_COUNT, &.{});
const POOL_BYTES = mem.demand.partitionBytes(false, PARTITION_COUNT, &.{
    projections.LivePool.storageSpec(1),
    rpc.IteratorPool.storageSpec(CAPACITY),
    PrepIo.taskPoolAllocationSpec(RPC_DOMAIN),
});
const WORK_BYTES = mem.demand.partitionBytes(false, PARTITION_COUNT, &.{
    mem.FramePool(.work).storageSpec(16, @max(@sizeOf(WorkFrame), 2048), @max(@alignOf(WorkFrame), 16)),
    mem.RunArenaPool.storageSpec(CAPACITY, SCRATCH_BYTES_PER_RUN),
    mem.AllocationSpec.slice(u8, 65536, 16),
});
const CLEANUP_BYTES = mem.demand.partitionBytes(false, PARTITION_COUNT, &.{
    mem.FramePool(.cleanup).storageSpec(16, @max(@sizeOf(WorkFrame), 2048), @max(@alignOf(WorkFrame), 16)),
    mem.AllocationSpec.slice(u8, 32768, 16),
    PrepIo.headerAllocationSpec(),
    PrepIo.taskPoolAllocationSpec(CONTROL),
    ControlPrepIo.headerAllocationSpec(),
    ControlPrepIo.taskPoolAllocationSpec(CONTROL),
});
const OUTPUT_BYTES = mem.demand.partitionBytes(false, PARTITION_COUNT, &.{
    mem.SlotPool(mem.Buffer).storageSpec(CAPACITY),
    mem.AllocationSpec.slice(u8, CAPACITY * SESSION_BUF_BYTES, 1),
});
const TOTAL_BYTES = mem.demand.sumBytes(&.{
    META_BYTES,
    POOL_BYTES,
    WORK_BYTES,
    CLEANUP_BYTES,
    OUTPUT_BYTES,
});

const memory_plan = mem.comptimePlan(PARTITION_COUNT, .{
    .total = mem.Bytes.new(TOTAL_BYTES),
    .policy = .bounded_allocation,
    .metadata_region = META,
    .partitions = .{
        .{ .id = META, .capacity = mem.Bytes.new(META_BYTES) },
        .{ .id = POOLS, .capacity = mem.Bytes.new(POOL_BYTES) },
        .{ .id = WORK, .capacity = mem.Bytes.new(WORK_BYTES) },
        .{ .id = CLEANUP, .capacity = mem.Bytes.new(CLEANUP_BYTES) },
        .{ .id = OUTPUTS, .capacity = mem.Bytes.new(OUTPUT_BYTES) },
    },
});

var static_backing: mem.StaticBacking(PARTITION_COUNT, memory_plan) = .{};

const Input = struct {
    text: []const u8,
    id: []const u8,
    page: *const fx.EventReadPage,
};

const Roles = struct {
    const transactionEnv = fx.dsl.env.field(R, "transaction");
    const workflowEnv = fx.dsl.env.field(R, "workflow");
    const atomEnv = fx.dsl.env.field(R, "atom");
    const activationEnv = fx.dsl.env.field(R, "activation");

    const schemaError = fx.dsl.err.deinitTo(Error, .schema, fx.SchemaIssue.Issue);

    fn text(input: anytype, _: *const R) []const u8 {
        return input.text;
    }

    fn anyTransactionError(problem: anytype) Error {
        var owned = problem;
        defer owned.deinit();
        return .transaction;
    }

    fn workflowError(_: invoices.E) Error {
        return .workflow;
    }

    fn atomError(_: anytype) Error {
        return .atom;
    }

    fn activationError(_: projections.E) Error {
        return .activation;
    }

    fn parse(input: *const Input, env: *const R) fx.Effect(fx.Parsed(Record.Decoded), Error, R) {
        return fx.dsl.parseSchema(env, .{ .text = input.text }, .{
            .schema = Record,
            .text = text,
            .limits = .{ .max_document_bytes = 128, .max_depth = 4, .max_value_bytes = 32 },
            .map_error = schemaError,
        });
    }

    fn withdraw(parsed: *const fx.Parsed(Record.Decoded), env: *const R) fx.Effect(u32, Error, R) {
        const amount = Record.get("amount", &parsed.value).*;
        if (amount < 0 or amount > std.math.maxInt(u32)) return fx.Effect(u32, Error, R).fail(.schema);
        const alloc = env.memory.allocator(env.work_region) catch {
            return fx.Effect(u32, Error, R).die(fx.Defect.out_of_memory("missing work region allocator"));
        };
        const described = withdrawals.withdrawal(&env.transaction, .{
            .primary = env.primary,
            .reserve = env.reserve,
            .audit = env.audit,
            .amount = @as(u32, @intCast(amount)),
        });
        _ = alloc;
        var projected = fx.Effect(u32, @TypeOf(described).Error, R).fromOwned(env, described, struct {
            fn invoke(desc: *const @TypeOf(described), current: *const R) fx.Exit(u32, @TypeOf(described).Error) {
                return fx.run(transactionEnv(current), desc.borrow());
            }
        }.invoke);
        return projected.mapErrorOwned(env, anyTransactionError);
    }

    fn recorded(env: *const R) fx.Effect(fx.OwnedSlice(fx.WorkflowRecordedActivity(i64, void)), Error, R) {
        const described = invoices.invoice(&env.workflow, .{ .rows = &.{.{ .id = "integration-line", .amount = 9 }} });
        var projected = fx.Effect(fx.OwnedSlice(fx.WorkflowRecordedActivity(i64, void)), @TypeOf(described).Error, R).fromOwned(env, described, struct {
            fn invoke(desc: *const @TypeOf(described), current: *const R) fx.Exit(fx.OwnedSlice(fx.WorkflowRecordedActivity(i64, void)), @TypeOf(described).Error) {
                return fx.run(workflowEnv(current), desc.borrow());
            }
        }.invoke);
        return projected.mapErrorOwned(env, workflowError);
    }

    fn atom(env: *const R) fx.Effect(fx.AtomProgram.Published(u32), Error, R) {
        const described = prices.price();
        var projected = fx.Effect(fx.AtomProgram.Published(u32), @TypeOf(described).Error, R).fromOwned(env, described, struct {
            fn invoke(desc: *const @TypeOf(described), current: *const R) fx.Exit(fx.AtomProgram.Published(u32), @TypeOf(described).Error) {
                return fx.run(atomEnv(current), desc.borrow());
            }
        }.invoke);
        return projected.mapErrorOwned(env, atomError);
    }

    fn projection(input: *const Input, env: *const R) Out {
        const described = projections.project(&env.activation, .{
            .id = input.id,
            .generation = env.activation.generation,
            .history = input.page,
        });
        var projected = fx.Effect(i64, @TypeOf(described).Error, R).fromOwned(env, described, struct {
            fn invoke(desc: *const @TypeOf(described), current: *const R) fx.Exit(i64, @TypeOf(described).Error) {
                return fx.run(activationEnv(current), desc.borrow());
            }
        }.invoke);
        return projected.mapErrorOwned(env, activationError);
    }

    fn runAll(input: *const Input, env: *const R) fx.Exit(i64, Error) {
        var parse_eff = parse(input, env);
        var parsed_exit = fx.run(env, parse_eff);
        parse_eff.deinit();
        defer parsed_exit.deinit();
        const parsed = switch (parsed_exit) {
            .success => |*val| val,
            .fail => |e| return .{ .fail = e },
            .die => |d| return .{ .die = d },
            .interrupted => return .interrupted,
            .finalization_failed => |f| return .{ .finalization_failed = f },
        };

        var withdraw_eff = withdraw(parsed, env);
        const withdraw_exit = fx.run(env, withdraw_eff);
        withdraw_eff.deinit();
        switch (withdraw_exit) {
            .success => {},
            .fail => |e| return .{ .fail = e },
            .die => |d| return .{ .die = d },
            .interrupted => return .interrupted,
            .finalization_failed => |f| return .{ .finalization_failed = f },
        }

        var recorded_eff = recorded(env);
        var recorded_exit = fx.run(env, recorded_eff);
        recorded_eff.deinit();
        defer recorded_exit.deinit();
        switch (recorded_exit) {
            .success => {},
            .fail => |e| return .{ .fail = e },
            .die => |d| return .{ .die = d },
            .interrupted => return .interrupted,
            .finalization_failed => |f| return .{ .finalization_failed = f },
        }

        var atom_eff = atom(env);
        var atom_exit = fx.run(env, atom_eff);
        atom_eff.deinit();
        defer atom_exit.deinit();
        switch (atom_exit) {
            .success => {},
            .fail => |e| return .{ .fail = e },
            .die => |d| return .{ .die = d },
            .interrupted => return .interrupted,
            .finalization_failed => |f| return .{ .finalization_failed = f },
        }

        var proj_eff = projection(input, env);
        defer proj_eff.deinit();
        return fx.run(env, proj_eff);
    }
};

pub fn composed(env: *const R, input: Input) Out {
    return fx.dsl.outcomeCaptured(Error, env, input, Roles.runAll);
}

fn check() !void {
    var preparing = try mem.PreparingMemory.prepareBorrowed(PARTITION_COUNT, memory_plan, static_backing.slice());
    var preparing_io = try PrepIo.prepare(&preparing, .{});
    var preparing_control_io = try ControlPrepIo.prepare(&preparing, .{});

    const lives = try preparing.slots(projections.Live, POOLS, 1, {}, struct {
        fn init(_: void, _: usize) mem.MemoryError!projections.Live {
            return .{ .generation = 0 };
        }
    }.init);
    const iterators = try preparing.slots(rpc.Iterator, POOLS, CAPACITY, {}, struct {
        fn init(_: void, _: usize) mem.MemoryError!rpc.Iterator {
            return undefined;
        }
    }.init);
    const buffers = try preparing.buffers(OUTPUTS, CAPACITY, SESSION_BUF_BYTES);
    const work_frames = try preparing.workFrames(WORK, 16, @max(@sizeOf(WorkFrame), 2048), @max(@alignOf(WorkFrame), 16));
    const cleanup_frames = try preparing.cleanupFrames(CLEANUP, 16, @max(@sizeOf(WorkFrame), 2048), @max(@alignOf(WorkFrame), 16));
    const run_frames: mem.RunFrames = .{ .work = work_frames, .cleanup = cleanup_frames };
    const run_arenas = try preparing.runArenas(WORK, CAPACITY, SCRATCH_BYTES_PER_RUN);

    var io_topology = preparing_io.seal();
    defer io_topology.deinit();
    var control_io_topology = preparing_control_io.seal();
    defer control_io_topology.deinit();
    var memory = preparing.seal();
    defer memory.release();

    const baseline_work = (try memory.usage(WORK)).active_allocations;
    const baseline_cleanup = (try memory.usage(CLEANUP)).active_allocations;
    {
        const work_alloc = try memory.allocator(WORK);

        var activity_calls: usize = 0;
        var undos: usize = 0;
        var acquired: usize = 0;
        var released: usize = 0;

        const runtime = .{
            .memory = memory,
            .io = control_io_topology,
            .work_region = WORK,
            .cleanup_region = CLEANUP,
        };

        var domain = fx.TransactionDomain.init(&runtime);
        defer domain.deinit();
        var primary = fx.TransactionRef(u32).init(&domain, 20);
        var reserve = fx.TransactionRef(u32).init(&domain, 30);
        var audit = fx.TransactionRef(u32).init(&domain, 0);

        var registry_result = fx.AtomRegistry(CONTROL).create(&runtime, .{ .max_nodes = 8, .max_dependencies_per_node = 4 }, 8, 8);
        if (registry_result != .success) {
            registry_result.deinit();
            return error.OutOfMemory;
        }
        const registry = registry_result.success;
        defer registry.deinit();

        var keys: [5]fx.OwnedSlice(u8) = undefined;
        var initialized: usize = 0;
        defer for (keys[0..initialized]) |*key| key.deinit();
        for ([_][]const u8{ "workflow", "owner", "selector", "retail", "wholesale" }, 0..) |name, i| {
            var encoded = fx.PrimaryKey.encodeDirect(try runtime.memory.allocator(runtime.work_region), "composition", &.{.{ .text = name }});
            if (encoded != .success) {
                encoded.deinit();
                return error.OutOfMemory;
            }
            keys[i] = encoded.success;
            initialized += 1;
        }

        var workflow_env: invoices.R = .{
            .memory = memory,
            .io = control_io_topology,
            .work_region = WORK,
            .cleanup_region = CLEANUP,
            .frames = run_frames,
            .run_arenas = run_arenas,
            .calls = &activity_calls,
            .undos = &undos,
            .execution = .{ .encoded = keys[0].items },
        };
        var engine_memory = fx.MemoryWorkflowEngine(invoices.R, invoices.Calls.now).init(try workflow_env.memory.allocator(WORK), io_topology.controlIo());
        defer engine_memory.deinit();
        const engine = engine_memory.capability();
        workflow_env.engine = &engine;

        var submitting = engine.vtable.submit(engine.userdata, &workflow_env, .{
            .definition = .{
                .name = "composition",
                .version = 1,
                .payload_schema_version = 1,
                .success_schema_version = 1,
                .error_schema_version = 1,
            },
            .execution = workflow_env.execution,
            .encoded_payload = "9",
        });
        defer submitting.deinit();
        var submitted = fx.runFramed(&workflow_env, submitting, run_frames, run_arenas);
        defer submitted.deinit();
        try std.testing.expect(submitted == .success);

        var activating = engine.vtable.activate(
            engine.userdata,
            &workflow_env,
            workflow_env.execution,
            "worker",
            .{ .lease_until = .{ .at = .{ .unix_nanoseconds = 1000 } } },
        );
        defer activating.deinit();
        var activated = fx.runFramed(&workflow_env, activating, run_frames, run_arenas);
        defer activated.deinit();
        try std.testing.expect(activated == .success and activated.success == .activated);
        workflow_env.activation = activated.success.activated.activation();

        var counts: rpc.Counts = .{};
        const rpc_env: rpc.Root = .{
            .memory = memory,
            .io = io_topology,
            .work_region = WORK,
            .cleanup_region = CLEANUP,
            .frames = run_frames,
            .iterators = iterators,
            .buffers = buffers,
            .counts = &counts,
        };

        var activation_env: projections.R = .{
            .memory = memory,
            .io = control_io_topology,
            .work_region = WORK,
            .cleanup_region = CLEANUP,
            .frames = run_frames,
            .lives = lives,
            .acquired = &acquired,
            .released = &released,
            .rpc = &rpc_env,
        };
        const Resource = fx.ClusterEntityResource(projections.LiveLease, projections.E, projections.R);
        const resource = Resource.fromProvider(null, &.{ .acquire = projections.Calls.acquire, .release = projections.Calls.release });
        activation_env.resource = &resource;

        var checkpoints = fx.MemoryProjectionCheckpoint(projections.R).init(try activation_env.memory.allocator(WORK), io_topology.controlIo());
        defer checkpoints.deinit();
        const checkpoint_store = checkpoints.capability();
        activation_env.checkpoints = &checkpoint_store;

        const env: R = .{
            .memory = memory,
            .io = io_topology,
            .work_region = WORK,
            .cleanup_region = CLEANUP,
            .frames = run_frames,
            .run_arenas = run_arenas,
            .workflow = workflow_env,
            .activation = activation_env,
            .atom = .{
                .memory = memory,
                .io = control_io_topology,
                .work_region = WORK,
                .cleanup_region = CLEANUP,
                .frames = run_frames,
                .registry = registry,
                .owner = keys[1].items,
                .selection = keys[2].items,
                .retail = keys[3].items,
                .wholesale = keys[4].items,
                .bulk = false,
            },
            .transaction = .{
                .memory = memory,
                .io = control_io_topology,
                .work_region = WORK,
                .cleanup_region = CLEANUP,
                .frames = run_frames,
                .domain = &domain,
            },
            .primary = &primary,
            .reserve = &reserve,
            .audit = &audit,
            .rpc = rpc_env,
        };

        var page = try projections.history(work_alloc, 1, "9");
        defer page.deinit();
        var description = composed(&env, .{
            .text = "{\"amount\":9}",
            .id = keys[1].items,
            .page = &page,
        });
        comptime if (@TypeOf(description) != Out) @compileError("cross-domain composition requires the existing Effect");
        try std.testing.expectEqual(@as(usize, 0), activity_calls);
        try std.testing.expectEqual(@as(usize, 0), acquired);

        var result = fx.runFramed(&env, description, run_frames, run_arenas);
        description.deinit();
        defer result.deinit();
        try std.testing.expect(result == .success);
        try std.testing.expectEqual(@as(i64, 9), result.success);
        try std.testing.expectEqual(@as(u32, 11), primary.value);
        try std.testing.expectEqual(@as(usize, 1), activity_calls);
        try std.testing.expectEqual(acquired, released);
        try std.testing.expectEqual(@as(usize, 1), counts.reader_closed);
    }
    try std.testing.expectEqual(@as(usize, 0), run_arenas.usage().active);
    try std.testing.expectEqual(baseline_work, (try memory.usage(WORK)).active_allocations);
    try std.testing.expectEqual(baseline_cleanup, (try memory.usage(CLEANUP)).active_allocations);
}

pub fn main() !void {
    try check();
}

test "COMP-09 COMP-10 schema transaction recorded workflow tracked atom activation RPC stream and checkpoint share budgeted StaticBacking" {
    try check();
}
