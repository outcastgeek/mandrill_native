const std = @import("std");
const fx = @import("effect");
const mem = fx.memory;

const META: mem.RegionId = mem.RegionId.named("fac_meta");
const WORK: mem.RegionId = mem.RegionId.named("fac_work");
const CLEANUP: mem.RegionId = mem.RegionId.named("fac_cleanup");
const OUTPUTS: mem.RegionId = mem.RegionId.named("fac_outputs");
const CONTROL_DOMAIN: fx.io.IoDomainId = fx.io.IoDomainId.named("fac_control");
const CPU_DOMAIN: fx.io.IoDomainId = fx.io.IoDomainId.named("fac_cpu");
const BLOCKING_DOMAIN: fx.io.IoDomainId = fx.io.IoDomainId.named("fac_blocking");

const fac_io_plan = fx.io.comptimeIoPlan(3, .{
    .control = CONTROL_DOMAIN,
    .domains = .{
        .{
            .id = CPU_DOMAIN,
            .kind = .threaded,
            .capabilities = .{ .threaded = true, .cpu_parallel = true },
            .region = WORK,
            .maximum_owned = 8,
        },
        .{
            .id = BLOCKING_DOMAIN,
            .kind = .threaded,
            .capabilities = .{ .threaded = true, .blocking_safe = true },
            .region = WORK,
            .maximum_owned = 8,
        },
        .{
            .id = CONTROL_DOMAIN,
            .kind = .threaded,
            .capabilities = .{ .threaded = true, .control = true },
            .region = CLEANUP,
            .maximum_owned = 8,
        },
    },
});
const PrepIo = fx.io.PreparingIo(3, fac_io_plan);
const IoTopo = fx.io.IoTopology(3, fac_io_plan);

const fac_meta_bytes = mem.demand.partitionBytes(true, 4, &.{});
const fac_work_bytes = mem.demand.partitionBytes(false, 4, &.{
    PrepIo.taskPoolAllocationSpec(CPU_DOMAIN),
    PrepIo.taskPoolAllocationSpec(BLOCKING_DOMAIN),
    mem.AllocationSpec.slice(u8, 256 * 1024, @alignOf(u64)),
});
const fac_cleanup_bytes = mem.demand.partitionBytes(false, 4, &.{
    PrepIo.headerAllocationSpec(),
    PrepIo.taskPoolAllocationSpec(CONTROL_DOMAIN),
    mem.AllocationSpec.slice(u8, 128 * 1024, @alignOf(u64)),
});
const fac_output_bytes = mem.demand.partitionBytes(false, 4, &.{
    mem.SlotPool(mem.Text).storageSpec(4),
    mem.AllocationSpec.slice(u8, 4 * 256, 1),
});
const fac_plan = mem.comptimePlan(4, .{
    .total = mem.Bytes.new(mem.demand.sumBytes(&.{ fac_meta_bytes, fac_work_bytes, fac_cleanup_bytes, fac_output_bytes })),
    .policy = .bounded_allocation,
    .metadata_region = META,
    .partitions = .{
        .{ .id = META, .capacity = mem.Bytes.new(fac_meta_bytes) },
        .{ .id = WORK, .capacity = mem.Bytes.new(fac_work_bytes) },
        .{ .id = CLEANUP, .capacity = mem.Bytes.new(fac_cleanup_bytes) },
        .{ .id = OUTPUTS, .capacity = mem.Bytes.new(fac_output_bytes) },
    },
});
var fac_backing: mem.StaticBacking(4, fac_plan) = .{};

const E = enum { expected, syntax, shape };
const Env = struct {
    memory: mem.Memory,
    work_region: mem.RegionId,
    cleanup_region: mem.RegionId,
    io: IoTopo,
    cancellation: *fx.Cancellation,
    count: *std.atomic.Value(usize),
    released: *std.atomic.Value(usize),
    clock: fx.Clock,
    json: []const u8 = "23",
};
const P = fx.Effect(u32, E, Env);
const Unit = fx.Effect(void, E, Env);

fn increment(value: u32) P {
    return P.succeed(value + 1);
}
fn unit(_: u32) Unit {
    return Unit.succeed({});
}
fn recovery(_: E) P {
    return P.succeed(17);
}
fn mapped(_: E) u32 {
    return 9;
}
fn countFn(env: *const Env) fx.Exit(u32, E) {
    return .{ .success = @intCast(env.count.fetchAdd(1, .monotonic)) };
}
fn failOnce(env: *const Env) fx.Exit(u32, E) {
    return if (env.count.fetchAdd(1, .monotonic) == 0) .{ .fail = .expected } else .{ .success = 3 };
}

