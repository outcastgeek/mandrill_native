const std = @import("std");
const fx = @import("effect");
const mem = fx.memory;

const META: mem.RegionId = mem.RegionId.named("mp_meta");
const WORK: mem.RegionId = mem.RegionId.named("mp_work");
const CLEANUP: mem.RegionId = mem.RegionId.named("mp_cleanup");
const ASYNC_DOMAIN: fx.io.IoDomainId = fx.io.IoDomainId.named("mp_async");
const CPU_DOMAIN: fx.io.IoDomainId = fx.io.IoDomainId.named("mp_cpu");
const BLOCKING_DOMAIN: fx.io.IoDomainId = fx.io.IoDomainId.named("mp_blocking");
const CONTROL_DOMAIN: fx.io.IoDomainId = fx.io.IoDomainId.named("mp_control");

const mp_io_plan = fx.io.comptimeIoPlan(4, .{
    .control = CONTROL_DOMAIN,
    .domains = .{
        .{
            .id = ASYNC_DOMAIN,
            .kind = .threaded,
            .capabilities = .{ .threaded = true, .cpu_parallel = true, .blocking_safe = true },
            .region = WORK,
            .maximum_owned = 4,
        },
        .{
            .id = CPU_DOMAIN,
            .kind = .threaded,
            .capabilities = .{ .threaded = true, .cpu_parallel = true },
            .region = WORK,
            .maximum_owned = 2,
        },
        .{
            .id = BLOCKING_DOMAIN,
            .kind = .threaded,
            .capabilities = .{ .threaded = true, .blocking_safe = true },
            .region = WORK,
            .maximum_owned = 2,
        },
        .{
            .id = CONTROL_DOMAIN,
            .kind = .threaded,
            .capabilities = .{ .threaded = true, .control = true },
            .region = CLEANUP,
            .maximum_owned = 2,
        },
    },
});
const PrepIo = fx.io.PreparingIo(4, mp_io_plan);
const IoTopo = fx.io.IoTopology(4, mp_io_plan);

const E = enum { io, malformed, lookup };
const Mode = enum { success, failure, cancellation };
const Env = struct {
    memory: mem.Memory,
    work_region: mem.RegionId,
    cleanup_region: mem.RegionId,
    io: IoTopo,
    cancellation: *fx.Cancellation,
    dir: std.Io.Dir,
    mode: Mode,
    counters: *Counters,
};
const Counters = struct {
    acquired: std.atomic.Value(usize) = .init(0),
    released: std.atomic.Value(usize) = .init(0),
    fetched: std.atomic.Value(usize) = .init(0),
    parsed: std.atomic.Value(usize) = .init(0),
    queried: std.atomic.Value(usize) = .init(0),
    saved: std.atomic.Value(usize) = .init(0),
    active: std.atomic.Value(usize) = .init(0),
    peak: std.atomic.Value(usize) = .init(0),
    arrivals: std.atomic.Value(usize) = .init(0),
    ready: std.Io.Event = .unset,

    fn enter(self: *@This()) void {
        const active = self.active.fetchAdd(1, .acq_rel) + 1;
        var peak = self.peak.load(.acquire);
        while (peak < active) {
            if (self.peak.cmpxchgWeak(peak, active, .acq_rel, .acquire)) |changed| peak = changed else break;
        }
    }
};
const Found = struct { session: *Session, value: u32 };
const Query = fx.Effect(Found, E, Env);
const Session = struct {
    allocator: std.mem.Allocator,
    buffer: [32]u8 = undefined,
    len: usize = 0,
    value: u32 = 0,
    total: u32 = 0,
    queries: [3]Query = undefined,
};
const S = fx.Effect(*Session, E, Env);
const P = fx.Effect(u32, E, Env);
const Unit = fx.Effect(void, E, Env);

