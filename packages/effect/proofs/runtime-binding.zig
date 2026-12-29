const std = @import("std");
const fx = @import("effect");
const mem = fx.memory;

const META: mem.RegionId = mem.RegionId.named("rb_meta");
const WORK: mem.RegionId = mem.RegionId.named("rb_work");
const CLEANUP: mem.RegionId = mem.RegionId.named("rb_cleanup");
const CONTROL: fx.io.IoDomainId = fx.io.IoDomainId.named("rb_control");

const Failure = enum { expected };
const Env = struct {
    memory: mem.Memory,
    work_region: mem.RegionId,
    cleanup_region: mem.RegionId,
    remaining: *usize,
    reusable: ?*const P = null,
};
const P = fx.Effect(usize, Failure, Env);

const rb_meta_bytes = mem.demand.partitionBytes(true, 3, &.{});
const rb_work_bytes = mem.demand.partitionBytes(false, 3, &.{
    mem.AllocationSpec.of(u64, 65536),
});
const rb_cleanup_bytes = mem.demand.partitionBytes(false, 3, &.{
    mem.AllocationSpec.of(u64, 16384),
});
const rb_plan = mem.comptimePlan(3, .{
    .total = mem.Bytes.new(mem.demand.sumBytes(&.{ rb_meta_bytes, rb_work_bytes, rb_cleanup_bytes })),
    .policy = .bounded_allocation,
    .metadata_region = META,
    .partitions = .{
        .{ .id = META, .capacity = mem.Bytes.new(rb_meta_bytes) },
        .{ .id = WORK, .capacity = mem.Bytes.new(rb_work_bytes) },
        .{ .id = CLEANUP, .capacity = mem.Bytes.new(rb_cleanup_bytes) },
    },
});
var rb_backing: mem.StaticBacking(3, rb_plan) = .{};

const deep_depth: usize = 100_000;
const deep_work_bytes = mem.demand.partitionBytes(false, 3, &.{
    mem.AllocationSpec.of(P.Job, deep_depth * 3),
});
const deep_cleanup_bytes = mem.demand.partitionBytes(false, 3, &.{
    mem.AllocationSpec.of(P.Job, deep_depth),
});
const deep_plan = mem.comptimePlan(3, .{
    .total = mem.Bytes.new(mem.demand.sumBytes(&.{ rb_meta_bytes, deep_work_bytes, deep_cleanup_bytes })),
    .policy = .bounded_allocation,
    .metadata_region = META,
    .partitions = .{
        .{ .id = META, .capacity = mem.Bytes.new(rb_meta_bytes) },
        .{ .id = WORK, .capacity = mem.Bytes.new(deep_work_bytes) },
        .{ .id = CLEANUP, .capacity = mem.Bytes.new(deep_cleanup_bytes) },
    },
});
var deep_backing: mem.StaticBacking(3, deep_plan) = .{};

fn increment(value: usize) P {
    return P.succeed(value + 1);
}

fn temporaryFactory(env: *const Env) P {
    if (env.remaining.* == 0) return P.succeed(42);
    env.remaining.* -= 1;
    var source = P.succeed(env.remaining.*);
    return source.flatMapOwned(env, usize, continueBinding);
}

fn continueBinding(remaining: usize) P {
    return if (remaining == 0) P.succeed(42) else P.deferEffect(temporaryFactory);
}

test "100000 runtime-built bindings execute, rerun, and destroy iteratively" {
    var prep = try mem.PreparingMemory.prepareBorrowed(3, deep_plan, deep_backing.slice());
    var memory = prep.seal();
    defer memory.release();

    var remaining: usize = 0;
    const env: Env = .{
        .memory = memory,
        .work_region = WORK,
        .cleanup_region = CLEANUP,
        .remaining = &remaining,
    };
    const baseline = (try memory.usage(WORK)).active_allocations;
    {
        var program = P.succeed(7);
        for (0..deep_depth) |_| program = program.flatMapOwned(&env, usize, increment);
        defer program.deinit();
        try std.testing.expectEqual(deep_depth + 7, fx.run(&env, program).success);
        try std.testing.expectEqual(deep_depth + 7, fx.run(&env, program).success);
    }
    try std.testing.expectEqual(baseline, (try memory.usage(WORK)).active_allocations);
}