test "sequential collection, error mapping and bounded retry retain typed outcomes" {
    var prep = try mem.PreparingMemory.prepareBorrowed(4, fac_plan, fac_backing.slice());
    var prep_io = try PrepIo.prepare(&prep, .{});
    var topo = prep_io.seal();
    defer topo.deinit();
    var memory = prep.seal();
    defer memory.release();

    var cancellation: fx.Cancellation = .{};
    var count: std.atomic.Value(usize) = .init(0);
    var released: std.atomic.Value(usize) = .init(0);
    const control_io = topo.controlIo();
    const io_clock = fx.IoClock.init(control_io);
    const env: Env = .{
        .memory = memory,
        .work_region = WORK,
        .cleanup_region = CLEANUP,
        .io = topo,
        .cancellation = &cancellation,
        .count = &count,
        .released = &released,
        .clock = io_clock.clock(),
    };
    const zipped = comptime P.succeed(1).zip(P.succeed(2));
    const pair = fx.run(&env, zipped).success;
    try std.testing.expectEqual(@as(u32, 1), pair[0]);
    try std.testing.expectEqual(@as(u32, 2), pair[1]);
    var all = fx.run(&env, P.forEach(u32, &.{ 1, 2, 3 }, increment));
    defer all.deinit();
    try std.testing.expectEqualSlices(u32, &.{ 2, 3, 4 }, all.success.items);
    var discarded = fx.run(&env, P.forEachDiscard(u32, &.{ 1, 2, 3 }, unit));
    defer discarded.deinit();
    try std.testing.expect(discarded == .success);
    const err = comptime P.fail(.expected).mapError(mapped);
    try std.testing.expectEqual(@as(u32, 9), fx.run(&env, err).fail);
    const caught = comptime P.fail(.expected).catchAll(recovery);
    try std.testing.expectEqual(@as(u32, 17), fx.run(&env, caught).success);
    const retry = comptime P.fromOutcome(failOnce).retry(fx.Schedule.Schedule.recurs(1));
    try std.testing.expectEqual(@as(u32, 3), fx.run(&env, retry).success);
}

test "schema parsing owns document views cleanly inside sealed regional memory" {
    var prep = try mem.PreparingMemory.prepareBorrowed(4, fac_plan, fac_backing.slice());
    var prep_io = try PrepIo.prepare(&prep, .{});
    var topo = prep_io.seal();
    defer topo.deinit();
    var memory = prep.seal();
    defer memory.release();

    var cancellation: fx.Cancellation = .{};
    var count: std.atomic.Value(usize) = .init(0);
    var released: std.atomic.Value(usize) = .init(0);
    const control_io = topo.controlIo();
    const io_clock = fx.IoClock.init(control_io);
    var env: Env = .{
        .memory = memory,
        .work_region = WORK,
        .cleanup_region = CLEANUP,
        .io = topo,
        .cancellation = &cancellation,
        .count = &count,
        .released = &released,
        .clock = io_clock.clock(),
    };
    const F = struct {
        fn decode(value: std.json.Value) fx.Result(u32, E) {
            if (value != .integer) return .{ .err = .shape };
            return .{ .ok = std.math.cast(u32, value.integer) orelse return .{ .err = .shape } };
        }
        fn text(environment: *const Env) []const u8 {
            return environment.json;
        }
        fn syntax(_: std.json.ParseError(std.json.Scanner)) E {
            return .syntax;
        }
    };
    const parser = comptime fx.Schema(u32, E).fromDecoder(F.decode).parse(Env, F.text, F.syntax);
    var parsed = fx.run(&env, parser);
    try std.testing.expectEqual(@as(u32, 23), parsed.success.value);
    parsed.deinit();
    env.json = "{";
    try std.testing.expectEqual(E.syntax, fx.run(&env, parser).fail);
    env.json = "{}";
    try std.testing.expectEqual(E.shape, fx.run(&env, parser).fail);
}

