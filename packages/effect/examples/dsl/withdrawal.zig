//! EX-06: try the primary balance, then retry against reserve funds in the
//! same journal. A tentative audit write from a retrying branch rolls back.
//! Runs strictly on `R.memory` (`comptimePlan` + `StaticBacking`) and `IoTopology`.
const std = @import("std");
const fx = @import("effect");
const mem = fx.memory;

const T = fx.TransactionBuilder;
const Error = enum { rejected };
const Tx = T.context(Error);

const META: mem.RegionId = mem.RegionId.named("metadata");
const WORK: mem.RegionId = mem.RegionId.named("work_frames");
const CLEANUP: mem.RegionId = mem.RegionId.named("cleanup_frames");
const CONTROL: fx.io.IoDomainId = fx.io.IoDomainId.named("control");

const PARTITION_COUNT: usize = 3;
const CAPACITY: usize = 1;

const io_plan = fx.io.plan(1, .{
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
const IoTopo = fx.io.IoTopology(1, io_plan);

pub const Environment = struct {
    memory: mem.Memory,
    io: IoTopo,
    work_region: mem.RegionId,
    cleanup_region: mem.RegionId,
    frames: mem.RunFrames,
    domain: *fx.TransactionDomain,
};

const Out = fx.Effect(u32, fx.TransactionError(Error), Environment);

const WorkFrame = struct {
    primary: u32,
    reserve: u32,
    audit: u32,
    amount: u32,
};

const META_BYTES = mem.demand.partitionBytes(true, PARTITION_COUNT, &.{});
const WORK_BYTES = mem.demand.partitionBytes(false, PARTITION_COUNT, &.{
    mem.FramePool(.work).storageSpec(CAPACITY + 4, @max(@sizeOf(WorkFrame), 1024), @max(@alignOf(WorkFrame), 16)),
    mem.AllocationSpec.slice(u8, 8192, 16),
});
const CLEANUP_BYTES = mem.demand.partitionBytes(false, PARTITION_COUNT, &.{
    mem.FramePool(.cleanup).storageSpec(CAPACITY + 4, @max(@sizeOf(WorkFrame), 1024), @max(@alignOf(WorkFrame), 16)),
    mem.AllocationSpec.slice(u8, 4096, 16),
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

const Roles = struct {
    fn decide(input: anytype, journal: *fx.TransactionDomain.Journal) fx.TransactionAtomicDecision(@TypeOf(Tx.read(input.account)).Success, Error) {
        const balance = Tx.read(input.account).evaluate(journal);
        if (balance != .commit) return .retry;
        const audit = Tx.read(input.audit).evaluate(journal);
        if (audit != .commit) return .retry;
        _ = Tx.write(input.audit, audit.commit + 1).evaluate(journal);
        if (balance.commit < input.amount) return .retry;
        const remaining = balance.commit - input.amount;
        _ = Tx.write(input.account, remaining).evaluate(journal);
        return .{ .commit = remaining };
    }

    fn domain(env: *const Environment) *fx.TransactionDomain {
        return env.domain;
    }
};

fn fromAccount(input: anytype) @TypeOf(T.native(input, Roles.decide)) {
    return T.native(input, Roles.decide);
}

/// Captured cells remain caller-owned domain handles. The generated capture
/// keeps the complete description stable through atomic retries and join.
pub fn withdrawal(env: *const Environment, input: anytype) Out {
    const transaction = T.orElse(
        fromAccount(.{ .account = input.primary, .audit = input.audit, .amount = input.amount }),
        fromAccount(.{ .account = input.reserve, .audit = input.audit, .amount = input.amount }),
    );
    return fx.dsl.outcomeCaptured(
        fx.TransactionError(Error),
        env,
        .{ .transaction = transaction },
        struct {
            fn atomic(stored: anytype, current: *const Environment) fx.Exit(u32, fx.TransactionError(Error)) {
                return fx.run(current, T.atomic(&stored.transaction, Roles.domain));
            }
        }.atomic,
    );
}

fn check() !void {
    var preparing = try mem.PreparingMemory.prepareBorrowed(PARTITION_COUNT, memory_plan, static_backing.slice());
    var preparing_io = try PrepIo.prepare(&preparing, .{});

    const work_frames = try preparing.workFrames(WORK, CAPACITY + 4, @max(@sizeOf(WorkFrame), 1024), @max(@alignOf(WorkFrame), 16));
    const cleanup_frames = try preparing.cleanupFrames(CLEANUP, CAPACITY + 4, @max(@sizeOf(WorkFrame), 1024), @max(@alignOf(WorkFrame), 16));
    const run_frames: mem.RunFrames = .{ .work = work_frames, .cleanup = cleanup_frames };

    var io_topology = preparing_io.seal();
    defer io_topology.deinit();
    var memory = preparing.seal();
    defer memory.release();

    const baseline_work = (try memory.usage(WORK)).active_allocations;
    const baseline_cleanup = (try memory.usage(CLEANUP)).active_allocations;

    const runtime_env: Environment = .{
        .memory = memory,
        .io = io_topology,
        .work_region = WORK,
        .cleanup_region = CLEANUP,
        .frames = run_frames,
        .domain = undefined,
    };
    var domain = fx.TransactionDomain.init(&runtime_env);
    defer domain.deinit();
    var primary = fx.TransactionRef(u32).init(&domain, 7);
    var reserve = fx.TransactionRef(u32).init(&domain, 13);
    var audit = fx.TransactionRef(u32).init(&domain, 0);

    const env: Environment = .{
        .memory = memory,
        .io = io_topology,
        .work_region = WORK,
        .cleanup_region = CLEANUP,
        .frames = run_frames,
        .domain = &domain,
    };

    var description = withdrawal(&env, .{
        .primary = &primary,
        .reserve = &reserve,
        .audit = &audit,
        .amount = @as(u32, 9),
    });
    var result = fx.runFramed(&env, description, run_frames, null);
    description.deinit();
    defer result.deinit();

    if (result == .die and result.die.kind == .out_of_memory) {
        try std.testing.expectEqual(@as(u32, 7), primary.value);
        try std.testing.expectEqual(@as(u32, 13), reserve.value);
        try std.testing.expectEqual(@as(u32, 0), audit.value);
        return error.OutOfMemory;
    }
    try std.testing.expect(result == .success);
    try std.testing.expectEqual(@as(u32, 4), result.success);
    try std.testing.expectEqual(@as(u32, 7), primary.value);
    try std.testing.expectEqual(@as(u32, 4), reserve.value);
    try std.testing.expectEqual(@as(u32, 1), audit.value);

    try std.testing.expectEqual(baseline_work, (try memory.usage(WORK)).active_allocations);
    try std.testing.expectEqual(baseline_cleanup, (try memory.usage(CLEANUP)).active_allocations);
}

pub fn main() !void {
    try check();
}

test "EX-06 captured account handles retry with fresh branch locals and rollback inside StaticBacking" {
    try check();
}
