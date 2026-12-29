const std = @import("std");
const fx = @import("effect");
const mem = fx.memory;
const p = fx.dsl.pipeline;

const E = enum { invalid };
const META: mem.RegionId = mem.RegionId.named("meta");
const WORK: mem.RegionId = mem.RegionId.named("work");
const CLEANUP: mem.RegionId = mem.RegionId.named("cleanup");

const Env = struct {
    memory: mem.Memory,
    work_region: mem.RegionId = WORK,
    cleanup_region: mem.RegionId = CLEANUP,
    input: u16,
    calls: *usize,
};
const Large = struct {
    memory: mem.Memory,
    work_region: mem.RegionId = WORK,
    cleanup_region: mem.RegionId = CLEANUP,
    inner: Env,
};
const S = fx.Effect(u16, E, Env);

const META_BYTES = mem.demand.partitionBytes(true, 3, &.{});
const WORK_BYTES = mem.demand.partitionBytes(false, 3, &.{
    mem.AllocationSpec.of(u64, 128),
});
const CLEANUP_BYTES = mem.demand.partitionBytes(false, 3, &.{
    mem.AllocationSpec.of(u64, 32),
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

const small_work_bytes = mem.demand.partitionBytes(false, 3, &.{
    mem.AllocationSpec.of(u64, 2),
});
const small_total_bytes = mem.demand.sumBytes(&.{ META_BYTES, small_work_bytes, CLEANUP_BYTES });
const small_memory_plan = mem.comptimePlan(3, .{
    .total = mem.Bytes.new(small_total_bytes),
    .policy = .bounded_allocation,
    .metadata_region = META,
    .partitions = .{
        .{ .id = META, .capacity = mem.Bytes.new(META_BYTES) },
        .{ .id = WORK, .capacity = mem.Bytes.new(small_work_bytes) },
        .{ .id = CLEANUP, .capacity = mem.Bytes.new(CLEANUP_BYTES) },
    },
});

fn read(env: *const Env) u16 {
    env.calls.* += 1;
    return env.input;
}
fn widen(value: u16) fx.Effect(u32, E, Env) {
    return if (value == 0) fx.Effect(u32, E, Env).fail(.invalid) else fx.Effect(u32, E, Env).succeed(value);
}
fn compare(value: u32, env: *const Env) fx.Effect(bool, E, Env) {
    return fx.Effect(bool, E, Env).succeed(value == env.input);
}
fn project(env: *const Large) *const Env {
    return &env.inner;
}

test "PIPE-01 PIPE-05 COMP-04 static heterogeneous pipe is lazy reusable and short circuits" {
    var backing: mem.StaticBacking(3, memory_plan) = .{};
    var prep = try mem.PreparingMemory.prepareBorrowed(3, memory_plan, backing.slice());
    var memory = prep.seal();
    defer memory.release();

    const program = comptime p.pipe(S.sync(read), .{ p.bind(widen), p.bind(compare) });
    var calls: usize = 0;
    var env: Env = .{ .memory = memory, .input = 7, .calls = &calls };
    try std.testing.expectEqual(@as(usize, 0), calls);
    for (0..2) |_| try std.testing.expect(fx.run(&env, program).success);
    env.input = 0;
    try std.testing.expectEqual(E.invalid, fx.run(&env, program).fail);
    try std.testing.expectEqual(@as(usize, 3), calls);
}

test "PIPE-02 PIPE-04 runtime pipeline owns intermediates and captured stage data" {
    var backing: mem.StaticBacking(3, memory_plan) = .{};
    var prep = try mem.PreparingMemory.prepareBorrowed(3, memory_plan, backing.slice());
    var memory = prep.seal();
    defer memory.release();

    const Captured = struct {
        fn next(capture: anytype, value: bool, _: *const Env) fx.Effect(u32, E, Env) {
            return fx.Effect(u32, E, Env).succeed(if (value) capture.answer else 0);
        }
    };
    var calls: usize = 0;
    const env: Env = .{ .memory = memory, .input = 9, .calls = &calls };
    var source = S.sync(read);
    var program = p.owned(&source, &env, .{ p.bind(widen), p.bind(compare), p.captured(.{ .answer = @as(u32, 42) }, Captured.next) });
    defer program.deinit();
    for (0..2) |_| try std.testing.expectEqual(@as(u32, 42), fx.run(&env, program).success);
}

test "PIPE-03 COMP-08 static pipeline explicitly changes error and environment" {
    var backing: mem.StaticBacking(3, memory_plan) = .{};
    var prep = try mem.PreparingMemory.prepareBorrowed(3, memory_plan, backing.slice());
    var memory = prep.seal();
    defer memory.release();

    const Mapper = struct {
        fn map(_: E) u8 {
            return 19;
        }
    };
    const program = comptime p.pipe(S.sync(read), .{ p.bind(widen), p.mapError(Mapper.map), p.project(project) });
    comptime {
        if (@TypeOf(program) != fx.Effect(u32, u8, Large)) @compileError("exact transformed Effect required");
    }
    var calls: usize = 0;
    const env: Large = .{ .memory = memory, .inner = .{ .memory = memory, .input = 0, .calls = &calls } };
    try std.testing.expectEqual(@as(u8, 19), fx.run(&env, program).fail);
}

test "PIPE-07 empty static identity and explicit consuming transfer" {
    var backing: mem.StaticBacking(3, memory_plan) = .{};
    var prep = try mem.PreparingMemory.prepareBorrowed(3, memory_plan, backing.slice());
    var memory = prep.seal();
    defer memory.release();

    const identity = comptime p.pipe(S.succeed(7), .{});
    var calls: usize = 0;
    const env: Env = .{ .memory = memory, .input = 7, .calls = &calls };
    var source = S.fromOwnedSuccess(&env, 9);
    var moved = p.transfer(&source);
    defer moved.deinit();
    try std.testing.expectEqual(@as(u16, 7), fx.run(&env, identity).success);
    try std.testing.expectEqual(@as(u16, 9), fx.run(&env, moved).success);
}

test "PIPE-03 PIPE-08 COMP-08 owned projection in the middle retains construction allocation origin" {
    const Changed = fx.Effect(u32, u8, Large);
    const Steps = struct {
        fn errorMap(_: E) u8 {
            return 19;
        }
        fn after(value: u32, env: *const Large) Changed {
            return Changed.succeed(value + env.inner.input);
        }
        fn last(value: u32) u64 {
            return value;
        }
    };

    var build_backing: mem.StaticBacking(3, memory_plan) = .{};
    var build_prep = try mem.PreparingMemory.prepareBorrowed(3, memory_plan, build_backing.slice());
    var build_mem = build_prep.seal();
    defer build_mem.release();

    var exec_backing: mem.StaticBacking(3, memory_plan) = .{};
    var exec_prep = try mem.PreparingMemory.prepareBorrowed(3, memory_plan, exec_backing.slice());
    var exec_mem = exec_prep.seal();
    defer exec_mem.release();

    var calls: usize = 0;
    const construction: Env = .{ .memory = build_mem, .input = 4, .calls = &calls };
    // Execution has a separate Memory; no construction node may be freed there
    // merely because its environment was projected.
    const execution: Large = .{ .memory = exec_mem, .inner = .{ .memory = exec_mem, .input = 4, .calls = &calls } };
    var source = S.sync(read);
    var described = p.owned(&source, &construction, .{ p.bind(widen), p.mapError(Steps.errorMap), p.project(project), p.bind(Steps.after), p.map(Steps.last) });
    comptime {
        if (@TypeOf(described) != fx.Effect(u64, u8, Large)) @compileError("owned stages must retain exact transformed Effect");
    }
    var result = fx.run(&execution, described);
    defer result.deinit();
    try std.testing.expectEqual(@as(u64, 8), result.success);
    described.deinit();

    try std.testing.expectEqual(@as(usize, 0), (try build_mem.usage(WORK)).active_allocations);
    try std.testing.expectEqual(@as(usize, 0), (try exec_mem.usage(WORK)).active_allocations);

    // Exhausted construction partition degrades cleanly to OOM defect without leaking.
    var tight_backing: mem.StaticBacking(3, small_memory_plan) = .{};
    var tight_prep = try mem.PreparingMemory.prepareBorrowed(3, small_memory_plan, tight_backing.slice());
    var tight_mem = tight_prep.seal();
    defer tight_mem.release();

    const tight_env: Env = .{ .memory = tight_mem, .input = 4, .calls = &calls };
    var tight_source = S.sync(read);
    var tight_desc = p.owned(&tight_source, &tight_env, .{ p.bind(widen), p.mapError(Steps.errorMap), p.project(project), p.bind(Steps.after), p.map(Steps.last) });
    var tight_res = fx.run(&execution, tight_desc);
    defer tight_res.deinit();
    try std.testing.expect(tight_res == .die and tight_res.die.kind == .out_of_memory);
    tight_desc.deinit();
    try std.testing.expectEqual(@as(usize, 0), (try tight_mem.usage(WORK)).active_allocations);
}