test "description and execution allocation failures report OOM defects from sealed regions" {
    const empty_work = comptime mem.demand.partitionBytes(false, 3, &.{});
    const empty_plan = comptime mem.comptimePlan(3, .{
        .total = mem.Bytes.new(mem.demand.sumBytes(&.{ rb_meta_bytes, empty_work, empty_work })),
        .policy = .bounded_allocation,
        .metadata_region = META,
        .partitions = .{
            .{ .id = META, .capacity = mem.Bytes.new(rb_meta_bytes) },
            .{ .id = WORK, .capacity = mem.Bytes.new(empty_work) },
            .{ .id = CLEANUP, .capacity = mem.Bytes.new(empty_work) },
        },
    });
    var empty_backing: mem.StaticBacking(3, empty_plan) = .{};
    var empty_prep = try mem.PreparingMemory.prepareBorrowed(3, empty_plan, empty_backing.slice());
    var empty_memory = empty_prep.seal();
    defer empty_memory.release();

    var remaining: usize = 0;
    const empty_env: Env = .{
        .memory = empty_memory,
        .work_region = WORK,
        .cleanup_region = CLEANUP,
        .remaining = &remaining,
    };
    var denied = P.succeed(7);
    denied = denied.flatMapOwned(&empty_env, usize, increment);
    defer denied.deinit();
    var result = fx.run(&empty_env, denied);
    defer result.deinit();
    try std.testing.expect(result == .die);
    try std.testing.expectEqual(fx.Defect.Kind.out_of_memory, result.die.kind);

    var prep = try mem.PreparingMemory.prepareBorrowed(3, rb_plan, rb_backing.slice());
    var memory = prep.seal();
    defer memory.release();
    const ok_env: Env = .{
        .memory = memory,
        .work_region = WORK,
        .cleanup_region = CLEANUP,
        .remaining = &remaining,
    };
    const baseline = (try memory.usage(WORK)).active_allocations;
    {
        var program = P.succeed(7);
        for (0..3) |_| program = program.flatMapOwned(&ok_env, usize, increment);
        defer program.deinit();
        try std.testing.expectEqual(@as(usize, 10), fx.run(&ok_env, program).success);
        // Re-executing against an exhausted region reports OOM defect cleanly.
        const starved_env: Env = .{
            .memory = empty_memory,
            .work_region = WORK,
            .cleanup_region = CLEANUP,
            .remaining = &remaining,
        };
        var starved = fx.run(&starved_env, program);
        defer starved.deinit();
        try std.testing.expect(starved == .die);
        try std.testing.expectEqual(fx.Defect.Kind.out_of_memory, starved.die.kind);
    }
    try std.testing.expectEqual(baseline, (try memory.usage(WORK)).active_allocations);
}

test "factory-produced owning descriptions are reclaimed during steady recursion" {
    var prep = try mem.PreparingMemory.prepareBorrowed(3, rb_plan, rb_backing.slice());
    var memory = prep.seal();
    defer memory.release();

    const baseline = (try memory.usage(WORK)).active_allocations;
    var remaining: usize = 10_000;
    const env: Env = .{
        .memory = memory,
        .work_region = WORK,
        .cleanup_region = CLEANUP,
        .remaining = &remaining,
    };
    const program = comptime P.deferEffect(temporaryFactory);
    try std.testing.expectEqual(@as(usize, 42), fx.run(&env, program).success);
    try std.testing.expectEqual(@as(usize, 0), remaining);
    try std.testing.expectEqual(baseline, (try memory.usage(WORK)).active_allocations);
}

test "two static bindings fold without a continuation allocation" {
    const empty_work = comptime mem.demand.partitionBytes(false, 2, &.{});
    const empty_meta = comptime mem.demand.partitionBytes(true, 2, &.{});
    const empty_plan = comptime mem.comptimePlan(2, .{
        .total = mem.Bytes.new(mem.demand.sumBytes(&.{ empty_meta, empty_work })),
        .policy = .bounded_allocation,
        .metadata_region = META,
        .partitions = .{
            .{ .id = META, .capacity = mem.Bytes.new(empty_meta) },
            .{ .id = WORK, .capacity = mem.Bytes.new(empty_work) },
        },
    });
    var empty_backing: mem.StaticBacking(2, empty_plan) = .{};
    var prep = try mem.PreparingMemory.prepareBorrowed(2, empty_plan, empty_backing.slice());
    var memory = prep.seal();
    defer memory.release();

    var remaining: usize = 0;
    const env: Env = .{
        .memory = memory,
        .work_region = WORK,
        .cleanup_region = CLEANUP,
        .remaining = &remaining,
    };
    const program = comptime P.succeed(7).flatMap(increment).flatMap(increment);
    try std.testing.expectEqual(@as(usize, 9), fx.run(&env, program).success);
}

test "comptime provision satisfies inner environment without runtime allocation" {
    const PureInner = struct { value: usize };
    const Inner = fx.Effect(usize, Failure, PureInner);
    const F = struct {
        fn read(env: *const PureInner) usize {
            return env.value;
        }
        fn next(value: usize) usize {
            return value + 1;
        }
    };
    const source = comptime Inner.service(F.read).map(F.next);
    const provided: fx.Effect(usize, Failure, void) = comptime source.provide(.{ .value = 7 });
    try std.testing.expectEqual(@as(usize, 8), fx.run(&{}, provided).success);
}

