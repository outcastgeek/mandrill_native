//! EX-02: reserve inventory from a fixed `SlotPool`, retain earlier totals, choose
//! shipping, and apply loyalty credits before returning an order total.
//! Zero OS heap, zero ambient allocators, 100% comptime-derived budgets.
const std = @import("std");
const fx = @import("effect");
const mem = fx.memory;

const META: mem.RegionId = mem.RegionId.named("metadata");
const POOLS: mem.RegionId = mem.RegionId.named("pools");
const WORK: mem.RegionId = mem.RegionId.named("work_frames");
const CLEANUP: mem.RegionId = mem.RegionId.named("cleanup_frames");
const CONTROL: fx.io.IoDomainId = fx.io.IoDomainId.named("control");

const PARTITION_COUNT: usize = 4;
const CAPACITY: usize = 1;
const MAX_LINES: usize = 3;

const Error = enum { unavailable };

const Reservation = struct {
    order: u32,
    amount: u32,
};

const ReservationPool = mem.SlotPool(Reservation);
const ReservationLease = ReservationPool.Lease;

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
    reservations: ReservationPool,
    frames: mem.RunFrames,
    acquired: *usize,
    released: *usize,
};

const Number = fx.Effect(u32, Error, Environment);

const OrderInput = struct {
    order: u32,
    lines: [MAX_LINES]u32,
    line_count: usize,
    expedited: bool,
    credits: u32,
};

const WorkFrame = struct {
    order: u32,
    subtotal: u32,
    shipping: u32,
    remaining: u32,
    total: u32,
};

const META_BYTES = mem.demand.partitionBytes(true, PARTITION_COUNT, &.{});
const POOL_BYTES = mem.demand.partitionBytes(false, PARTITION_COUNT, &.{
    ReservationPool.storageSpec(CAPACITY),
});
const WORK_BYTES = mem.demand.partitionBytes(false, PARTITION_COUNT, &.{
    mem.FramePool(.work).storageSpec(CAPACITY + 4, @max(@sizeOf(WorkFrame), 1024), @max(@alignOf(WorkFrame), 16)),
    mem.AllocationSpec.slice(u8, 4096, 16),
});
const CLEANUP_BYTES = mem.demand.partitionBytes(false, PARTITION_COUNT, &.{
    mem.FramePool(.cleanup).storageSpec(CAPACITY + 4, @max(@sizeOf(WorkFrame), 1024), @max(@alignOf(WorkFrame), 16)),
    mem.AllocationSpec.slice(u8, 4096, 16),
    PrepIo.headerAllocationSpec(),
    PrepIo.taskPoolAllocationSpec(CONTROL),
});
const TOTAL_BYTES = mem.demand.sumBytes(&.{ META_BYTES, POOL_BYTES, WORK_BYTES, CLEANUP_BYTES });

const memory_plan = mem.comptimePlan(PARTITION_COUNT, .{
    .total = mem.Bytes.new(TOTAL_BYTES),
    .policy = .bounded_allocation,
    .metadata_region = META,
    .partitions = .{
        .{ .id = META, .capacity = mem.Bytes.new(META_BYTES) },
        .{ .id = POOLS, .capacity = mem.Bytes.new(POOL_BYTES) },
        .{ .id = WORK, .capacity = mem.Bytes.new(WORK_BYTES) },
        .{ .id = CLEANUP, .capacity = mem.Bytes.new(CLEANUP_BYTES) },
    },
});

var static_backing: mem.StaticBacking(PARTITION_COUNT, memory_plan) = .{};

