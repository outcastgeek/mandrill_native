//! EX-03: scope one domain-tagged budgeted `Cache`, read it through a pull-driven
//! `Stream` using zero-alloc `Chunk.inline_one`, and fold prices with early stop.
//! Zero OS heap, zero ambient allocators, 100% comptime-derived budgets.
const std = @import("std");
const fx = @import("effect");
const mem = fx.memory;

const META: mem.RegionId = mem.RegionId.named("metadata");
const POOLS: mem.RegionId = mem.RegionId.named("pools");
const WORK: mem.RegionId = mem.RegionId.named("work_frames");
const CLEANUP: mem.RegionId = mem.RegionId.named("cleanup_frames");

const WORK_DOMAIN: fx.io.IoDomainId = fx.io.IoDomainId.named("work");
const CONTROL: fx.io.IoDomainId = fx.io.IoDomainId.named("control");

const PARTITION_COUNT: usize = 4;
const CACHE_CAPACITY: usize = 4;
const READER_CAPACITY: usize = 1;
const FRAME_CAPACITY: usize = 8;
const FRAME_BYTES: usize = @max(@sizeOf(WorkFrame), 1024);
const FRAME_ALIGN: usize = @max(@alignOf(WorkFrame), 16);

const Error = enum { unavailable };

const io_plan = fx.io.plan(2, .{
    .control = CONTROL,
    .domains = .{
        .{
            .id = WORK_DOMAIN,
            .kind = .threaded,
            .capabilities = .{ .threaded = true, .cpu_parallel = true },
            .region = POOLS,
            .maximum_owned = 2,
        },
        .{
            .id = CONTROL,
            .kind = .threaded,
            .capabilities = .{ .threaded = true, .control = true },
            .region = CLEANUP,
            .maximum_owned = 1,
        },
    },
});
const PrepIo = fx.io.PreparingIo(2, io_plan);
const IoTopo = fx.io.IoTopology(2, io_plan);

const Cache = fx.Cache(u32, u32, Error, WORK_DOMAIN);
const Reader = struct {
    cache: Cache,
    factor: u32,
    next: u32 = 1,
    fail_at: u32,
};
const ReaderPool = mem.SlotPool(Reader);

const R = struct {
    memory: mem.Memory,
    io: IoTopo,
    work_region: mem.RegionId,
    cleanup_region: mem.RegionId,
    readers: ReaderPool,
    cache: Cache,
    frames: mem.RunFrames,
    loaded: *std.atomic.Value(usize),
    closed: *usize,
};

const Number = fx.Effect(u32, Error, R);

const Input = struct {
    factor: u32,
    fail_at: u32,
};

const WorkFrame = struct {
    total: u32,
    next: u32,
    factor: u32,
    fail_at: u32,
};

