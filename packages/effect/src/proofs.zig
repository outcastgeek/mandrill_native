const std = @import("std");
const fx = @import("root.zig");
const mem = fx.memory;
const outcomes = @import("core/outcome.zig");
const effects = @import("core/effect.zig");

const META: mem.RegionId = mem.RegionId.named("proof_meta");
const WORK: mem.RegionId = mem.RegionId.named("proof_work");
const CLEANUP: mem.RegionId = mem.RegionId.named("proof_cleanup");
const CONTROL: fx.io.IoDomainId = fx.io.IoDomainId.named("proof_control");
const CUSTOM_IO: fx.io.IoDomainId = fx.io.IoDomainId.named("proof_custom_io");

test "runtime capture is inline or explicitly borrowed and reusable" {
    const P = effects.Effect(u32, u32, void);
    var capture: u32 = 27;
    const program = P.fromBorrowed(u32, &capture, struct {
        fn callback(value: *const u32, _: *const void) outcomes.Exit(u32, u32) {
            return .{ .success = value.* };
        }
    }.callback);
    try std.testing.expectEqual(@as(u32, 27), fx.run(&{}, program).success);
    capture = 31;
    try std.testing.expectEqual(@as(u32, 31), fx.run(&{}, program).success);
    try std.testing.expectEqual(capture, fx.run(&{}, P.succeed(capture)).success);
}

test "full and partial provision bootstrap from the bound environment only" {
    const PureInner = struct { number: u32 };
    const PureP = effects.Effect(u32, u32, PureInner);
    const PureF = struct {
        fn read(env: *const PureInner) u32 {
            return env.number;
        }
        fn plus(value: u32) PureP {
            return PureP.succeed(value + 1);
        }
    };
    const full_source = comptime PureP.service(PureF.read).flatMap(PureF.plus);
    const provided: effects.Effect(u32, u32, void) = comptime full_source.provide(.{ .number = 40 });
    try std.testing.expectEqual(@as(u32, 41), fx.run(&{}, provided).success);

    const io_plan = comptime fx.io.comptimeIoPlan(1, .{
        .control = CONTROL,
        .domains = .{.{
            .id = CONTROL,
            .kind = .threaded,
            .capabilities = .{ .threaded = true, .control = true },
            .region = CLEANUP,
            .maximum_owned = 1,
        }},
    });
    const PrepIo = fx.io.PreparingIo(1, io_plan);
    const IoTopo = fx.io.IoTopology(1, io_plan);

    const Env = struct {
        memory: mem.Memory,
        work_region: mem.RegionId,
        cleanup_region: mem.RegionId,
        io: IoTopo,
        number: u32,
    };
    const Larger = struct { embedded: Env };
    const P = effects.Effect(u32, u32, Env);
    const F = struct {
        fn read(env: *const Env) u32 {
            return env.number;
        }
        fn plus(value: u32) P {
            return P.succeed(value + 1);
        }
        fn project(env: *const Larger) *const Env {
            return &env.embedded;
        }
    };

    const meta_bytes = comptime mem.demand.partitionBytes(true, 3, &.{});
    const work_bytes = comptime mem.demand.partitionBytes(false, 3, &.{
        mem.AllocationSpec.slice(u8, 4096, @alignOf(u64)),
    });
    const cleanup_bytes = comptime mem.demand.partitionBytes(false, 3, &.{
        PrepIo.headerAllocationSpec(),
        PrepIo.taskPoolAllocationSpec(CONTROL),
    });
    const total_bytes = comptime mem.demand.sumBytes(&.{ meta_bytes, work_bytes, cleanup_bytes });
    const plan = comptime mem.comptimePlan(3, .{
        .total = mem.Bytes.new(total_bytes),
        .policy = .bounded_allocation,
        .metadata_region = META,
        .partitions = .{
            .{ .id = META, .capacity = mem.Bytes.new(meta_bytes) },
            .{ .id = WORK, .capacity = mem.Bytes.new(work_bytes) },
            .{ .id = CLEANUP, .capacity = mem.Bytes.new(cleanup_bytes) },
        },
    });
    var backing: mem.StaticBacking(3, plan) = .{};
    var prep = try mem.PreparingMemory.prepareBorrowed(3, plan, backing.slice());
    var prep_io = try PrepIo.prepare(&prep, .{});
    var io_topo = prep_io.seal();
    defer io_topo.deinit();
    var memory = prep.seal();
    defer memory.release();

    const env: Env = .{
        .memory = memory,
        .work_region = WORK,
        .cleanup_region = CLEANUP,
        .io = io_topo,
        .number = 40,
    };
    const source = comptime P.service(F.read).flatMap(F.plus);
    const projected = comptime source.provideSome(Larger, F.project);
    const larger: Larger = .{ .embedded = env };
    try std.testing.expectEqual(@as(u32, 41), fx.run(&larger, projected).success);
}

