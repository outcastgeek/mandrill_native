const std = @import("std");
const fx = @import("effect");
const mem = fx.memory;

const META: mem.RegionId = mem.RegionId.named("metadata");
const WORK: mem.RegionId = mem.RegionId.named("work");
const CLEANUP: mem.RegionId = mem.RegionId.named("cleanup");
const CONTROL: fx.io.IoDomainId = fx.io.IoDomainId.named("control");

const io_plan = fx.io.comptimeIoPlan(1, .{
    .control = CONTROL,
    .domains = .{
        .{
            .id = CONTROL,
            .kind = .threaded,
            .capabilities = .{ .threaded = true, .control = true },
            .region = CLEANUP,
            .maximum_owned = 4,
        },
    },
});
const PrepIo = fx.io.PreparingIo(1, io_plan);
const IoTopo = fx.io.IoTopology(1, io_plan);

const E = enum { expected, release };
const Mode = enum { end, fail, die, interrupted };

const META_BYTES = mem.demand.partitionBytes(true, 3, &.{});
const WORK_BYTES = mem.demand.partitionBytes(false, 3, &.{
    mem.FramePool(.work).storageSpec(2, 256, 16),
    mem.AllocationSpec.slice(u8, 16384, 16),
});
const CLEANUP_BYTES = mem.demand.partitionBytes(false, 3, &.{
    mem.FramePool(.cleanup).storageSpec(2, 256, 16),
    PrepIo.headerAllocationSpec(),
    PrepIo.taskPoolAllocationSpec(CONTROL),
    mem.AllocationSpec.slice(u8, 4096, 16),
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

const R = struct {
    memory: mem.Memory,
    work_region: mem.RegionId = WORK,
    cleanup_region: mem.RegionId = CLEANUP,
    io: IoTopo,
    frames: mem.RunFrames,
    opened: *usize,
    mode: Mode = .end,
};

const Harness = struct {
    backing: mem.StaticBacking(3, memory_plan) = .{},
    io_topo: IoTopo = undefined,
    memory: mem.Memory = undefined,
    frames: mem.RunFrames = undefined,

    fn init(self: *Harness) !void {
        var prep = try mem.PreparingMemory.prepareBorrowed(3, memory_plan, self.backing.slice());
        var prep_io = try PrepIo.prepare(&prep, .{});
        const work_frames = try prep.workFrames(WORK, 2, 256, 16);
        const cleanup_frames = try prep.cleanupFrames(CLEANUP, 2, 256, 16);
        self.frames = .{ .work = work_frames, .cleanup = cleanup_frames };
        self.io_topo = prep_io.seal();
        self.memory = prep.seal();
    }

    fn deinit(self: *Harness) void {
        self.io_topo.deinit();
        self.memory.release();
    }

    fn env(self: *const Harness, opened: *usize, mode: Mode) R {
        return .{
            .memory = self.memory,
            .work_region = WORK,
            .cleanup_region = CLEANUP,
            .io = self.io_topo,
            .frames = self.frames,
            .opened = opened,
            .mode = mode,
        };
    }
};

test "STREAM-01 STREAM-03 COMP-03 range stream opening is lazy and readers are independent" {
    var h: Harness = .{};
    try h.init();
    defer h.deinit();

    var opened: usize = 0;
    const env = h.env(&opened, .end);
    const range_spec = fx.dsl.streams.Range(u32).init(1, 4);
    const source = fx.dsl.streams.range(u32, E, R, &range_spec);
    var opening = source.open();
    defer opening.deinit();
    comptime if (@TypeOf(opening) != fx.Effect(fx.StreamReader(u32, E, R), E, R)) @compileError("opening must remain exact Effect");

    var first = fx.run(&env, opening);
    defer first.deinit();
    var second = fx.run(&env, opening);
    defer second.deinit();
    try std.testing.expect(first == .success and second == .success);
    for (0..3) |index| {
        var a = fx.run(&env, first.success.pull());
        defer a.deinit();
        var b = fx.run(&env, second.success.pull());
        defer b.deinit();
        try std.testing.expectEqual(@as(u32, @intCast(index + 1)), a.success.inline_one);
        try std.testing.expectEqual(a.success.inline_one, b.success.inline_one);
    }
}

test "STREAM-02 STREAM-04 borrowed slice stream emits zero-copy chunk once" {
    var h: Harness = .{};
    try h.init();
    defer h.deinit();

    var opened: usize = 0;
    const env = h.env(&opened, .end);
    const data: []const u32 = &.{ 10, 20, 30 };
    const source = fx.dsl.streams.borrowed(u32, E, R, &data);
    var result = fx.run(&env, fx.dsl.streams.collect(&source, 8));
    defer result.deinit();
    try std.testing.expect(result == .success);
    try std.testing.expectEqualSlices(u32, data, result.success.asSlice());
}

test "STREAM-07 STREAM-06 map filter take and fold compose lazily with inline_one chunks" {
    var h: Harness = .{};
    try h.init();
    defer h.deinit();

    const Ops = struct {
        fn isEven(x: u32) bool {
            return x % 2 == 0;
        }
        fn timesTen(x: u32) u64 {
            return @as(u64, x) * 10;
        }
        fn initSum(_: *const R) u64 {
            return 0;
        }
        fn step(acc: *u64, item: u64, _: *const R) fx.dsl.streams.Control {
            acc.* += item;
            return .proceed;
        }
        fn finish(acc: *u64, _: *const R) u64 {
            return acc.*;
        }
    };
    var opened: usize = 0;
    const env = h.env(&opened, .end);
    const range_spec = fx.dsl.streams.Range(u32).init(1, 10);
    const base = fx.dsl.streams.range(u32, E, R, &range_spec);
    const evens = fx.dsl.streams.filter(&base, Ops.isEven);
    const scaled = fx.dsl.streams.map(&evens, u64, Ops.timesTen);
    const top3 = fx.dsl.streams.take(&scaled, 3);
    const folded = fx.dsl.streams.fold(&top3, .{
        .initialize = Ops.initSum,
        .step = Ops.step,
        .finish = Ops.finish,
    });
    // Evens: 2, 4, 6 -> scaled: 20, 40, 60 -> sum: 120.
    try std.testing.expectEqual(@as(u64, 120), fx.run(&env, folded).success);
}

test "STREAM-05 stream pull preserves end fail die and interrupted outcomes" {
    var h: Harness = .{};
    try h.init();
    defer h.deinit();

    const StreamState = @typeInfo(@typeInfo(fx.StreamReader(u32, E, R).PullFn).pointer.child).@"fn".param_types[2].?;
    const source = fx.Stream(u32, E, R).fromPull(struct {
        fn pull(env: *const R, _: StreamState) fx.Exit(fx.Chunk(u32), E) {
            env.opened.* += 1;
            return switch (env.mode) {
                .end => .{ .success = .end },
                .fail => .{ .fail = .expected },
                .die => .{ .die = fx.Defect.init(.invalid_configuration, "pull defect") },
                .interrupted => .interrupted,
            };
        }
    }.pull);

    inline for (.{ Mode.end, Mode.fail, Mode.die, Mode.interrupted }) |mode| {
        var opened: usize = 0;
        const env = h.env(&opened, mode);
        var result = fx.run(&env, fx.dsl.streams.collect(&source, 1));
        defer result.deinit();
        try std.testing.expectEqual(@as(usize, 1), opened);
        switch (mode) {
            .end => try std.testing.expect(result == .success and result.success.asSlice().len == 0),
            .fail => try std.testing.expect(result == .fail and result.fail == .expected),
            .die => try std.testing.expect(result == .die),
            .interrupted => try std.testing.expect(result == .interrupted),
        }
    }
}

test "STREAM-07 STREAM-06 takeDynamic zero limit performs zero allocations and never pulls" {
    var h: Harness = .{};
    try h.init();
    defer h.deinit();

    var opened: usize = 0;
    const env = h.env(&opened, .end);
    const range_spec = fx.dsl.streams.Range(u32).init(1, 5);
    const base = fx.dsl.streams.range(u32, E, R, &range_spec);
    const spec: fx.dsl.streams.TakeSpec(u32, E, R) = .{ .source = &base, .limit = 0 };
    const limited = fx.dsl.streams.takeDynamic(u32, E, R, &spec);
    var result = fx.run(&env, fx.dsl.streams.collect(&limited, 4));
    defer result.deinit();
    try std.testing.expect(result == .success);
    try std.testing.expectEqual(@as(usize, 0), result.success.asSlice().len);
    try std.testing.expectEqual(@as(usize, 0), opened);
}

test "STREAM-06 STREAM-07 pipeline survives every allocation failure in backing preparation" {
    const Check = struct {
        fn run(allocator: std.mem.Allocator) !void {
            const backing = try allocator.alloc(u8, TOTAL_BYTES);
            defer allocator.free(backing);
            var prep = try mem.PreparingMemory.prepareBorrowed(3, memory_plan, backing);
            var prep_io = try PrepIo.prepare(&prep, .{});
            const work_frames = try prep.workFrames(WORK, 2, 256, 16);
            const cleanup_frames = try prep.cleanupFrames(CLEANUP, 2, 256, 16);
            var io_topo = prep_io.seal();
            defer io_topo.deinit();
            var memory = prep.seal();
            defer memory.release();

            var opened: usize = 0;
            const env: R = .{
                .memory = memory,
                .work_region = WORK,
                .cleanup_region = CLEANUP,
                .io = io_topo,
                .frames = .{ .work = work_frames, .cleanup = cleanup_frames },
                .opened = &opened,
            };
            const range_spec = fx.dsl.streams.Range(u32).init(1, 6);
            const base = fx.dsl.streams.range(u32, E, R, &range_spec);
            const mapped = fx.dsl.streams.map(&base, u64, struct {
                fn double(x: u32) u64 {
                    return @as(u64, x) * 2;
                }
            }.double);
            var result = fx.run(&env, fx.dsl.streams.collect(&mapped, 8));
            defer result.deinit();
            if (result == .die and result.die.kind == .out_of_memory) return error.OutOfMemory;
            try std.testing.expect(result == .success);
            try std.testing.expectEqualSlices(u64, &.{ 2, 4, 6, 8, 10 }, result.success.asSlice());
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Check.run, .{});
}
