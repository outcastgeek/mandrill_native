//! Flagship zero-OS-heap example: compute a bounded cafe receipt using 100%
//! comptime-derived partition budgets (`mem.demand.partitionBytes`), `StaticBacking`,
//! segmented `IoTopology` (`network`, `cpu`, `control`), role-separated `RunFrames`,
//! `RunArenaPool`, `CleanupPool`, and atomic `Admission`.
//!
//! Zero magic cushions, zero ambient allocators, and baseline allocation counts
//! are verified across every partition on exit.
const std = @import("std");
const fx = @import("effect");
const mem = fx.memory;

const METADATA: mem.RegionId = mem.RegionId.named("metadata");
const POOLS: mem.RegionId = mem.RegionId.named("pools");
const WORK: mem.RegionId = mem.RegionId.named("work_frames");
const CLEANUP: mem.RegionId = mem.RegionId.named("cleanup_frames");
const OUTPUTS: mem.RegionId = mem.RegionId.named("outputs");

const NETWORK: fx.io.IoDomainId = fx.io.IoDomainId.named("network");
const CPU: fx.io.IoDomainId = fx.io.IoDomainId.named("cpu");
const CONTROL: fx.io.IoDomainId = fx.io.IoDomainId.named("control");

// Consumer application policy inputs (explicit business choices, NOT library defaults).
const PARTITION_COUNT: usize = 5;
const CAPACITY: usize = 2;
const RECEIPT_TEXT_BYTES: usize = 1024;
const CLEANUP_RETAINED_ENTRIES: usize = 4;
const SCRATCH_BYTES_PER_RUN: usize = 0;

const ReceiptError = enum { capacity, outcome, io, format };
const AdmissionType = mem.Admission(1);
const CleanupPoolType = fx.CleanupPool(ReceiptError, CLEANUP_RETAINED_ENTRIES);

const OrderLine = struct {
    sku: u16,
    price_cents: u32,
    qty: u16,
};

const ReceiptSummary = struct {
    subtotal_cents: u32,
    tax_cents: u32,
    total_cents: u32,
    line_count: usize,
};

