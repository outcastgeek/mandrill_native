//! EX-07: a price total tracks only the selected price source. Nested helpers
//! contribute reads to one evaluation and a failed refresh preserves its graph.
//! Runs strictly on `R.memory` (`comptimePlan` + `StaticBacking`) and `IoTopology`.
const std = @import("std");
const fx = @import("effect");
const mem = fx.memory;

const META: mem.RegionId = mem.RegionId.named("metadata");
const WORK: mem.RegionId = mem.RegionId.named("work_frames");
const CLEANUP: mem.RegionId = mem.RegionId.named("cleanup_frames");
const CONTROL: fx.io.IoDomainId = fx.io.IoDomainId.named("control");

const PARTITION_COUNT: usize = 3;
const CAPACITY: usize = 1;

const Error = enum { unavailable, registry };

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

pub const R = struct {
    memory: mem.Memory,
    io: IoTopo,
    work_region: mem.RegionId,
    cleanup_region: mem.RegionId,
    frames: mem.RunFrames,
    registry: *fx.AtomRegistry(CONTROL),
    owner: []const u8,
    selection: []const u8,
    retail: []const u8,
    wholesale: []const u8,
    bulk: bool,
    fail: bool = false,
};

const A = fx.AtomProgram;

const WorkFrame = struct {
    selected: bool,
    price: u32,
};