const Steps = struct {
    fn subtotal(input: *const OrderInput) u32 {
        var total: u32 = 0;
        for (input.lines[0..input.line_count]) |price| total += price;
        return total;
    }

    fn reserve(input: *const OrderInput, amount: u32, env: *const Environment) fx.Exit(ReservationLease, Error) {
        var slot = env.reservations.tryCheckout() catch return .{ .fail = .unavailable };
        slot.valuePtr().* = .{ .order = input.order, .amount = amount };
        env.acquired.* += 1;
        return .{ .success = slot };
    }

    fn release(slot: ReservationLease, env: *const Environment) void {
        var owned = slot;
        owned.release();
        env.released.* += 1;
    }

    fn shippingFor(input: *const OrderInput, amount: u32) u32 {
        if (amount == 0) return 0;
        return if (input.expedited) 8 else 3;
    }

    fn evaluate(input: *const OrderInput, env: *const Environment) fx.Exit(u32, Error) {
        const sub = subtotal(input);
        const reserved = reserve(input, sub, env);
        const slot = switch (reserved) {
            .success => |s| s,
            .fail => |e| return .{ .fail = e },
            .die => |d| return .{ .die = d },
            .interrupted => return .interrupted,
            .finalization_failed => |f| return .{ .finalization_failed = f },
        };
        defer release(slot, env);

        const rec = slot.valueConstPtr();
        std.debug.assert(rec.order == input.order and rec.amount == sub);

        const shipping = shippingFor(input, sub);
        if (sub == 0) return .{ .success = shipping };

        var remaining = input.credits;
        var total = sub + shipping;
        while (remaining > 0 and total > 0) {
            std.debug.assert(rec.amount <= total + remaining + 8);
            total -= 1;
            remaining -= 1;
        }
        return .{ .success = total };
    }
};

/// Build a lazy order Effect capturing `input` into `env.memory` (or borrowing
/// statically) while reserving and releasing inventory strictly via `ReservationPool`.
pub fn order(env: *const Environment, input: OrderInput) Number {
    return fx.dsl.outcomeCaptured(Error, env, input, Steps.evaluate);
}

fn check() !void {
    var preparing = try mem.PreparingMemory.prepareBorrowed(PARTITION_COUNT, memory_plan, static_backing.slice());
    var preparing_io = try PrepIo.prepare(&preparing, .{});

    const reservations = try preparing.slots(Reservation, POOLS, CAPACITY, {}, struct {
        fn init(_: void, _: usize) mem.MemoryError!Reservation {
            return .{ .order = 0, .amount = 0 };
        }
    }.init);
    const work_frames = try preparing.workFrames(WORK, CAPACITY + 4, @max(@sizeOf(WorkFrame), 1024), @max(@alignOf(WorkFrame), 16));
    const cleanup_frames = try preparing.cleanupFrames(CLEANUP, CAPACITY + 4, @max(@sizeOf(WorkFrame), 1024), @max(@alignOf(WorkFrame), 16));
    const run_frames: mem.RunFrames = .{ .work = work_frames, .cleanup = cleanup_frames };

    var io_topology = preparing_io.seal();
    defer io_topology.deinit();
    var memory = preparing.seal();
    defer memory.release();

    const baseline_work = (try memory.usage(WORK)).active_allocations;
    const baseline_cleanup = (try memory.usage(CLEANUP)).active_allocations;

    for ([_]bool{ false, true }) |empty| {
        for ([_]bool{ false, true }) |expedited| {
            var acquired: usize = 0;
            var released: usize = 0;
            const env: Environment = .{
                .memory = memory,
                .io = io_topology,
                .work_region = WORK,
                .cleanup_region = CLEANUP,
                .reservations = reservations,
                .frames = run_frames,
                .acquired = &acquired,
                .released = &released,
            };
            const input: OrderInput = .{
                .order = 42,
                .lines = if (empty) .{ 0, 0, 0 } else .{ 10, 20, 7 },
                .line_count = if (empty) 0 else MAX_LINES,
                .expedited = expedited,
                .credits = 4,
            };
            var description = order(&env, input);
            var result = fx.runFramed(&env, description, run_frames, null);
            description.deinit();
            defer result.deinit();

            try std.testing.expectEqual(acquired, released);
            try std.testing.expectEqual(@as(usize, 0), reservations.usage().active);
            try std.testing.expect(result == .success);
            try std.testing.expectEqual(@as(u32, if (empty) 0 else if (expedited) 41 else 36), result.success);
            try std.testing.expectEqual(@as(usize, 1), acquired);
        }
    }

    try std.testing.expectEqual(baseline_work, (try memory.usage(WORK)).active_allocations);
    try std.testing.expectEqual(baseline_cleanup, (try memory.usage(CLEANUP)).active_allocations);
}

pub fn main() !void {
    try check();
}

test "EX-02 structured order reserves from SlotPool and returns all allocations to baseline" {
    try check();
}