const io_plan = fx.io.plan(3, .{
    .control = CONTROL,
    .domains = .{
        .{
            .id = NETWORK,
            .kind = .custom,
            .capabilities = .{ .evented = true },
            .region = POOLS,
            .maximum_owned = CAPACITY,
        },
        .{
            .id = CPU,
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
const PrepIo = fx.io.PreparingIo(3, io_plan);
const IoTopo = fx.io.IoTopology(3, io_plan);

const CafeEnv = struct {
    io: IoTopo,
    memory: mem.Memory,
    work_region: mem.RegionId,
    cleanup_region: mem.RegionId,
    receipts: mem.TextPool,
    frames: mem.RunFrames,
    run_arenas: mem.RunArenaPool,
    cleanup: CleanupPoolType,
    admission: AdmissionType,
    order_id: u32,
    tax_bps: u32,
    lines: [3]OrderLine,
};

const ReceiptEffect = fx.Effect(mem.TextLease, ReceiptError, CafeEnv);

const ReceiptProgram = fx.dsl.program.compile(void, ReceiptError, CafeEnv, .{
    fx.dsl.program.effect("summary", .{ .run = computeSummaryStep }),
    fx.dsl.program.native("receipt", .{ .run = formatReceiptStep }),
});

const ReceiptFrame = ReceiptProgram.Frame;

const META_BYTES = mem.demand.partitionBytes(true, PARTITION_COUNT, &.{
    AdmissionType.storageSpec(),
});

const POOL_BYTES = mem.demand.partitionBytes(false, PARTITION_COUNT, &.{
    PrepIo.taskPoolAllocationSpec(NETWORK),
    PrepIo.taskPoolAllocationSpec(CPU),
});

const WORK_BYTES = mem.demand.partitionBytes(false, PARTITION_COUNT, &.{
    mem.FramePool(.work).storageSpec(CAPACITY, @sizeOf(ReceiptFrame), @alignOf(ReceiptFrame)),
    mem.RunArenaPool.storageSpec(CAPACITY, SCRATCH_BYTES_PER_RUN),
});

const CLEANUP_BYTES = mem.demand.partitionBytes(false, PARTITION_COUNT, &.{
    mem.FramePool(.cleanup).storageSpec(CAPACITY, @sizeOf(ReceiptFrame), @alignOf(ReceiptFrame)),
    CleanupPoolType.storageSpec(CAPACITY),
    PrepIo.headerAllocationSpec(),
    PrepIo.taskPoolAllocationSpec(CONTROL),
});

const OUTPUT_BYTES = mem.demand.partitionBytes(false, PARTITION_COUNT, &.{
    mem.SlotPool(mem.Text).storageSpec(CAPACITY),
    mem.AllocationSpec.slice(u8, CAPACITY * RECEIPT_TEXT_BYTES, 1),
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
    .policy = .prepared_reuse,
    .metadata_region = METADATA,
    .partitions = .{
        .{ .id = METADATA, .capacity = mem.Bytes.new(META_BYTES) },
        .{ .id = POOLS, .capacity = mem.Bytes.new(POOL_BYTES) },
        .{ .id = WORK, .capacity = mem.Bytes.new(WORK_BYTES) },
        .{ .id = CLEANUP, .capacity = mem.Bytes.new(CLEANUP_BYTES) },
        .{ .id = OUTPUTS, .capacity = mem.Bytes.new(OUTPUT_BYTES) },
    },
});

var static_backing: mem.StaticBacking(PARTITION_COUNT, memory_plan) = .{};

fn computeTotalOnCpu(env: *const CafeEnv) fx.Exit(ReceiptSummary, ReceiptError) {
    var subtotal: u32 = 0;
    for (env.lines) |line| {
        const line_total = std.math.mul(u32, line.price_cents, line.qty) catch {
            return .{ .fail = .outcome };
        };
        subtotal = std.math.add(u32, subtotal, line_total) catch {
            return .{ .fail = .outcome };
        };
    }
    const tax_num = std.math.mul(u64, subtotal, env.tax_bps) catch {
        return .{ .fail = .outcome };
    };
    const tax: u32 = @intCast(tax_num / 10_000);
    const total = std.math.add(u32, subtotal, tax) catch {
        return .{ .fail = .outcome };
    };
    return .{
        .success = .{
            .subtotal_cents = subtotal,
            .tax_cents = tax,
            .total_cents = total,
            .line_count = env.lines.len,
        },
    };
}

fn computeSummaryStep(_: anytype) fx.Effect(ReceiptSummary, ReceiptError, CafeEnv) {
    return fx.dsl.io.onCpu(CPU, ReceiptSummary, ReceiptError, CafeEnv, computeTotalOnCpu);
}

fn formatReceiptStep(ctx: anytype) fx.Exit(mem.TextLease, ReceiptError) {
    var text = ctx.env.receipts.tryCheckout() catch return .{ .fail = .capacity };
    var guard = fx.dsl.memory.dropGuard(&text);
    defer guard.deinit();

    fx.dsl.memory.writeText(
        &text,
        "order={d} items={d} subtotal={d} tax={d} total={d}",
        .{ ctx.env.order_id, ctx.summary.line_count, ctx.summary.subtotal_cents, ctx.summary.tax_cents, ctx.summary.total_cents },
    ) catch {
        return .{ .fail = .format };
    };
    guard.disarm();
    return .{ .success = text };
}

fn check() !void {
    var preparing = try mem.PreparingMemory.prepareBorrowed(PARTITION_COUNT, memory_plan, static_backing.slice());
    // On Zig 0.17.1 where stdlib `std.Io.Evented` is unavailable, this consumer
    // explicitly chooses a single-threaded `std.Io` backend for the `NETWORK` `.custom` domain.
    var network_io = std.Io.Threaded.init_single_threaded;
    const custom_ios = [_]fx.io.CustomIoBinding{
        .{ .id = NETWORK, .io = network_io.io() },
    };
    var preparing_io = try PrepIo.prepare(&preparing, &custom_ios);

    const receipts = try preparing.texts(OUTPUTS, CAPACITY, RECEIPT_TEXT_BYTES);
    const work_frames = try preparing.workFrames(WORK, CAPACITY, @sizeOf(ReceiptFrame), @alignOf(ReceiptFrame));
    const cleanup_frames = try preparing.cleanupFrames(CLEANUP, CAPACITY, @sizeOf(ReceiptFrame), @alignOf(ReceiptFrame));
    const run_frames: mem.RunFrames = .{ .work = work_frames, .cleanup = cleanup_frames };
    const run_arenas = try preparing.runArenas(WORK, CAPACITY, SCRATCH_BYTES_PER_RUN);
    const cleanup_pool = try CleanupPoolType.prepareIn(&preparing, CLEANUP, CAPACITY);
    const admission = try AdmissionType.prepareIn(&preparing, METADATA, .{
        .{ .unit = .slots, .work = CAPACITY, .control = CAPACITY },
    });

    // Seal both authorities; execution cannot allocate beyond policy or invoke undeclared I/O domains.
    var io_topology = preparing_io.seal();
    defer io_topology.deinit();
    var memory = preparing.seal();
    defer memory.release();

    const regions = [_]mem.RegionId{ METADATA, POOLS, WORK, CLEANUP, OUTPUTS };
    var baseline: [regions.len]usize = undefined;
    for (regions, 0..) |region, idx| {
        baseline[idx] = (try memory.usage(region)).active_allocations;
    }

    const env: CafeEnv = .{
        .io = io_topology,
        .memory = memory,
        .work_region = WORK,
        .cleanup_region = CLEANUP,
        .receipts = receipts,
        .frames = run_frames,
        .run_arenas = run_arenas,
        .cleanup = cleanup_pool,
        .admission = admission,
        .order_id = 1042,
        .tax_bps = 825,
        .lines = .{
            .{ .sku = 101, .price_cents = 450, .qty = 2 },
            .{ .sku = 205, .price_cents = 375, .qty = 1 },
            .{ .sku = 309, .price_cents = 200, .qty = 3 },
        },
    };

    var ticket = try env.admission.reserve(.{1}, .{1});
    defer ticket.deinit();

    var empty_inputs: void = {};
    var exit = ReceiptProgram.runFramed(&env, &empty_inputs, run_frames);
    ticket.releaseWork();
    defer exit.deinit();

    switch (exit) {
        .success => |*leased| {
            // 2*450 + 1*375 + 3*200 = 1875; tax = 1875*825/10000 = 154; total = 2029.
            try std.testing.expectEqualStrings(
                "order=1042 items=3 subtotal=1875 tax=154 total=2029",
                leased.asStr(),
            );
        },
        .fail => return error.ReceiptFailed,
        .interrupted => return error.ReceiptInterrupted,
        .die => return error.ReceiptDefect,
        .finalization_failed => return error.ReceiptCleanupFailed,
    }

    // Release the escaping output lease before checking pool and partition baselines.
    exit.deinit();
    exit = .interrupted;
    ticket.deinit();

    try std.testing.expectEqual(@as(usize, 0), env.receipts.usage().active);
    try std.testing.expectEqual(@as(usize, 0), env.frames.work.usage().active);
    try std.testing.expectEqual(@as(usize, 0), env.frames.cleanup.usage().active);
    try std.testing.expectEqual(@as(usize, 0), env.run_arenas.usage().active);
    try std.testing.expectEqual(@as(usize, 0), env.cleanup.usage().active);
    try std.testing.expectEqual(@as(usize, 0), env.admission.usage().resources[0].work_active);
    try std.testing.expectEqual(@as(usize, 0), env.admission.usage().resources[0].control_active);

    for (regions, 0..) |region, idx| {
        try std.testing.expectEqual(baseline[idx], (try memory.usage(region)).active_allocations);
    }
}

pub fn main() !void {
    try check();
}

test "bounded_cafe_receipt executes with zero OS heap, zero cushions, and returns to baseline" {
    try check();
}
