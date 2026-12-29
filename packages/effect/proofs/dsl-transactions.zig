const std = @import("std");
const fx = @import("effect");
const mem = fx.memory;
const T = fx.TransactionBuilder;
const E = enum { expected };

const META: mem.RegionId = mem.RegionId.named("metadata");
const WORK: mem.RegionId = mem.RegionId.named("work");
const CONTROL: fx.io.IoDomainId = fx.io.IoDomainId.named("control");

const io_plan = fx.io.comptimeIoPlan(1, .{
    .control = CONTROL,
    .domains = .{
        .{
            .id = CONTROL,
            .kind = .threaded,
            .capabilities = .{ .threaded = true, .control = true },
            .region = WORK,
            .maximum_owned = 4,
        },
    },
});
const PrepIo = fx.io.PreparingIo(1, io_plan);
const IoTopo = fx.io.IoTopology(1, io_plan);

const META_BYTES = mem.demand.partitionBytes(true, 2, &.{});
const WORK_BYTES = mem.demand.partitionBytes(false, 2, &.{
    PrepIo.headerAllocationSpec(),
    PrepIo.taskPoolAllocationSpec(CONTROL),
    mem.AllocationSpec.slice(u8, 4096, 16),
});
const TOTAL_BYTES = mem.demand.sumBytes(&.{ META_BYTES, WORK_BYTES });

const memory_plan = mem.comptimePlan(2, .{
    .total = mem.Bytes.new(TOTAL_BYTES),
    .policy = .bounded_allocation,
    .metadata_region = META,
    .partitions = .{
        .{ .id = META, .capacity = mem.Bytes.new(META_BYTES) },
        .{ .id = WORK, .capacity = mem.Bytes.new(WORK_BYTES) },
    },
});

const R = struct {
    memory: mem.Memory,
    work_region: mem.RegionId = WORK,
    io: IoTopo,
    domain: *fx.TransactionDomain,
};

fn select(env: *const R) *fx.TransactionDomain {
    return env.domain;
}

const Harness = struct {
    backing: mem.StaticBacking(2, memory_plan) = .{},
    io_topo: IoTopo = undefined,
    memory: mem.Memory = undefined,

    fn init(self: *Harness) !void {
        var prep = try mem.PreparingMemory.prepareBorrowed(2, memory_plan, self.backing.slice());
        var prep_io = try PrepIo.prepare(&prep, .{});
        self.io_topo = prep_io.seal();
        self.memory = prep.seal();
    }

    fn deinit(self: *Harness) void {
        self.io_topo.deinit();
        self.memory.release();
    }
};

test "TX-01 TX-03 INF-06 COMP-02 inferred transaction captures share one journal and compose as Effect" {
    var h: Harness = .{};
    try h.init();
    defer h.deinit();

    var domain = fx.TransactionDomain.initWithIo(h.io_topo.controlIo());
    defer domain.deinit();
    var cell = fx.TransactionRef(u32).init(&domain, 3);
    const Callback = struct {
        fn add(value: u32) u64 {
            return value + 1;
        }
        fn write(capture: anytype, value: u64) @TypeOf(T.write(u32, E, capture.cell, 0)) {
            return T.write(u32, E, capture.cell, @intCast(value));
        }
    };
    const read = T.read(u32, E, &cell);
    const mapped = T.map(read, Callback.add);
    const described = T.bindCaptured(mapped, .{ .cell = &cell }, Callback.write);
    const effect = T.atomic(&described, select);
    comptime {
        if (@TypeOf(effect) != fx.Effect(void, fx.TransactionError(E), R)) @compileError("atomic boundary must retain exact Effect");
    }
    const env: R = .{ .memory = h.memory, .work_region = WORK, .io = h.io_topo, .domain = &domain };
    try std.testing.expect(fx.run(&env, effect) == .success);
    try std.testing.expectEqual(@as(u32, 4), cell.value);
}

test "TX-01 INF-06 mapped transaction errors preserve the existing borrowed failure payload contract" {
    var h: Harness = .{};
    try h.init();
    defer h.deinit();

    const Mapper = struct {
        const detail: u8 = 23;
        fn map(_: E) *const u8 {
            return &detail;
        }
    };
    var domain = fx.TransactionDomain.initWithIo(h.io_topo.controlIo());
    defer domain.deinit();
    const source = T.fail(u32, E, E.expected);
    const mapped = T.mapError(source, Mapper.map);
    const described = T.atomic(&mapped, select);
    comptime {
        if (@TypeOf(described) != fx.Effect(u32, fx.TransactionError(*const u8), R)) @compileError("mapped error evidence must remain the exact ordinary Effect channel");
    }
    const env: R = .{ .memory = h.memory, .work_region = WORK, .io = h.io_topo, .domain = &domain };
    var owned_described = described;
    const summary = owned_described.mapErrorOwned(&env, struct {
        fn map(err: fx.TransactionError(*const u8)) fx.TransactionError(usize) {
            return switch (err) {
                .domain => |ptr| .{ .domain = @intFromPtr(ptr) },
                .cross_domain => .cross_domain,
                .mutable_alias => .mutable_alias,
                .invalid_policy => .invalid_policy,
                .unavailable => .unavailable,
                .conflict_limit => .conflict_limit,
                .version_exhausted => .version_exhausted,
                .empty_retry_read_set => .empty_retry_read_set,
            };
        }
    }.map);
    var result = fx.run(&env, summary);
    defer result.deinit();
    try std.testing.expect(result == .fail and result.fail == .domain);
    try std.testing.expectEqual(@intFromPtr(&Mapper.detail), result.fail.domain);
}