test "native I/O uses the consumer vtable and maps errors inside Exit" {
    const io_plan = comptime fx.io.comptimeIoPlan(2, .{
        .control = CONTROL,
        .domains = .{
            .{
                .id = CONTROL,
                .kind = .threaded,
                .capabilities = .{ .threaded = true, .control = true },
                .region = CLEANUP,
                .maximum_owned = 1,
            },
            .{
                .id = CUSTOM_IO,
                .kind = .custom,
                .capabilities = .{ .threaded = true, .blocking_safe = true },
                .region = WORK,
                .maximum_owned = 1,
            },
        },
    });
    const PrepIo = fx.io.PreparingIo(2, io_plan);
    const IoTopo = fx.io.IoTopology(2, io_plan);

    const Env = struct { memory: mem.Memory, io: IoTopo };
    const E = enum { native };
    const P = effects.Effect(u32, E, Env);
    const F = struct {
        var calls: usize = 0;
        var base_io: std.Io = undefined;
        fn sleep(userdata: ?*anyopaque, timeout: std.Io.Timeout) std.Io.Cancelable!void {
            calls += 1;
            return base_io.vtable.sleep(userdata, timeout);
        }
        fn operation(env: *const Env) std.Io.Cancelable!u32 {
            try env.io.io(CUSTOM_IO).sleep(.fromMilliseconds(0), .awake);
            return 7;
        }
        fn mapError(_: std.Io.Cancelable) E {
            return .native;
        }
    };

    const meta_bytes = comptime mem.demand.partitionBytes(true, 3, &.{});
    const work_bytes = comptime mem.demand.partitionBytes(false, 3, &.{
        PrepIo.taskPoolAllocationSpec(CUSTOM_IO),
    });
    const cleanup_bytes = comptime mem.demand.partitionBytes(false, 3, &.{
        PrepIo.headerAllocationSpec(),
        PrepIo.taskPoolAllocationSpec(CONTROL),
    });
    const total_bytes = comptime mem.demand.sumBytes(&.{ meta_bytes, work_bytes, cleanup_bytes });
    const plan = comptime mem.comptimePlan(3, .{
        .total = mem.Bytes.new(total_bytes),
        .policy = .bounded_allocation,
        .metadata_region = META,
        .partitions = .{
            .{ .id = META, .capacity = mem.Bytes.new(meta_bytes) },
            .{ .id = WORK, .capacity = mem.Bytes.new(work_bytes) },
            .{ .id = CLEANUP, .capacity = mem.Bytes.new(cleanup_bytes) },
        },
    });
    var backing: mem.StaticBacking(3, plan) = .{};
    var prep = try mem.PreparingMemory.prepareBorrowed(3, plan, backing.slice());

    var base_threaded: std.Io.Threaded = .init(try prep.executionAllocator(WORK), .{});
    defer base_threaded.deinit();
    F.base_io = base_threaded.io();
    F.calls = 0;
    var vtable = F.base_io.vtable.*;
    vtable.sleep = F.sleep;
    const custom_std_io: std.Io = .{ .userdata = F.base_io.userdata, .vtable = &vtable };

    var prep_io = try PrepIo.prepare(&prep, .{
        fx.io.CustomIoBinding{ .id = CUSTOM_IO, .io = custom_std_io },
    });
    var io_topo = prep_io.seal();
    defer io_topo.deinit();
    var memory = prep.seal();
    defer memory.release();

    const env: Env = .{ .memory = memory, .io = io_topo };
    const program = comptime P.tryIo(F.operation, F.mapError);
    try std.testing.expectEqual(@as(usize, 0), F.calls);
    try std.testing.expectEqual(@as(u32, 7), fx.run(&env, program).success);
    try std.testing.expectEqual(@as(u32, 7), fx.run(&env, program).success);
    try std.testing.expectEqual(@as(usize, 2), F.calls);
}