const mp_meta_bytes = mem.demand.partitionBytes(true, 3, &.{});
const mp_work_bytes = mem.demand.partitionBytes(false, 3, &.{
    PrepIo.taskPoolAllocationSpec(ASYNC_DOMAIN),
    PrepIo.taskPoolAllocationSpec(CPU_DOMAIN),
    PrepIo.taskPoolAllocationSpec(BLOCKING_DOMAIN),
    mem.AllocationSpec.of(Session, 4),
    mem.AllocationSpec.of(u64, 4096),
});
const mp_cleanup_bytes = mem.demand.partitionBytes(false, 3, &.{
    PrepIo.headerAllocationSpec(),
    PrepIo.taskPoolAllocationSpec(CONTROL_DOMAIN),
    mem.AllocationSpec.of(u64, 2048),
});
const mp_total_bytes = mem.demand.sumBytes(&.{ mp_meta_bytes, mp_work_bytes, mp_cleanup_bytes });
const mp_mem_plan = mem.comptimePlan(3, .{
    .total = mem.Bytes.new(mp_total_bytes),
    .policy = .bounded_allocation,
    .metadata_region = META,
    .partitions = .{
        .{ .id = META, .capacity = mem.Bytes.new(mp_meta_bytes) },
        .{ .id = WORK, .capacity = mem.Bytes.new(mp_work_bytes) },
        .{ .id = CLEANUP, .capacity = mem.Bytes.new(mp_cleanup_bytes) },
    },
});
var mp_backing: mem.StaticBacking(3, mp_mem_plan) = .{};

