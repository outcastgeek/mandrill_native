//! Allocation/runtime pairs use identical application work and sealed regional memory + IoTopology.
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

const R = struct {
    memory: mem.Memory,
    io: IoTopo,
    work_region: mem.RegionId = WORK,
    cleanup_region: mem.RegionId = CLEANUP,
    input: u32,
};
const P = fx.Effect(u32, void, R);

const META_BYTES = mem.demand.partitionBytes(true, 3, &.{});
const WORK_BYTES = mem.demand.partitionBytes(false, 3, &.{
    mem.AllocationSpec.of(u64, 512),
});
const CLEANUP_BYTES = mem.demand.partitionBytes(false, 3, &.{
    PrepIo.headerAllocationSpec(),
    PrepIo.taskPoolAllocationSpec(CONTROL),
    mem.AllocationSpec.of(u64, 64),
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

const tiny_work_bytes = mem.demand.partitionBytes(false, 3, &.{
    mem.AllocationSpec.of(u64, 1),
});
const tiny_total_bytes = mem.demand.sumBytes(&.{ META_BYTES, tiny_work_bytes, CLEANUP_BYTES });
const tiny_plan = mem.comptimePlan(3, .{
    .total = mem.Bytes.new(tiny_total_bytes),
    .policy = .bounded_allocation,
    .metadata_region = META,
    .partitions = .{
        .{ .id = META, .capacity = mem.Bytes.new(META_BYTES) },
        .{ .id = WORK, .capacity = mem.Bytes.new(tiny_work_bytes) },
        .{ .id = CLEANUP, .capacity = mem.Bytes.new(CLEANUP_BYTES) },
    },
});

fn require(condition: bool) void {
    if (!condition) @panic("performance fixture semantic or ownership mismatch");
}

const Mode = enum { owned_direct, owned_dsl, frame_direct, frame_dsl, stream_direct, stream_dsl, pending_direct, pending_dsl };

fn read(env: *const R) u32 {
    return env.input;
}
fn add(value: u32) u32 {
    return value +% 1;
}
fn then(value: u32) P {
    return P.succeed(add(value));
}
fn binding(_: *const R) P {
    return P.sync(read).flatMap(then);
}

const increment = .{ .increment = @as(u32, 1) };
fn captured(input: *const @TypeOf(increment), value: u32, _: *const R) P {
    return P.succeed(value +% input.increment);
}

const range_spec = fx.dsl.streams.Range(u32).init(1, 5);
const native_stream = fx.Stream(u32, void, R).fromIterable(fx.dsl.streams.Range(u32), &range_spec);
const dsl_stream = fx.dsl.streams.from(u32, void, R, fx.dsl.streams.Range(u32), &range_spec);

fn foldInit(_: *const R) u32 {
    return 0;
}
fn foldStep(state: *u32, value: *const u32, _: *const R) fx.dsl.streams.Control {
    state.* += value.*;
    return .proceed;
}
fn foldFinish(state: *u32, _: *const R) u32 {
    return state.*;
}

const FrameProgram = fx.dsl.program.compile(void, void, R, .{
    fx.dsl.program.effect("value", .{ .run = struct {
        fn run(_: anytype) P {
            return P.sync(read).flatMap(then);
        }
    }.run }),
    fx.dsl.program.native("result", .{ .run = struct {
        fn run(ctx: anytype) u32 {
            return ctx.value;
        }
    }.run }),
});
const empty_input: void = {};

fn asyncStart(env: *const R, _: ?*const fx.Cancellation) fx.Exit(u32, void) {
    return .{ .success = env.input };
}

fn make(comptime mode: Mode, env: *const R) P {
    return switch (mode) {
        .owned_direct => blk: {
            var source = P.sync(read);
            var mapped = source.mapOwned(env, add);
            break :blk mapped.flatMapCapturedOwned(env, u32, increment, captured);
        },
        .owned_dsl => blk: {
            var source = P.sync(read);
            break :blk fx.dsl.pipeline.owned(&source, env, .{ fx.dsl.pipeline.map(add), fx.dsl.pipeline.captured(increment, captured) });
        },
        .frame_direct => comptime P.deferEffect(binding),
        .frame_dsl => comptime FrameProgram.toEffect(&empty_input),
        .stream_direct => comptime fx.dsl.streams.fold(&native_stream, .{ .initialize = foldInit, .step = foldStep, .finish = foldFinish }),
        .stream_dsl => comptime fx.dsl.streams.fold(&dsl_stream, .{ .initialize = foldInit, .step = foldStep, .finish = foldFinish }),
        .pending_direct => comptime P.fromAsync(asyncStart),
        .pending_dsl => comptime fx.Dsl(void, R).async(.{ .run = asyncStart }),
    };
}

const Measurement = struct { active_after: usize, high_water_backing: usize, elapsed_ns: i96, checksum: u32 };
fn measure(comptime mode: Mode, iterations: usize) !Measurement {
    var backing: mem.StaticBacking(3, memory_plan) = .{};
    var prep = try mem.PreparingMemory.prepareBorrowed(3, memory_plan, backing.slice());
    var prep_io = try PrepIo.prepare(&prep, .{});
    var io_topo = prep_io.seal();
    defer io_topo.deinit();
    var memory = prep.seal();
    defer memory.release();

    const io = io_topo.controlIo();
    var env: R = .{ .memory = memory, .io = io_topo, .input = 17 };
    var checksum: u32 = 0;
    const started = std.Io.Timestamp.now(io, .awake);
    for (0..iterations) |_| {
        std.mem.doNotOptimizeAway(&env);
        var program = make(mode, &env);
        var result = fx.run(&env, program);
        require(result == .success);
        const expected: u32 = switch (mode) {
            .stream_direct, .stream_dsl => 10,
            .owned_direct, .owned_dsl => env.input +% 2,
            .frame_direct, .frame_dsl => env.input +% 1,
            else => env.input,
        };
        require(result.success == expected);
        checksum +%= result.success;
        env.input +%= 1;
        result.deinit();
        program.deinit();
    }
    const usage = try memory.usage(WORK);
    return .{
        .active_after = usage.active_allocations,
        .high_water_backing = usage.high_water_backing,
        .elapsed_ns = started.durationTo(std.Io.Timestamp.now(io, .awake)).nanoseconds,
        .checksum = checksum,
    };
}

pub fn main() !void {
    const iterations: usize = 1000;
    std.debug.print("{{\"iterations\":{d},\"pairs\":[", .{iterations});
    inline for (comptime std.meta.tags(Mode), 0..) |mode, index| {
        const result = try measure(mode, iterations);
        require(result.active_after == 0);
        if (index != 0) std.debug.print(",", .{});
        std.debug.print("{{\"name\":\"{s}\",\"active_after\":{d},\"high_water_backing\":{d},\"elapsed_ns\":{d},\"checksum\":{d}}}", .{ @tagName(mode), result.active_after, result.high_water_backing, result.elapsed_ns, result.checksum });
    }
    std.debug.print("]}}\n", .{});
}

test "PERF-03 PERF-05 representative direct and DSL allocation pairs execute equivalent work with complete reclamation" {
    inline for (comptime std.meta.tags(Mode)) |mode| {
        const result = try measure(mode, 4);
        try std.testing.expectEqual(@as(usize, 0), result.active_after);
    }
}

test "PERF-06 optimized owning pipelines generated frames and stream folds reclaim cleanly under tight budget" {
    inline for (.{ Mode.owned_direct, Mode.owned_dsl }) |mode| {
        var backing: mem.StaticBacking(3, tiny_plan) = .{};
        var prep = try mem.PreparingMemory.prepareBorrowed(3, tiny_plan, backing.slice());
        var prep_io = try PrepIo.prepare(&prep, .{});
        var io_topo = prep_io.seal();
        defer io_topo.deinit();
        var memory = prep.seal();
        defer memory.release();

        const env: R = .{ .memory = memory, .io = io_topo, .input = 17 };
        var program = make(mode, &env);
        var result = fx.run(&env, program);
        program.deinit();
        defer result.deinit();
        try std.testing.expect(result == .die and result.die.kind == .out_of_memory);
        try std.testing.expectEqual(@as(usize, 0), (try memory.usage(WORK)).active_allocations);
    }
}