test "late acquisition owns and releases before checking cancellation" {
    const Env = struct {
        memory: mem.Memory,
        work_region: mem.RegionId,
        cleanup_region: mem.RegionId,
        cancellation: *fx.Cancellation,
        releases: *usize,
        primary: *bool,
    };
    const P = effects.Effect(u32, u32, Env);
    const Release = effects.Effect(void, u32, Env);
    const F = struct {
        var body_called: bool = false;
        var release_primary: outcomes.PrimaryOutcome(u32) = undefined;
        fn acquire(env: *const Env) u32 {
            env.cancellation.request();
            return 7;
        }
        fn body(_: u32) P {
            body_called = true;
            return P.succeed(9);
        }
        fn release(_: u32, primary: outcomes.PrimaryOutcome(u32)) Release {
            release_primary = primary;
            return Release.sync(recordRelease);
        }
        fn recordRelease(env: *const Env) void {
            env.releases.* += 1;
            env.primary.* = release_primary == .was_interrupted;
        }
    };

    const meta_bytes = comptime mem.demand.partitionBytes(true, 3, &.{});
    const work_bytes = comptime mem.demand.partitionBytes(false, 3, &.{
        mem.AllocationSpec.slice(u8, @sizeOf(P.Job) * 4, @alignOf(P.Job)),
    });
    const cleanup_bytes = comptime mem.demand.partitionBytes(false, 3, &.{
        mem.AllocationSpec.slice(u8, @sizeOf(P.Job) * 8, @alignOf(P.Job)),
    });
    const total_bytes = comptime mem.demand.sumBytes(&.{ meta_bytes, work_bytes, cleanup_bytes });
    const plan = comptime mem.comptimePlan(3, .{
        .total = mem.Bytes.new(total_bytes),
        .policy = .bounded_allocation,
        .metadata_region = META,
        .partitions = .{
            .{ .id = META, .capacity = mem.Bytes.new(meta_bytes) },
            .{ .id = WORK, .capacity = mem.Bytes.new(work_bytes) },
            .{ .id = CLEANUP, .capacity = mem.Bytes.new(cleanup_bytes) },
        },
    });
    var backing: mem.StaticBacking(3, plan) = .{};
    var prep = try mem.PreparingMemory.prepareBorrowed(3, plan, backing.slice());
    var memory = prep.seal();
    defer memory.release();

    F.body_called = false;
    var token: fx.Cancellation = .{};
    var releases: usize = 0;
    var primary = false;
    const env: Env = .{
        .memory = memory,
        .work_region = WORK,
        .cleanup_region = CLEANUP,
        .cancellation = &token,
        .releases = &releases,
        .primary = &primary,
    };
    const program = comptime P.service(F.acquire).acquireRelease(F.body, F.release);
    try std.testing.expect(fx.run(&env, program) == .interrupted);
    try std.testing.expect(!F.body_called);
    try std.testing.expect(primary);
    try std.testing.expectEqual(@as(usize, 1), releases);
}