const META_BYTES = mem.demand.partitionBytes(true, PARTITION_COUNT, &.{});
const WORK_BYTES = mem.demand.partitionBytes(false, PARTITION_COUNT, &.{
    mem.FramePool(.work).storageSpec(16, @max(@sizeOf(WorkFrame), 2048), @max(@alignOf(WorkFrame), 16)),
    mem.AllocationSpec.slice(u8, 32768, 16),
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

const Roles = struct {
    const owner = fx.dsl.env.field(R, "owner");
    const selection = fx.dsl.env.field(R, "selection");
    const retail = fx.dsl.env.field(R, "retail");
    const wholesale = fx.dsl.env.field(R, "wholesale");
    const registry = fx.dsl.env.field(R, "registry");

    fn choose(env: *const R) fx.Effect(bool, Error, R) {
        return fx.Effect(bool, Error, R).succeed(env.bulk);
    }

    fn regular(_: *const R) fx.Effect(u32, Error, R) {
        return fx.Effect(u32, Error, R).succeed(12);
    }

    fn discounted(env: *const R) fx.Effect(u32, Error, R) {
        return if (env.fail) fx.Effect(u32, Error, R).fail(.unavailable) else fx.Effect(u32, Error, R).succeed(9);
    }

    fn errorMap(_: fx.AtomRegistryError) Error {
        return .registry;
    }

    fn tax(value: u32) u32 {
        return value + 2;
    }

    const selector = fx.Atom(bool, Error, R).readOnly("bulk", 1, selection, &.{}, choose);
    const regular_price = fx.Atom(u32, Error, R).readOnly("retail", 1, retail, &.{}, regular);
    const bulk_price = fx.Atom(u32, Error, R).readOnly("wholesale", 1, wholesale, &.{}, discounted);
    const total = fx.Atom(u32, Error, R).readOnly("total", 1, owner, &.{}, regular);

    fn retailTotal() @TypeOf(A.map(A.read(regular_price), tax)) {
        return A.map(A.read(regular_price), tax);
    }

    fn bulkTotal() @TypeOf(A.map(A.read(bulk_price), tax)) {
        return A.map(A.read(bulk_price), tax);
    }

    const body = A.branch(A.read(selector), bulkTotal(), retailTotal());
};

pub fn price() fx.Effect(A.Published(u32), Error, R) {
    return A.evaluate(Roles.total, Roles.body, Roles.registry, Roles.errorMap);
}

fn key(env: *const R, name: []const u8) !fx.OwnedSlice(u8) {
    const alloc = try env.memory.allocator(env.work_region);
    const result = fx.PrimaryKey.encodeDirect(alloc, "price", &.{.{ .text = name }});
    if (result != .success) return error.OutOfMemory;
    return result.success;
}

fn check() !void {
    var preparing = try mem.PreparingMemory.prepareBorrowed(PARTITION_COUNT, memory_plan, static_backing.slice());
    var preparing_io = try PrepIo.prepare(&preparing, .{});

    const work_frames = try preparing.workFrames(WORK, 16, @max(@sizeOf(WorkFrame), 2048), @max(@alignOf(WorkFrame), 16));
    const cleanup_frames = try preparing.cleanupFrames(CLEANUP, 16, @max(@sizeOf(WorkFrame), 2048), @max(@alignOf(WorkFrame), 16));
    const run_frames: mem.RunFrames = .{ .work = work_frames, .cleanup = cleanup_frames };

    var io_topology = preparing_io.seal();
    defer io_topology.deinit();
    var memory = preparing.seal();
    defer memory.release();

    const baseline_work = (try memory.usage(WORK)).active_allocations;
    const baseline_cleanup = (try memory.usage(CLEANUP)).active_allocations;

    {
        const bootstrap_env: R = .{
            .memory = memory,
            .io = io_topology,
            .work_region = WORK,
            .cleanup_region = CLEANUP,
            .frames = run_frames,
            .registry = undefined,
            .owner = &.{},
            .selection = &.{},
            .retail = &.{},
            .wholesale = &.{},
            .bulk = false,
        };

        var owner = try key(&bootstrap_env, "total");
        defer owner.deinit();
        var selector = try key(&bootstrap_env, "bulk");
        defer selector.deinit();
        var retail = try key(&bootstrap_env, "retail");
        defer retail.deinit();
        var wholesale = try key(&bootstrap_env, "wholesale");
        defer wholesale.deinit();

        var made = fx.AtomRegistry(CONTROL).create(&bootstrap_env, .{ .max_nodes = 8, .max_dependencies_per_node = 4 }, 8, 8);
        if (made != .success) {
            made.deinit();
            return error.OutOfMemory;
        }
        const registry = made.success;
        defer registry.deinit();

        var env: R = .{
            .memory = memory,
            .io = io_topology,
            .work_region = WORK,
            .cleanup_region = CLEANUP,
            .frames = run_frames,
            .registry = registry,
            .owner = owner.items,
            .selection = selector.items,
            .retail = retail.items,
            .wholesale = wholesale.items,
            .bulk = false,
        };

        const description = comptime price();
        var first = fx.runFramed(&env, description, run_frames, null);
        defer first.deinit();
        try std.testing.expect(first == .success and first.success.value.current == 14);

        env.bulk = true;
        var second = fx.runFramed(&env, description, run_frames, null);
        defer second.deinit();
        try std.testing.expect(second == .success and second.success.value.current == 11);

        var old = registry.graph.dependents(retail.items);
        defer old.deinit();
        var current = registry.graph.dependents(wholesale.items);
        defer current.deinit();
        try std.testing.expectEqual(@as(usize, 0), old.success.items.len);
        try std.testing.expectEqual(@as(usize, 1), current.success.items.len);

        const generation = registry.graph.generation;
        env.fail = true;
        var failed = fx.runFramed(&env, description, run_frames, null);
        defer failed.deinit();
        try std.testing.expect(failed == .fail and failed.fail == .unavailable);
        try std.testing.expectEqual(generation, registry.graph.generation);
    }

    try std.testing.expectEqual(baseline_work, (try memory.usage(WORK)).active_allocations);
    try std.testing.expectEqual(baseline_cleanup, (try memory.usage(CLEANUP)).active_allocations);
}

pub fn main() !void {
    try check();
}

test "EX-07 nested branch-sensitive tracked prices execute inside StaticBacking" {
    try check();
}