const F = struct {
    fn acquire(env: *const Env) fx.Exit(*Session, E) {
        const alloc = env.memory.allocator(env.work_region) catch
            return .{ .die = fx.Defect.out_of_memory("mixed pipeline work region unavailable") };
        const session = alloc.create(Session) catch
            return .{ .die = fx.Defect.out_of_memory("mixed pipeline session allocation failed") };
        session.* = .{ .allocator = alloc };
        _ = env.counters.acquired.fetchAdd(1, .monotonic);
        return .{ .success = session };
    }
    fn fetch(session: *const Session, env: *const Env) fx.Exit(*Session, E) {
        const owned = @constCast(session);
        const bytes = env.dir.readFile(env.io.io(BLOCKING_DOMAIN), "request", &owned.buffer) catch return .{ .fail = .io };
        owned.len = bytes.len;
        _ = env.counters.fetched.fetchAdd(1, .monotonic);
        return .{ .success = owned };
    }
    fn parse(session: *const Session, env: *const Env, token: ?*const fx.Cancellation) fx.Exit(*Session, E) {
        if (token) |t| if (t.isRequested()) return .interrupted;
        const owned = @constCast(session);
        owned.value = std.fmt.parseInt(u32, owned.buffer[0..owned.len], 10) catch return .{ .fail = .malformed };
        _ = env.counters.parsed.fetchAdd(1, .monotonic);
        return .{ .success = owned };
    }
    fn parsed(session: *Session, _: *const Env) S {
        return S.fromNativeCancellableBorrowed(Session, session, parse);
    }
    fn meet(env: *const Env, token: ?*const fx.Cancellation) bool {
        const io = env.io.controlIo();
        const arrived = env.counters.arrivals.fetchAdd(1, .acq_rel) + 1;
        if (arrived == 2) env.counters.ready.set(io);
        env.counters.ready.waitTimeout(io, .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } }) catch return false;
        if (env.mode == .cancellation) {
            const Wait = struct {
                io: std.Io,
                ready: std.Io.Event = .unset,
                fn wake(data: *anyopaque) void {
                    const self: *@This() = @ptrCast(@alignCast(data));
                    self.ready.set(self.io);
                }
            };
            var waiter: Wait = .{ .io = io };
            var registration: fx.Cancellation.Registration = undefined;
            @constCast(token.?).register(&registration, @ptrCast(&waiter), Wait.wake);
            defer registration.unregister();
            waiter.ready.waitUncancelable(io);
        }
        return true;
    }
    fn ioLookup(session: *const Session, env: *const Env, token: ?*const fx.Cancellation) fx.Exit(Found, E) {
        env.counters.enter();
        defer _ = env.counters.active.fetchSub(1, .acq_rel);
        _ = env.counters.queried.fetchAdd(1, .monotonic);
        if (!meet(env, token)) return .{ .die = fx.Defect.init(.explicit, "mixed I/O/CPU progress barrier timed out") };
        if (token.?.isRequested()) return .interrupted;
        var buffer: [32]u8 = undefined;
        const bytes = env.dir.readFile(env.io.io(BLOCKING_DOMAIN), "lookup", &buffer) catch return .{ .fail = .io };
        const value = std.fmt.parseInt(u32, bytes, 10) catch return .{ .fail = .malformed };
        return .{ .success = .{ .session = @constCast(session), .value = value + session.value } };
    }
    fn score(session: *const Session, env: *const Env, token: ?*const fx.Cancellation) fx.Exit(Found, E) {
        env.counters.enter();
        defer _ = env.counters.active.fetchSub(1, .acq_rel);
        _ = env.counters.queried.fetchAdd(1, .monotonic);
        if (!meet(env, token)) return .{ .die = fx.Defect.init(.explicit, "mixed CPU/I/O progress barrier timed out") };
        if (token) |t| if (t.isRequested()) return .interrupted;
        if (env.mode == .failure) return .{ .fail = .lookup };
        return .{ .success = .{ .session = @constCast(session), .value = session.value * 2 } };
    }
    fn blocking(session: *const Session, env: *const Env, token: ?*const fx.Cancellation) fx.Exit(Found, E) {
        env.counters.enter();
        defer _ = env.counters.active.fetchSub(1, .acq_rel);
        _ = env.counters.queried.fetchAdd(1, .monotonic);
        if (token) |t| if (t.isRequested()) return .interrupted;
        const io = env.io.io(BLOCKING_DOMAIN);
        var file = env.dir.openFile(io, "lookup", .{}) catch return .{ .fail = .io };
        defer file.close(io);
        var buffer: [32]u8 = undefined;
        const len = file.readPositionalAll(io, &buffer, 0) catch return .{ .fail = .io };
        const value = std.fmt.parseInt(u32, buffer[0..len], 10) catch return .{ .fail = .malformed };
        return .{ .success = .{ .session = @constCast(session), .value = value } };
    }
    fn lookup(session: *Session, _: *const Env) fx.Effect(fx.OwnedSlice(Found), E, Env) {
        session.queries = .{
            Query.fromNativeCancellableBorrowed(Session, session, ioLookup),
            Query.fromNativeCancellableBorrowed(Session, session, score),
            Query.fromNativeCancellableBorrowed(Session, session, blocking),
        };
        return Query.allConcurrent(ASYNC_DOMAIN, 2, @as([]const Query, &session.queries));
    }
    fn saved(values: fx.OwnedSlice(Found), _: *const Env) P {
        var owned = values;
        defer owned.deinit();
        const session = owned.items[0].session;
        session.total = 0;
        for (owned.items) |item| session.total += item.value;
        return P.fromNativeBorrowed(Session, session, save);
    }
    fn save(session: *const Session, env: *const Env) fx.Exit(u32, E) {
        var buffer: [32]u8 = undefined;
        const bytes = std.fmt.bufPrint(&buffer, "{d}", .{session.total}) catch unreachable;
        env.dir.writeFile(env.io.io(BLOCKING_DOMAIN), .{ .sub_path = "saved", .data = bytes }) catch return .{ .fail = .io };
        _ = env.counters.saved.fetchAdd(1, .monotonic);
        return .{ .success = session.total };
    }
    fn body(session: *Session, env: *const Env) P {
        var fetched = S.fromNativeBorrowed(Session, session, fetch);
        var parsed_program = fetched.flatMapOwned(env, *Session, parsed);
        var lookups = parsed_program.flatMapOwned(env, fx.OwnedSlice(Found), lookup);
        return lookups.flatMapOwned(env, u32, saved);
    }
    fn release(session: *Session, _: fx.PrimaryOutcome(E)) Unit {
        return Unit.fromBorrowed(Session, session, struct {
            fn close(value: *const Session, env: *const Env) fx.Exit(void, E) {
                value.allocator.destroy(@constCast(value));
                _ = env.counters.released.fetchAdd(1, .monotonic);
                return .{ .success = {} };
            }
        }.close);
    }
};
const pipeline = S.fromOutcome(F.acquire).acquireRelease(F.body, F.release);