const Nested = struct {
    const Env = struct {
        memory: mem.Memory,
        work_region: mem.RegionId,
        cleanup_region: mem.RegionId,
        remaining: *usize,
        acquired: *usize,
        released: *usize,
    };
    const E = enum { release_failed };
    const P = effects.Effect(usize, E, Env);
    const Release = effects.Effect(void, E, Env);
    const program = P.service(acquire).acquireRelease(body, release);
    fn acquire(env: *const Env) usize {
        env.acquired.* += 1;
        env.remaining.* -= 1;
        return env.remaining.*;
    }
    fn body(remaining: usize) P {
        return if (remaining == 0) P.succeed(remaining) else program;
    }
    fn release(_: usize, _: outcomes.PrimaryOutcome(E)) Release {
        return Release.sync(recordRelease).flatMap(releaseFailure);
    }
    fn recordRelease(env: *const Env) void {
        env.released.* += 1;
    }
    fn releaseFailure(_: void) Release {
        return Release.fail(.release_failed);
    }
};

const required_bracket_depth: usize = 10_000;
const nested_meta_bytes = mem.demand.partitionBytes(true, 3, &.{});
const nested_work_bytes = mem.demand.partitionBytes(false, 3, &.{
    mem.AllocationSpec.of(Nested.P.Job, required_bracket_depth * 2),
});
const nested_cleanup_bytes = mem.demand.partitionBytes(false, 3, &.{
    mem.AllocationSpec.of(outcomes.CleanupNode(Nested.E), required_bracket_depth * 2),
    mem.AllocationSpec.of(Nested.P.Job, required_bracket_depth * 5),
});
const nested_total_bytes = mem.demand.sumBytes(&.{ nested_meta_bytes, nested_work_bytes, nested_cleanup_bytes });
const nested_plan = mem.comptimePlan(3, .{
    .total = mem.Bytes.new(nested_total_bytes),
    .policy = .bounded_allocation,
    .metadata_region = META,
    .partitions = .{
        .{ .id = META, .capacity = mem.Bytes.new(nested_meta_bytes) },
        .{ .id = WORK, .capacity = mem.Bytes.new(nested_work_bytes) },
        .{ .id = CLEANUP, .capacity = mem.Bytes.new(nested_cleanup_bytes) },
    },
});
var nested_backing: mem.StaticBacking(3, nested_plan) = .{};

test "10000 nested brackets retain every release failure and destroy iteratively" {
    var prep = try mem.PreparingMemory.prepareBorrowed(3, nested_plan, nested_backing.slice());
    var memory = prep.seal();
    defer memory.release();

    var remaining: usize = required_bracket_depth;
    var acquired: usize = 0;
    var released: usize = 0;
    const env: Nested.Env = .{
        .memory = memory,
        .work_region = WORK,
        .cleanup_region = CLEANUP,
        .remaining = &remaining,
        .acquired = &acquired,
        .released = &released,
    };
    const program = Nested.program;
    var result = fx.run(&env, program);
    defer result.deinit();
    try std.testing.expect(result == .finalization_failed);
    try std.testing.expect(result.finalization_failed.primary == .succeeded);
    var iterator = result.finalization_failed.iterator();
    var failures: usize = 0;
    while (iterator.next()) |failure| {
        try std.testing.expectEqual(Nested.E.release_failed, failure.release_failure);
        failures += 1;
    }
    try std.testing.expectEqual(required_bracket_depth, failures);
    try std.testing.expectEqual(acquired, released);
}