test "domain-tagged deferred, ref, latch, and queue operate strictly in sealed memory" {
    var prep = try mem.PreparingMemory.prepareBorrowed(4, fac_plan, fac_backing.slice());
    var prep_io = try PrepIo.prepare(&prep, .{});
    const alloc = try prep.allocator(WORK);
    var topo = prep_io.seal();
    defer topo.deinit();
    const D = fx.Deferred(u32, E, CONTROL_DOMAIN);
    var deferred = try D.prepare(alloc, topo.controlIo(), 4);
    defer deferred.deinit(alloc);
    var latch = try fx.Latch(CONTROL_DOMAIN).prepare(alloc, topo.controlIo());
    defer latch.deinit(alloc);
    const Q = fx.Queue(u32, CONTROL_DOMAIN);
    var queue = try Q.prepare(alloc, topo.controlIo(), 2, 2);
    defer queue.deinit(alloc);
    var memory = prep.seal();
    defer memory.release();

    try std.testing.expect(deferred.complete(.{ .success = 7 }));
    try std.testing.expect(!deferred.complete(.{ .success = 9 }));
    try std.testing.expectEqual(@as(u32, 7), deferred.awaitExit(null).success);

    var ref = fx.Ref(u32, CONTROL_DOMAIN).init(topo.controlIo(), 1);
    ref.set(2);
    try std.testing.expectEqual(@as(u32, 2), ref.get());

    latch.open();
    try std.testing.expect(latch.isOpen());

    try queue.offer(11, null);
    try std.testing.expectEqual(@as(u32, 11), try queue.take(null));
    queue.shutdown(false);
    try std.testing.expectError(error.Shutdown, queue.take(null));
}

test "independent CPU and blocking domains compose in ordered concurrent traversal" {
    var prep = try mem.PreparingMemory.prepareBorrowed(4, fac_plan, fac_backing.slice());
    var prep_io = try PrepIo.prepare(&prep, .{});
    var topo = prep_io.seal();
    defer topo.deinit();
    var memory = prep.seal();
    defer memory.release();

    var cancellation: fx.Cancellation = .{};
    var count: std.atomic.Value(usize) = .init(0);
    var released: std.atomic.Value(usize) = .init(0);
    const control_io = topo.controlIo();
    const io_clock = fx.IoClock.init(control_io);
    const env: Env = .{
        .memory = memory,
        .work_region = WORK,
        .cleanup_region = CLEANUP,
        .io = topo,
        .cancellation = &cancellation,
        .count = &count,
        .released = &released,
        .clock = io_clock.clock(),
    };
    const F = struct {
        fn work(environment: *const Env, _: ?*const fx.Cancellation) fx.Exit(u32, E) {
            return .{ .success = @intCast(environment.count.fetchAdd(1, .monotonic)) };
        }
    };
    const cpu = comptime P.onCpu(CPU_DOMAIN, F.work);
    const blocking = comptime P.onBlocking(BLOCKING_DOMAIN, F.work);
    const inputs = [_]P{ cpu, blocking };
    var running = fx.runAsync(CONTROL_DOMAIN, &env, P.allConcurrent(CPU_DOMAIN, 2, @as([]const P, &inputs)));
    defer running.deinit();
    var result = running.join();
    defer result.deinit();
    try std.testing.expect(result == .success);
    try std.testing.expectEqual(@as(usize, 2), result.success.items.len);
    try std.testing.expectEqual(@as(usize, 2), count.load(.acquire));
}