test "a static continuation can transfer an owning runtime description into the run" {
    var prep = try mem.PreparingMemory.prepareBorrowed(3, rb_plan, rb_backing.slice());
    var memory = prep.seal();
    defer memory.release();
    const baseline = (try memory.usage(WORK)).active_allocations;

    const Source = fx.Effect(*const Env, Failure, Env);
    const F = struct {
        fn services(env: *const Env) *const Env {
            return env;
        }
        fn build(env: *const Env) P {
            var source = P.succeed(env.remaining.*);
            return source.flatMapOwned(env, usize, increment);
        }
    };
    var remaining: usize = 7;
    const env: Env = .{
        .memory = memory,
        .work_region = WORK,
        .cleanup_region = CLEANUP,
        .remaining = &remaining,
    };
    const program = comptime Source.service(F.services).flatMap(F.build);
    try std.testing.expectEqual(@as(usize, 8), fx.run(&env, program).success);
    try std.testing.expectEqual(baseline, (try memory.usage(WORK)).active_allocations);
}

test "resource bodies and finalizers release their factory-owned description storage" {
    var prep = try mem.PreparingMemory.prepareBorrowed(3, rb_plan, rb_backing.slice());
    var memory = prep.seal();
    defer memory.release();
    const baseline_work = (try memory.usage(WORK)).active_allocations;
    const baseline_cleanup = (try memory.usage(CLEANUP)).active_allocations;

    const Source = fx.Effect(*const Env, Failure, Env);
    const Release = fx.Effect(void, Failure, Env);
    const F = struct {
        fn acquire(env: *const Env) *const Env {
            return env;
        }
        fn body(env: *const Env) P {
            var source = P.succeed(7);
            return source.flatMapOwned(env, usize, increment);
        }
        fn release(env: *const Env, _: fx.PrimaryOutcome(Failure)) Release {
            var source = Release.sync(recordRelease);
            return source.flatMapOwned(env, void, releaseFailure);
        }
        fn recordRelease(env: *const Env) void {
            env.remaining.* += 1;
        }
        fn releaseFailure(_: void) Release {
            return Release.fail(.expected);
        }
    };
    var remaining: usize = 0;
    const env: Env = .{
        .memory = memory,
        .work_region = WORK,
        .cleanup_region = CLEANUP,
        .remaining = &remaining,
    };
    const program = comptime Source.service(F.acquire).acquireRelease(F.body, F.release);
    var result = fx.run(&env, program);
    defer result.deinit();
    try std.testing.expect(result == .finalization_failed);
    try std.testing.expectEqual(Failure.expected, result.finalization_failed.first.release_failure);
    try std.testing.expectEqual(@as(usize, 1), remaining);
    try std.testing.expectEqual(baseline_work, (try memory.usage(WORK)).active_allocations);
    try std.testing.expectEqual(baseline_cleanup, (try memory.usage(CLEANUP)).active_allocations);
}

test "a borrowed owning description can be returned by a reusable factory" {
    var prep = try mem.PreparingMemory.prepareBorrowed(3, rb_plan, rb_backing.slice());
    var memory = prep.seal();
    defer memory.release();
    const baseline = (try memory.usage(WORK)).active_allocations;

    const F = struct {
        fn factory(env: *const Env) P {
            return env.reusable.?.borrow();
        }
    };
    var remaining: usize = 7;
    var env: Env = .{
        .memory = memory,
        .work_region = WORK,
        .cleanup_region = CLEANUP,
        .remaining = &remaining,
    };
    {
        var source = P.succeed(remaining);
        var owned = source.flatMapOwned(&env, usize, increment);
        defer owned.deinit();
        env.reusable = &owned;
        const program = comptime P.deferEffect(F.factory);
        const retained = (try memory.usage(WORK)).active_allocations;
        try std.testing.expectEqual(@as(usize, 8), fx.run(&env, program).success);
        try std.testing.expectEqual(@as(usize, 8), fx.run(&env, program).success);
        try std.testing.expectEqual(retained, (try memory.usage(WORK)).active_allocations);
    }
    try std.testing.expectEqual(baseline, (try memory.usage(WORK)).active_allocations);
}