test "OOM at resource admission never loses acquired resources or cleanup errors" {
    const program = Nested.program;
    const ResourceRole = enum { outer, inner };
    const bracket_depth = @typeInfo(ResourceRole).@"enum".field_names.len;

    const zero_cleanup_bytes = comptime mem.demand.partitionBytes(false, 3, &.{});
    const zero_plan = comptime mem.comptimePlan(3, .{
        .total = mem.Bytes.new(mem.demand.sumBytes(&.{ nested_meta_bytes, zero_cleanup_bytes, zero_cleanup_bytes })),
        .policy = .bounded_allocation,
        .metadata_region = META,
        .partitions = .{
            .{ .id = META, .capacity = mem.Bytes.new(nested_meta_bytes) },
            .{ .id = WORK, .capacity = mem.Bytes.new(zero_cleanup_bytes) },
            .{ .id = CLEANUP, .capacity = mem.Bytes.new(zero_cleanup_bytes) },
        },
    });
    var zero_backing: mem.StaticBacking(3, zero_plan) = .{};

    const full_work_bytes = comptime mem.demand.partitionBytes(false, 3, &.{
        mem.AllocationSpec.of(Nested.P.Job, bracket_depth * 2),
    });
    const full_cleanup_bytes = comptime mem.demand.partitionBytes(false, 3, &.{
        mem.AllocationSpec.of(outcomes.CleanupNode(Nested.E), bracket_depth),
        mem.AllocationSpec.of(Nested.P.Job, bracket_depth * 2),
    });
    const full_plan = comptime mem.comptimePlan(3, .{
        .total = mem.Bytes.new(mem.demand.sumBytes(&.{ nested_meta_bytes, full_work_bytes, full_cleanup_bytes })),
        .policy = .bounded_allocation,
        .metadata_region = META,
        .partitions = .{
            .{ .id = META, .capacity = mem.Bytes.new(nested_meta_bytes) },
            .{ .id = WORK, .capacity = mem.Bytes.new(full_work_bytes) },
            .{ .id = CLEANUP, .capacity = mem.Bytes.new(full_cleanup_bytes) },
        },
    });
    var full_backing: mem.StaticBacking(3, full_plan) = .{};

    for ([_]bool{ false, true }) |has_budget| {
        var prep = if (has_budget)
            try mem.PreparingMemory.prepareBorrowed(3, full_plan, full_backing.slice())
        else
            try mem.PreparingMemory.prepareBorrowed(3, zero_plan, zero_backing.slice());
        var memory = prep.seal();
        defer memory.release();

        var remaining: usize = bracket_depth;
        var acquired: usize = 0;
        var released: usize = 0;
        const env: Nested.Env = .{
            .memory = memory,
            .work_region = WORK,
            .cleanup_region = CLEANUP,
            .remaining = &remaining,
            .acquired = &acquired,
            .released = &released,
        };
        var result = fx.run(&env, program);
        defer result.deinit();
        try std.testing.expectEqual(acquired, released);
        if (!has_budget) {
            try std.testing.expect(result == .die);
            try std.testing.expect(result.die.kind == .cleanup_overflow or result.die.kind == .out_of_memory);
        } else {
            try std.testing.expect(result == .finalization_failed);
            var iterator = result.finalization_failed.iterator();
            var failures: usize = 0;
            while (iterator.next()) |_| failures += 1;
            try std.testing.expectEqual(acquired, failures);
        }
    }
}

test "comptime service/map composition requires no runtime allocation" {
    const empty_bytes = comptime mem.demand.partitionBytes(false, 2, &.{});
    const meta_bytes = comptime mem.demand.partitionBytes(true, 2, &.{});
    const plan = comptime mem.comptimePlan(2, .{
        .total = mem.Bytes.new(mem.demand.sumBytes(&.{ meta_bytes, empty_bytes })),
        .policy = .bounded_allocation,
        .metadata_region = META,
        .partitions = .{
            .{ .id = META, .capacity = mem.Bytes.new(meta_bytes) },
            .{ .id = WORK, .capacity = mem.Bytes.new(empty_bytes) },
        },
    });
    var backing: mem.StaticBacking(2, plan) = .{};
    var prep = try mem.PreparingMemory.prepareBorrowed(2, plan, backing.slice());
    var memory = prep.seal();
    defer memory.release();

    const Env = struct { memory: mem.Memory, work_region: mem.RegionId, value: u32 };
    const P = effects.Effect(u32, void, Env);
    const F = struct {
        fn read(env: *const Env) u32 {
            return env.value;
        }
        fn double(value: u32) u32 {
            return value * 2;
        }
    };
    const program = comptime P.service(F.read).map(F.double);
    const env: Env = .{ .memory = memory, .work_region = WORK, .value = 21 };
    try std.testing.expectEqual(@as(u32, 42), fx.run(&env, program).success);
}