test "streams transform chunks, enforce limits and release iterators" {
    var prep = try mem.PreparingMemory.prepareBorrowed(4, fac_plan, fac_backing.slice());
    var prep_io = try PrepIo.prepare(&prep, .{});
    var topo = prep_io.seal();
    defer topo.deinit();
    var memory = prep.seal();
    defer memory.release();

    var cancellation: fx.Cancellation = .{};
    var count: std.atomic.Value(usize) = .init(0);
    var released: std.atomic.Value(usize) = .init(0);
    const control_io = topo.controlIo();
    const io_clock = fx.IoClock.init(control_io);
    const env: Env = .{
        .memory = memory,
        .work_region = WORK,
        .cleanup_region = CLEANUP,
        .io = topo,
        .cancellation = &cancellation,
        .count = &count,
        .released = &released,
        .clock = io_clock.clock(),
    };
    const Iterator = struct { index: u32 = 0 };
    const F = struct {
        fn create(environment: *const Env) fx.Exit(*Iterator, E) {
            const alloc = environment.memory.allocator(environment.work_region) catch
                return .{ .die = fx.Defect.out_of_memory("stream work region unavailable") };
            const iterator = alloc.create(Iterator) catch
                return .{ .die = fx.Defect.out_of_memory("stream iterator allocation failed") };
            iterator.* = .{};
            return .{ .success = iterator };
        }
        fn next(iterator: *const Iterator, environment: *const Env) fx.Exit(fx.Chunk(u32), E) {
            const mut = @constCast(iterator);
            if (mut.index >= 3) return .{ .success = .end };
            mut.index += 1;
            const alloc = environment.memory.allocator(environment.work_region) catch
                return .{ .die = fx.Defect.out_of_memory("stream work region unavailable") };
            const item = alloc.dupe(u32, &.{mut.index}) catch
                return .{ .die = fx.Defect.out_of_memory("stream item allocation failed") };
            return .{ .success = .{ .owned = .{ .items = item, .allocator = alloc } } };
        }
        fn pull(iterator: *Iterator) fx.Effect(fx.Chunk(u32), E, Env) {
            return fx.Effect(fx.Chunk(u32), E, Env).fromBorrowed(Iterator, iterator, next);
        }
        fn release(iterator: *Iterator) Unit {
            return Unit.fromBorrowed(Iterator, iterator, struct {
                fn destroy(value: *const Iterator, environment: *const Env) fx.Exit(void, E) {
                    const alloc = environment.memory.allocator(environment.work_region) catch
                        return .{ .die = fx.Defect.out_of_memory("stream work region unavailable") };
                    alloc.destroy(@constCast(value));
                    _ = environment.released.fetchAdd(1, .monotonic);
                    return .{ .success = {} };
                }
            }.destroy);
        }
    };
    const stream = comptime fx.Stream(u32, E, Env).fromManagedPull(
        fx.Effect(*Iterator, E, Env).fromOutcome(F.create),
        F.pull,
        F.release,
    ).mapEffect(u32, struct {
        fn call(value: u32, _: *const Env) P {
            return increment(value);
        }
    }.call);
    var collected = fx.run(&env, stream.runCollect(3));
    defer collected.deinit();
    try std.testing.expectEqualSlices(u32, &.{ 2, 3, 4 }, collected.success.items);
    try std.testing.expectEqual(@as(usize, 1), released.load(.acquire));
    var limited = fx.run(&env, stream.runCollect(2));
    defer limited.deinit();
    try std.testing.expect(limited == .die);
    try std.testing.expectEqual(@as(usize, 2), released.load(.acquire));
    var consumed = fx.run(&env, stream.runForEach(struct {
        fn call(value: u32, _: *const Env) Unit {
            return unit(value);
        }
    }.call));
    defer consumed.deinit();
    try std.testing.expect(consumed == .success);
}

