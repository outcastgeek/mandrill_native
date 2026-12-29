//! EX-01: native file I/O, CPU parsing, mixed-domain lookups across segmented
//! `IoTopology` (`io`, `cpu`, `blocking`, `control`), and save — strictly inside
//! comptime-budgeted `StaticBacking` with zero OS heap allocations.
const std = @import("std");
const fx = @import("effect");
const mem = fx.memory;

const META: mem.RegionId = mem.RegionId.named("metadata");
const POOLS: mem.RegionId = mem.RegionId.named("pools");
const WORK: mem.RegionId = mem.RegionId.named("work_frames");
const CLEANUP: mem.RegionId = mem.RegionId.named("cleanup_frames");
const OUTPUTS: mem.RegionId = mem.RegionId.named("outputs");

const EVENTED: fx.io.IoDomainId = fx.io.IoDomainId.named("evented");
const CPU: fx.io.IoDomainId = fx.io.IoDomainId.named("cpu");
const BLOCKING: fx.io.IoDomainId = fx.io.IoDomainId.named("blocking");
const CONTROL: fx.io.IoDomainId = fx.io.IoDomainId.named("control");

const PARTITION_COUNT: usize = 5;
const CAPACITY: usize = 4;
const REQUEST_BUF_BYTES: usize = 256;

const Error = enum { io, malformed, capacity };
const Row = struct {
    value: u32,
    kind: enum { io, cpu, blocking },
};
const ParsedRows = struct {
    items: [3]Row,
};
const LookupFrame = struct {
    rows: [3]Row,
    totals: [3]u32,
};

const io_plan = fx.io.plan(4, .{
    .control = CONTROL,
    .domains = .{
        .{
            .id = EVENTED,
            .kind = .custom,
            .capabilities = .{ .evented = true },
            .region = POOLS,
            .maximum_owned = CAPACITY,
        },
        .{
            .id = CPU,
            .kind = .threaded,
            .capabilities = .{ .threaded = true, .cpu_parallel = true },
            .region = POOLS,
            .maximum_owned = 2,
        },
        .{
            .id = BLOCKING,
            .kind = .threaded,
            .capabilities = .{ .threaded = true, .blocking_safe = true },
            .region = POOLS,
            .maximum_owned = 2,
        },
        .{
            .id = CONTROL,
            .kind = .threaded,
            .capabilities = .{ .threaded = true, .control = true },
            .region = CLEANUP,
            .maximum_owned = 2,
        },
    },
});
const PrepIo = fx.io.PreparingIo(4, io_plan);
const IoTopo = fx.io.IoTopology(4, io_plan);

const R = struct {
    memory: mem.Memory,
    io: IoTopo,
    work_region: mem.RegionId,
    cleanup_region: mem.RegionId,
    buffers: mem.BufferPool,
    frames: mem.RunFrames,
    dir: std.Io.Dir,
};

const Number = fx.Effect(u32, Error, R);