test "a ready reduction checks a newly projected runtime before calling its service" {
    const Bound = struct {
        memory: mem.Memory,
        work_region: mem.RegionId,
        cancellation: *fx.Cancellation,
        reads: *usize,
    };
    const Outer = struct { target: *const Bound, continued: *bool };
    const Source = fx.Effect(*const Bound, Failure, Outer);
    const Local = fx.Effect(usize, Failure, Bound);
    const Program = fx.Effect(usize, Failure, Outer);
    const F = struct {
        fn target(env: *const Outer) *const Bound {
            return env.target;
        }
        fn project(env: *const Outer) *const Bound {
            return env.target;
        }
        fn read(env: *const Bound) usize {
            env.reads.* += 1;
            return 7;
        }
        fn selected(_: *const Bound) Program {
            return Local.service(read).provideSome(Outer, project);
        }
        fn continued(_: usize) Program {
            return Program.sync(record);
        }
        fn record(env: *const Outer) usize {
            env.continued.* = true;
            return 8;
        }
    };
    var prep = try mem.PreparingMemory.prepareBorrowed(3, rb_plan, rb_backing.slice());
    var memory = prep.seal();
    defer memory.release();

    var cancellation: fx.Cancellation = .{};
    cancellation.request();
    var reads: usize = 0;
    var continued = false;
    const bound: Bound = .{
        .memory = memory,
        .work_region = WORK,
        .cancellation = &cancellation,
        .reads = &reads,
    };
    const env: Outer = .{ .target = &bound, .continued = &continued };
    const program = comptime Source.service(F.target).flatMap(F.selected).flatMap(F.continued);
    try std.testing.expect(fx.run(&env, program) == .interrupted);
    try std.testing.expectEqual(@as(usize, 0), reads);
    try std.testing.expect(!continued);
}

test "a run snapshots I/O identity even when a callback replaces the environment field" {
    const CUSTOM: fx.io.IoDomainId = comptime fx.io.IoDomainId.named("rb_custom");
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
                .id = CUSTOM,
                .kind = .custom,
                .capabilities = .{ .threaded = true, .blocking_safe = true },
                .region = WORK,
                .maximum_owned = 1,
            },
        },
    });
    const PrepIo = fx.io.PreparingIo(2, io_plan);

    const Runtime = struct {
        memory: mem.Memory,
        io: std.Io,
        pending: *bool,
        mutable: ?*@This() = null,
    };
    const Program = fx.Effect(usize, Failure, Runtime);
    const F = struct {
        var normal_io: std.Io = undefined;
        fn checkCancel(data: ?*anyopaque) std.Io.Cancelable!void {
            const pending: *bool = @ptrCast(@alignCast(data.?));
            if (pending.*) {
                pending.* = false;
                return error.Canceled;
            }
        }
        fn replace(env: *const Runtime) usize {
            env.mutable.?.io = normal_io;
            env.pending.* = true;
            return 7;
        }
    };
    const i_meta = comptime mem.demand.partitionBytes(true, 3, &.{});
    const i_work = comptime mem.demand.partitionBytes(false, 3, &.{
        PrepIo.taskPoolAllocationSpec(CUSTOM),
    });
    const i_cleanup = comptime mem.demand.partitionBytes(false, 3, &.{
        PrepIo.headerAllocationSpec(),
        PrepIo.taskPoolAllocationSpec(CONTROL),
    });
    const i_plan = comptime mem.comptimePlan(3, .{
        .total = mem.Bytes.new(mem.demand.sumBytes(&.{ i_meta, i_work, i_cleanup })),
        .policy = .bounded_allocation,
        .metadata_region = META,
        .partitions = .{
            .{ .id = META, .capacity = mem.Bytes.new(i_meta) },
            .{ .id = WORK, .capacity = mem.Bytes.new(i_work) },
            .{ .id = CLEANUP, .capacity = mem.Bytes.new(i_cleanup) },
        },
    });
    var i_backing: mem.StaticBacking(3, i_plan) = .{};
    var prep = try mem.PreparingMemory.prepareBorrowed(3, i_plan, i_backing.slice());
    var threaded: std.Io.Threaded = .init(try prep.executionAllocator(WORK), .{});
    defer threaded.deinit();
    F.normal_io = threaded.io();
    var prep_io = try PrepIo.prepare(&prep, .{
        fx.io.CustomIoBinding{ .id = CUSTOM, .io = F.normal_io },
    });
    var topo = prep_io.seal();
    defer topo.deinit();
    var memory = prep.seal();
    defer memory.release();

    var pending = false;
    var vtable = F.normal_io.vtable.*;
    vtable.checkCancel = F.checkCancel;
    var env: Runtime = .{
        .memory = memory,
        .io = .{ .userdata = &pending, .vtable = &vtable },
        .pending = &pending,
    };
    env.mutable = &env;
    const program = comptime Program.sync(F.replace);
    try std.testing.expect(fx.run(&env, program) == .interrupted);
    try std.testing.expect(!pending);
    try std.testing.expectEqual(@as(usize, 7), fx.run(&env, program).success);
    try std.testing.expect(pending);
}