test "layers provision typed dependencies and release partial construction" {
    var prep = try mem.PreparingMemory.prepareBorrowed(4, fac_plan, fac_backing.slice());
    var prep_io = try PrepIo.prepare(&prep, .{});
    var topo = prep_io.seal();
    defer topo.deinit();
    var memory = prep.seal();
    defer memory.release();

    var cancellation: fx.Cancellation = .{};
    var count: std.atomic.Value(usize) = .init(0);
    var released: std.atomic.Value(usize) = .init(0);
    const control_io = topo.controlIo();
    const io_clock = fx.IoClock.init(control_io);
    const env: Env = .{
        .memory = memory,
        .work_region = WORK,
        .cleanup_region = CLEANUP,
        .io = topo,
        .cancellation = &cancellation,
        .count = &count,
        .released = &released,
        .clock = io_clock.clock(),
    };
    const Services = struct { left: *u32, right: *u32 };
    const Acquire = fx.Effect(*u32, E, Env);
    const F = struct {
        fn acquire(environment: *const Env) fx.Exit(*u32, E) {
            const alloc = environment.memory.allocator(environment.work_region) catch
                return .{ .die = fx.Defect.out_of_memory("layer work region unavailable") };
            const allocated = alloc.create(u32) catch
                return .{ .die = fx.Defect.out_of_memory("layer item allocation failed") };
            allocated.* = @intCast(environment.count.fetchAdd(1, .monotonic) + 1);
            return .{ .success = allocated };
        }
        fn release(pointer: *u32) Unit {
            return Unit.fromBorrowed(u32, pointer, struct {
                fn releaseResource(value: *const u32, environment: *const Env) fx.Exit(void, E) {
                    const alloc = environment.memory.allocator(environment.work_region) catch
                        return .{ .die = fx.Defect.out_of_memory("layer work region unavailable") };
                    alloc.destroy(@constCast(value));
                    _ = environment.released.fetchAdd(1, .monotonic);
                    return .{ .success = {} };
                }
            }.releaseResource);
        }
        fn combine(left: *u32, right: *u32) Services {
            return .{ .left = left, .right = right };
        }
        fn read(services: *const Services) u32 {
            return services.left.* + services.right.*;
        }
    };
    const L = fx.Layer(Env, E, *u32);
    const left = comptime L.scoped(Acquire.fromOutcome(F.acquire), F.release);
    const right = comptime L.scoped(Acquire.fromOutcome(F.acquire), F.release);
    const merged = comptime left.merge(right, F.combine);
    const program = comptime merged.provideTo(fx.Effect(u32, E, Services).service(F.read));
    var result = fx.run(&env, program);
    defer result.deinit();
    try std.testing.expectEqual(@as(u32, 3), result.success);
    try std.testing.expectEqual(@as(usize, 2), released.load(.acquire));
    const failed = comptime left.merge(L.fromEffect(Acquire.fail(.expected)), F.combine).provideTo(fx.Effect(u32, E, Services).service(F.read));
    var failure = fx.run(&env, failed);
    defer failure.deinit();
    try std.testing.expectEqual(E.expected, failure.fail);
    try std.testing.expectEqual(@as(usize, 3), released.load(.acquire));
}

test "native console uses consumer TextLease buffers without OS heap" {
    var prep = try mem.PreparingMemory.prepareBorrowed(4, fac_plan, fac_backing.slice());
    var texts = try prep.texts(OUTPUTS, 2, 128);
    var memory = prep.seal();
    defer memory.release();

    var stdout_lease = try texts.tryCheckout();
    defer stdout_lease.release();
    var stderr_lease = try texts.tryCheckout();
    defer stderr_lease.release();
    var text_console = fx.TextConsole.init(&stdout_lease, &stderr_lease);
    const console = text_console.console();
    try std.testing.expect(console.writeLineOut("fixture") == .ok);
    try std.testing.expect(console.writeLineErr("error-fixture") == .ok);
    try std.testing.expectEqualStrings("fixture\n", stdout_lease.asStr());
    try std.testing.expectEqualStrings("error-fixture\n", stderr_lease.asStr());
}

test "manual clock prepares from sealed memory slab and advances virtual time" {
    var prep = try mem.PreparingMemory.prepareBorrowed(4, fac_plan, fac_backing.slice());
    var prep_io = try PrepIo.prepare(&prep, .{});
    const alloc = try prep.allocator(WORK);
    var topo = prep_io.seal();
    defer topo.deinit();
    var manual = try fx.ManualClock.prepare(alloc, topo.controlIo(), 4);
    defer manual.deinit();
    var memory = prep.seal();
    defer memory.release();
    try std.testing.expectEqual(@as(i128, 0), manual.nowNanoseconds());
    try manual.advance(.fromSeconds(5));
    try std.testing.expectEqual(@as(i128, 5 * std.time.ns_per_s), manual.nowNanoseconds());
    try std.testing.expectEqual(@as(usize, 0), manual.pendingSleepers());
}