const META_BYTES = mem.demand.partitionBytes(true, PARTITION_COUNT, &.{});
const POOL_BYTES = mem.demand.partitionBytes(false, PARTITION_COUNT, &.{
    PrepIo.taskPoolAllocationSpec(EVENTED),
    PrepIo.taskPoolAllocationSpec(CPU),
    PrepIo.taskPoolAllocationSpec(BLOCKING),
});
const WORK_BYTES = mem.demand.partitionBytes(false, PARTITION_COUNT, &.{
    mem.FramePool(.work).storageSpec(CAPACITY + 4, @max(@sizeOf(LookupFrame), 1024), @max(@alignOf(LookupFrame), 16)),
    mem.AllocationSpec.slice(u8, 8192, 16),
});
const CLEANUP_BYTES = mem.demand.partitionBytes(false, PARTITION_COUNT, &.{
    mem.FramePool(.cleanup).storageSpec(CAPACITY + 4, @max(@sizeOf(LookupFrame), 1024), @max(@alignOf(LookupFrame), 16)),
    mem.AllocationSpec.slice(u8, 4096, 16),
    PrepIo.headerAllocationSpec(),
    PrepIo.taskPoolAllocationSpec(CONTROL),
});
const OUTPUT_BYTES = mem.demand.partitionBytes(false, PARTITION_COUNT, &.{
    mem.SlotPool(mem.Buffer).storageSpec(CAPACITY),
    mem.AllocationSpec.slice(u8, CAPACITY * REQUEST_BUF_BYTES, 1),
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

const Roles = struct {
    fn readRequest(env: *const R) fx.Exit(mem.BufferLease, Error) {
        const blocking_io = env.io.io(BLOCKING);
        var buf_lease = env.buffers.checkout() catch return .{ .fail = .capacity };
        var guard = fx.dsl.memory.dropGuard(&buf_lease);
        defer guard.deinit();

        var raw: [REQUEST_BUF_BYTES]u8 = undefined;
        const data = env.dir.readFile(blocking_io, "request", &raw) catch return .{ .fail = .io };
        buf_lease.append(data) catch return .{ .fail = .capacity };

        guard.disarm();
        return .{ .success = buf_lease };
    }

    fn parseRows(bytes: []const u8) fx.Exit(ParsedRows, Error) {
        var tokens = std.mem.splitScalar(u8, bytes, ',');
        var rows: [3]Row = undefined;
        for (&rows, 0..) |*row, index| {
            const tok = tokens.next() orelse return .{ .fail = .malformed };
            row.* = .{
                .value = std.fmt.parseInt(u32, tok, 10) catch return .{ .fail = .malformed },
                .kind = switch (index) {
                    0 => .io,
                    1 => .cpu,
                    else => .blocking,
                },
            };
        }
        if (tokens.next() != null) return .{ .fail = .malformed };
        return .{ .success = .{ .items = rows } };
    }

    fn ioLookup(row: Row, env: *const R) fx.Exit(u32, Error) {
        const blocking_io = env.io.io(BLOCKING);
        var buffer: [32]u8 = undefined;
        const bytes = env.dir.readFile(blocking_io, "lookup", &buffer) catch return .{ .fail = .io };
        const parsed = std.fmt.parseInt(u32, bytes, 10) catch return .{ .fail = .malformed };
        return .{ .success = row.value + parsed };
    }

    fn cpuLookup(row: Row) fx.Exit(u32, Error) {
        return .{ .success = row.value * 2 };
    }

    fn blockingLookup(row: Row, env: *const R) fx.Exit(u32, Error) {
        const blocking_io = env.io.io(BLOCKING);
        var file = env.dir.openFile(blocking_io, "lookup", .{}) catch return .{ .fail = .io };
        defer file.close(blocking_io);
        var buffer: [32]u8 = undefined;
        const len = file.readPositionalAll(blocking_io, &buffer, 0) catch return .{ .fail = .io };
        const parsed = std.fmt.parseInt(u32, buffer[0..len], 10) catch return .{ .fail = .malformed };
        return .{ .success = row.value + parsed };
    }

    fn runPipeline(env: *const R) fx.Exit(u32, Error) {
        const fetched = readRequest(env);
        var buf_lease = switch (fetched) {
            .success => |b| b,
            .fail => |e| return .{ .fail = e },
            .die => |d| return .{ .die = d },
            .interrupted => return .interrupted,
            .finalization_failed => |f| return .{ .finalization_failed = f },
        };
        defer buf_lease.release();

        const parsed = parseRows(buf_lease.asSlice());
        const rows = switch (parsed) {
            .success => |r| r.items,
            .fail => |e| return .{ .fail = e },
            .die => |d| return .{ .die = d },
            .interrupted => return .interrupted,
            .finalization_failed => |f| return .{ .finalization_failed = f },
        };

        var total: u32 = 0;
        for (rows) |row| {
            const out = switch (row.kind) {
                .io => ioLookup(row, env),
                .cpu => cpuLookup(row),
                .blocking => blockingLookup(row, env),
            };
            switch (out) {
                .success => |v| total += v,
                .fail => |e| return .{ .fail = e },
                .die => |d| return .{ .die = d },
                .interrupted => return .interrupted,
                .finalization_failed => |f| return .{ .finalization_failed = f },
            }
        }

        const blocking_io = env.io.io(BLOCKING);
        var out_buf: [32]u8 = undefined;
        const encoded = std.fmt.bufPrint(&out_buf, "{d}", .{total}) catch return .{ .fail = .malformed };
        env.dir.writeFile(blocking_io, .{ .sub_path = "saved", .data = encoded }) catch return .{ .fail = .io };
        return .{ .success = total };
    }
};

pub const process: Number = fx.dsl.io.onBlocking(BLOCKING, u32, Error, R, Roles.runPipeline);

fn check(dir_opt: ?std.Io.Dir) !void {
    var preparing = try mem.PreparingMemory.prepareBorrowed(PARTITION_COUNT, memory_plan, static_backing.slice());
    // On Zig 0.17.1 where stdlib `std.Io.Evented` is unavailable, this consumer
    // explicitly chooses a single-threaded `std.Io` backend for the `EVENTED` `.custom` domain.
    var evented_io = std.Io.Threaded.init_single_threaded;
    const custom_ios = [_]fx.io.CustomIoBinding{
        .{ .id = EVENTED, .io = evented_io.io() },
    };
    var preparing_io = try PrepIo.prepare(&preparing, &custom_ios);

    const buffers = try preparing.buffers(OUTPUTS, CAPACITY, REQUEST_BUF_BYTES);
    const work_frames = try preparing.workFrames(WORK, CAPACITY + 4, @max(@sizeOf(LookupFrame), 1024), @max(@alignOf(LookupFrame), 16));
    const cleanup_frames = try preparing.cleanupFrames(CLEANUP, CAPACITY + 4, @max(@sizeOf(LookupFrame), 1024), @max(@alignOf(LookupFrame), 16));
    const run_frames: mem.RunFrames = .{ .work = work_frames, .cleanup = cleanup_frames };

    var io_topology = preparing_io.seal();
    defer io_topology.deinit();
    var memory = preparing.seal();
    defer memory.release();

    const blocking_io = io_topology.io(BLOCKING);
    const own_dir = dir_opt == null;
    const dir = dir_opt orelse try std.Io.Dir.cwd().createDirPathOpen(blocking_io, "zig-out/dsl-example-io", .{});
    defer if (own_dir) {
        var mutable = dir;
        mutable.close(blocking_io);
    };

    try dir.writeFile(blocking_io, .{ .sub_path = "request", .data = "3,4,5" });
    try dir.writeFile(blocking_io, .{ .sub_path = "lookup", .data = "10" });

    const baseline_work = (try memory.usage(WORK)).active_allocations;
    const baseline_cleanup = (try memory.usage(CLEANUP)).active_allocations;
    const baseline_outputs = (try memory.usage(OUTPUTS)).active_allocations;

    const env: R = .{
        .memory = memory,
        .io = io_topology,
        .work_region = WORK,
        .cleanup_region = CLEANUP,
        .buffers = buffers,
        .frames = run_frames,
        .dir = dir,
    };

    var result = fx.runFramed(&env, process, run_frames, null);
    defer result.deinit();

    switch (result) {
        .success => |value| try std.testing.expectEqual(@as(u32, 36), value),
        .fail => return error.BusinessFailure,
        .die => return error.Defect,
        .interrupted => return error.Interrupted,
        .finalization_failed => return error.CleanupFailure,
    }

    var buffer: [32]u8 = undefined;
    try std.testing.expectEqualStrings("36", try dir.readFile(blocking_io, "saved", &buffer));
    try std.testing.expectEqual(@as(usize, 0), env.buffers.usage().active);
    try std.testing.expectEqual(baseline_work, (try memory.usage(WORK)).active_allocations);
    try std.testing.expectEqual(baseline_cleanup, (try memory.usage(CLEANUP)).active_allocations);
    try std.testing.expectEqual(baseline_outputs, (try memory.usage(OUTPUTS)).active_allocations);
}

pub fn main() !void {
    try check(null);
}

test "EX-01 native I/O CPU parse mixed-domain lookups and save execute inside StaticBacking" {
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    try check(temporary.dir);
}