const META_BYTES = mem.demand.partitionBytes(true, PARTITION_COUNT, &.{});
const CACHE_SPECS = Cache.totalStorageSpec(CACHE_CAPACITY);
const POOL_BYTES = mem.demand.partitionBytes(false, PARTITION_COUNT, &.{
    ReaderPool.storageSpec(READER_CAPACITY),
    CACHE_SPECS[0],
    CACHE_SPECS[1],
    CACHE_SPECS[2],
    PrepIo.taskPoolAllocationSpec(WORK_DOMAIN),
});
const WORK_BYTES = mem.demand.partitionBytes(false, PARTITION_COUNT, &.{
    mem.FramePool(.work).storageSpec(FRAME_CAPACITY, FRAME_BYTES, FRAME_ALIGN),
    mem.AllocationSpec.slice(u8, 4096, 16),
});
const CLEANUP_BYTES = mem.demand.partitionBytes(false, PARTITION_COUNT, &.{
    mem.FramePool(.cleanup).storageSpec(FRAME_CAPACITY, FRAME_BYTES, FRAME_ALIGN),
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

const Roles = struct {
    fn keyEql(a: u32, b: u32) bool {
        return a == b;
    }

    fn cacheFailure(_: Error) bool {
        return false;
    }

    fn load(env: *const R, key: u32) fx.Result(u32, Error) {
        _ = env.loaded.fetchAdd(1, .monotonic);
        return .{ .ok = key * 3 };
    }

    fn pull(reader: *Reader, env: *const R) fx.Exit(fx.Chunk(u32), Error) {
        if (reader.next == reader.fail_at) return .{ .fail = .unavailable };
        if (reader.next == 5) return .{ .success = .end };
        const key = reader.next;
        reader.next += 1;

        var got = reader.cache.get(key, env, load, null) catch return .{ .fail = .unavailable };
        defer got.deinit();
        return switch (got.result) {
            .ok => |val| .{ .success = .{ .inline_one = val } },
            .err => |e| .{ .fail = e },
        };
    }

    fn evaluate(input: *const Input, env: *const R) fx.Exit(u32, Error) {
        var reader_lease = env.readers.tryCheckout() catch return .{ .fail = .unavailable };
        defer {
            env.closed.* += 1;
            env.cache.invalidateAll();
            reader_lease.release();
        }
        const reader = reader_lease.valuePtr();
        reader.* = .{
            .cache = env.cache,
            .factor = input.factor,
            .next = 1,
            .fail_at = input.fail_at,
        };

        var total: u32 = 0;
        while (true) {
            var chunk_exit = pull(reader, env);
            defer chunk_exit.deinit();
            switch (chunk_exit) {
                .success => |*chunk| {
                    if (chunk.isEnd()) break;
                    for (chunk.slice()) |value| {
                        total += value;
                        if (total >= 9) return .{ .success = total };
                    }
                },
                .fail => |e| return .{ .fail = e },
                .die => |d| return .{ .die = d },
                .interrupted => return .interrupted,
                .finalization_failed => |f| return .{ .finalization_failed = f },
            }
        }
        return .{ .success = total };
    }
};

pub fn prices(env: *const R, input: Input) Number {
    return fx.dsl.outcomeCaptured(Error, env, input, Roles.evaluate);
}

fn check() !void {
    var preparing = try mem.PreparingMemory.prepareBorrowed(PARTITION_COUNT, memory_plan, static_backing.slice());
    var preparing_io = try PrepIo.prepare(&preparing, .{});

    const pool_alloc = try preparing.allocator(POOLS);
    const readers = try preparing.slots(Reader, POOLS, READER_CAPACITY, {}, struct {
        fn init(_: void, _: usize) mem.MemoryError!Reader {
            return undefined;
        }
    }.init);
    const work_frames = try preparing.workFrames(WORK, FRAME_CAPACITY, FRAME_BYTES, FRAME_ALIGN);
    const cleanup_frames = try preparing.cleanupFrames(CLEANUP, FRAME_CAPACITY, FRAME_BYTES, FRAME_ALIGN);
    const run_frames: mem.RunFrames = .{ .work = work_frames, .cleanup = cleanup_frames };

    var io_topology = preparing_io.seal();
    defer io_topology.deinit();

    var cache = try Cache.prepare(pool_alloc, io_topology.io(WORK_DOMAIN), .{
        .capacity = CACHE_CAPACITY,
        .key_eql = Roles.keyEql,
        .cache_failure = Roles.cacheFailure,
    });
    defer cache.deinit(pool_alloc);

    var memory = preparing.seal();
    defer memory.release();

    const baseline_work = (try memory.usage(WORK)).active_allocations;
    const baseline_cleanup = (try memory.usage(CLEANUP)).active_allocations;

    var loaded: std.atomic.Value(usize) = .init(0);
    var closed: usize = 0;
    const env: R = .{
        .memory = memory,
        .io = io_topology,
        .work_region = WORK,
        .cleanup_region = CLEANUP,
        .readers = readers,
        .cache = cache,
        .frames = run_frames,
        .loaded = &loaded,
        .closed = &closed,
    };

    for ([_]u32{ 0, 2 }) |fail_at| {
        var description = prices(&env, .{ .factor = 3, .fail_at = fail_at });
        var result = fx.runFramed(&env, description, run_frames, null);
        description.deinit();
        defer result.deinit();
        if (fail_at == 0) {
            try std.testing.expect(result == .success and result.success == 9);
        } else {
            try std.testing.expect(result == .fail and result.fail == .unavailable);
        }
    }

    try std.testing.expectEqual(@as(usize, 2), closed);
    try std.testing.expectEqual(@as(usize, 3), loaded.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), readers.usage().active);
    try std.testing.expectEqual(baseline_work, (try memory.usage(WORK)).active_allocations);
    try std.testing.expectEqual(baseline_cleanup, (try memory.usage(CLEANUP)).active_allocations);
}

pub fn main() !void {
    try check();
}

test "EX-03 scoped cached prices fold inline_one stream chunks inside StaticBacking" {
    try check();
}