fn runCase(comptime program: P, mode: Mode, malformed: bool, iterations: usize) !void {
    var prep = try mem.PreparingMemory.prepareBorrowed(3, mp_mem_plan, mp_backing.slice());
    var prep_io = try PrepIo.prepare(&prep, .{});
    var io_topo = prep_io.seal();
    defer io_topo.deinit();
    var memory = prep.seal();
    defer memory.release();

    const control_io = io_topo.controlIo();
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    try temp.dir.writeFile(control_io, .{ .sub_path = "lookup", .data = "3" });
    const workload_seed = 0xeffec7;
    var random = std.Random.DefaultPrng.init(workload_seed);
    const baseline = (try memory.usage(WORK)).active_allocations;
    for (0..iterations) |_| {
        const input = random.random().intRangeAtMost(u32, 1, 100);
        const expected = input * 3 + 6;
        var request_buffer: [32]u8 = undefined;
        const request = try std.fmt.bufPrint(&request_buffer, "{d}", .{input});
        try temp.dir.writeFile(control_io, .{ .sub_path = "request", .data = if (malformed) "invalid" else request });
        var cancellation: fx.Cancellation = .{};
        var counters: Counters = .{};
        const env: Env = .{
            .memory = memory,
            .work_region = WORK,
            .cleanup_region = CLEANUP,
            .io = io_topo,
            .cancellation = &cancellation,
            .dir = temp.dir,
            .mode = mode,
            .counters = &counters,
        };
        {
            var running = fx.runAsync(CONTROL_DOMAIN, &env, program);
            defer running.deinit();
            if (mode == .cancellation) {
                try counters.ready.waitTimeout(control_io, .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } });
                cancellation.request();
            }
            var result = running.join();
            defer result.deinit();
            if (malformed) try std.testing.expectEqual(E.malformed, result.fail) else switch (mode) {
                .success => {
                    try std.testing.expectEqual(expected, result.success);
                    var output: [32]u8 = undefined;
                    var expected_buffer: [32]u8 = undefined;
                    try std.testing.expectEqualStrings(
                        try std.fmt.bufPrint(&expected_buffer, "{d}", .{expected}),
                        try temp.dir.readFile(control_io, "saved", &output),
                    );
                    try std.testing.expectEqual(@as(usize, 3), counters.queried.load(.acquire));
                },
                .failure => try std.testing.expectEqual(E.lookup, result.fail),
                .cancellation => try std.testing.expect(result == .interrupted),
            }
            try std.testing.expectEqual(@as(usize, @intFromBool(mode == .success and !malformed)), counters.saved.load(.acquire));
        }
        try std.testing.expectEqual(@as(usize, 1), counters.released.load(.acquire));
        try std.testing.expectEqual(counters.acquired.load(.acquire), counters.released.load(.acquire));
        try std.testing.expectEqual(@as(usize, 0), counters.active.load(.acquire));
        try std.testing.expect(cancellation.first == null);
        try std.testing.expectEqual(baseline, (try memory.usage(WORK)).active_allocations);
        if (!malformed) try std.testing.expectEqual(@as(usize, 2), counters.peak.load(.acquire));
        try std.testing.expectEqual(@as(usize, 0), io_topo.taskPoolUsage(ASYNC_DOMAIN).active);
        try std.testing.expectEqual(@as(usize, 0), io_topo.taskPoolUsage(CPU_DOMAIN).active);
        try std.testing.expectEqual(@as(usize, 0), io_topo.taskPoolUsage(BLOCKING_DOMAIN).active);
    }
}

test "dependent I/O fetch CPU parse bounded I/O CPU blocking lookup and I/O save" {
    try runCase(pipeline, .success, false, 1);
    try runCase(pipeline, .failure, false, 1);
    try runCase(pipeline, .cancellation, false, 1);
    try runCase(pipeline, .success, true, 1);
}

test "resource builder supplies the current environment to dependent continuations" {
    const B = fx.EffectBuilder(E, Env);
    const use = struct {
        fn body(resource: fx.ResourceValue(*Session), env: *const Env) P {
            return F.body(resource.value, env);
        }
    }.body;
    const built = comptime B.bind(fx.resource(S.fromOutcome(F.acquire), F.release), use);
    try runCase(built, .success, false, 1);
}

test "sustained mixed workload returns allocations jobs and registrations to baseline" {
    try runCase(pipeline, .success, false, 64);
}