test "native adapters and outcome conversions preserve channel selection" {
    var prep = try mem.PreparingMemory.prepareBorrowed(4, fac_plan, fac_backing.slice());
    var prep_io = try PrepIo.prepare(&prep, .{});
    var topo = prep_io.seal();
    defer topo.deinit();
    var memory = prep.seal();
    defer memory.release();

    var cancellation: fx.Cancellation = .{};
    var count: std.atomic.Value(usize) = .init(0);
    var released: std.atomic.Value(usize) = .init(0);
    const control_io = topo.controlIo();
    const io_clock = fx.IoClock.init(control_io);
    const env: Env = .{
        .memory = memory,
        .work_region = WORK,
        .cleanup_region = CLEANUP,
        .io = topo,
        .cancellation = &cancellation,
        .count = &count,
        .released = &released,
        .clock = io_clock.clock(),
    };
    const F = struct {
        fn nativeFailure(_: *const Env) error{Fixture}!u32 {
            return error.Fixture;
        }
        fn nativeSuccess(_: *const Env) error{Fixture}!u32 {
            return 21;
        }
        fn errorMap(_: error{Fixture}) E {
            return .expected;
        }
        fn release(environment: *const Env) void {
            _ = environment.released.fetchAdd(1, .monotonic);
        }
    };
    try std.testing.expectEqual(@as(u32, 7), fx.run(&env, P.fromResult(.{ .ok = 7 })).success);
    try std.testing.expectEqual(E.expected, fx.run(&env, P.fromOption(null, .expected)).fail);
    const failed = comptime P.trySync(F.nativeFailure, F.errorMap);
    try std.testing.expectEqual(E.expected, fx.run(&env, failed).fail);
    const native = comptime P.tryNative(F.nativeSuccess, F.errorMap);
    var running = fx.runAsync(CONTROL_DOMAIN, &env, native);
    defer running.deinit();
    var completed = running.join();
    defer completed.deinit();
    try std.testing.expectEqual(@as(u32, 21), completed.success);
    const either = comptime P.fail(.expected).either();
    var converted = fx.run(&env, either);
    defer converted.deinit();
    try std.testing.expectEqual(E.expected, converted.success.err);
    const option = comptime P.fail(.expected).option();
    try std.testing.expect(fx.run(&env, option).success == null);
    const interrupted = comptime Unit.interrupted().onInterrupt(Unit.sync(F.release));
    var cleaned = fx.run(&env, interrupted);
    defer cleaned.deinit();
    try std.testing.expect(cleaned == .interrupted);
    try std.testing.expectEqual(@as(usize, 1), released.load(.acquire));
}

test "borrowed schema decode and bounded custom schedules retain concrete types" {
    var prep = try mem.PreparingMemory.prepareBorrowed(4, fac_plan, fac_backing.slice());
    var prep_io = try PrepIo.prepare(&prep, .{});
    var topo = prep_io.seal();
    defer topo.deinit();
    var memory = prep.seal();
    defer memory.release();

    var cancellation: fx.Cancellation = .{};
    var count: std.atomic.Value(usize) = .init(0);
    var released: std.atomic.Value(usize) = .init(0);
    const control_io = topo.controlIo();
    const io_clock = fx.IoClock.init(control_io);
    const env: Env = .{
        .memory = memory,
        .work_region = WORK,
        .cleanup_region = CLEANUP,
        .io = topo,
        .cancellation = &cancellation,
        .count = &count,
        .released = &released,
        .clock = io_clock.clock(),
    };
    const F = struct {
        fn decode(value: std.json.Value) ?u32 {
            return if (value == .integer) std.math.cast(u32, value.integer) else null;
        }
        fn invalid(_: std.json.Value) E {
            return .shape;
        }
        fn step(state: u32, _: std.Io.Duration, _: f64) fx.Schedule.Decision(u32) {
            if (state == 2) return .{ .stop = state };
            return .{ .continue_with = .{ .output = state + 1, .delay = .zero } };
        }
    };
    const schema = comptime fx.Schema(u32, E).fromOptionDecoder(F.decode, F.invalid);
    var json: std.json.Value = .{ .integer = 4 };
    try std.testing.expectEqual(@as(u32, 4), fx.run(&env, schema.decode(Env, &json)).success);
    json = .null;
    try std.testing.expectEqual(E.shape, fx.run(&env, schema.decode(Env, &json)).fail);
    var bounded = fx.Schedule.Schedule.upTo(fx.Schedule.Schedule.spaced(.fromSeconds(1)), .fromSeconds(1));
    try std.testing.expect(bounded.step(.expected, .zero, 0) == .continue_with);
    try std.testing.expect(bounded.step(.expected, .fromSeconds(1), 0) == .stop);
    var custom = fx.Schedule.Schedule.unfold(u32, @as(u32, 0), F.step);
    try std.testing.expectEqual(@as(u32, 1), custom.step(.expected, .zero, 0).continue_with.output);
    try std.testing.expectEqual(@as(u32, 2), custom.step(.expected, .zero, 0).continue_with.output);
    try std.testing.expectEqual(@as(u32, 2), custom.step(.expected, .zero, 0).stop);
}
