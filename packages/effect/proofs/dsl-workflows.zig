const std = @import("std");
const fx = @import("effect");
const mem = fx.memory;

const META: mem.RegionId = mem.RegionId.named("metadata");
const WORK: mem.RegionId = mem.RegionId.named("work");

const META_BYTES = mem.demand.partitionBytes(true, 2, &.{});
const WORK_BYTES = mem.demand.partitionBytes(false, 2, &.{
    mem.AllocationSpec.slice(u8, 8192, 16),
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

const E = enum { expected };
const R = struct {
    memory: mem.Memory,
    work_region: mem.RegionId = WORK,
    input: u32,
};
const W = fx.WorkflowBuilder(E, R);

const Harness = struct {
    backing: mem.StaticBacking(2, memory_plan) = .{},
    memory: mem.Memory = undefined,

    fn init(self: *Harness) !void {
        var prep = try mem.PreparingMemory.prepareBorrowed(2, memory_plan, self.backing.slice());
        self.memory = prep.seal();
    }

    fn deinit(self: *Harness) void {
        self.memory.release();
    }

    fn env(self: *const Harness, input: u32) R {
        return .{ .memory = self.memory, .work_region = WORK, .input = input };
    }
};

test "WF-02 INF-06 environment-aware durable bind forwards exact current R" {
    var h: Harness = .{};
    try h.init();
    defer h.deinit();

    const program = comptime W.bind(W.succeed(@as(u32, 3)), struct {
        fn next(value: u32, env: *const R) W.Step(u64) {
            return W.succeed(@as(u64, value + env.input));
        }
    }.next);
    const env = h.env(9);
    try std.testing.expectEqual(@as(u64, 12), fx.run(&env, comptime W.run(program)).success);
}

test "WF-02 WF-09 CAP-11 runtime inputs stay in typed captures and lower to exact Effect" {
    var h: Harness = .{};
    try h.init();
    defer h.deinit();

    const C = struct {
        fn next(input: anytype, _: *const R) W.Step(u32) {
            return W.succeed(input.number);
        }
    };
    const B = struct {
        fn next(input: anytype, value: u32, env: *const R) W.Step(u64) {
            return W.succeed(@as(u64, value + input.extra + env.input));
        }
    };
    const env = h.env(7);
    var first_owner = W.captureOwner(&env, .{ .number = @as(u32, 11) }, C.next);
    defer first_owner.deinit();
    var first = first_owner.step();
    var second_owner = W.bindOwned(&env, &first, .{ .extra = @as(u32, 5) }, B.next);
    defer second_owner.deinit();
    var second = second_owner.step();
    var effect = W.runOwned(&second);
    defer effect.deinit();
    comptime {
        if (@TypeOf(effect) != fx.Effect(u64, E, R)) @compileError("durable runtime boundary must retain exact Effect");
    }
    for (0..2) |_| try std.testing.expectEqual(@as(u64, 23), fx.run(&env, effect).success);
}

test "CAP-10 WF-09 live runtime Step owner checks copied handles after consumption" {
    var h: Harness = .{};
    try h.init();
    defer h.deinit();

    const C = struct {
        fn next(input: anytype, _: *const R) W.Step(u32) {
            return W.succeed(input.number);
        }
    };
    const env = h.env(1);
    var owner = W.captureOwner(&env, .{ .number = @as(u32, 31) }, C.next);
    defer owner.deinit();
    var first = owner.step();
    var alias = first;
    var effect = W.runOwned(&first);
    try std.testing.expectEqual(@as(u32, 31), fx.run(&env, effect).success);
    effect.deinit();
    var second = W.runOwned(&alias);
    defer second.deinit();
    const rejected = fx.run(&env, second);
    try std.testing.expect(rejected == .die and rejected.die.kind == .invalid_configuration);
}

test "COMP-02 CAP-12 scoped captured durable operation returns an ordinary reusable Effect" {
    var h: Harness = .{};
    try h.init();
    defer h.deinit();

    const C = struct {
        fn next(input: anytype, _: *const R) W.Step(u32) {
            return W.succeed(input.number);
        }
    };
    const env = h.env(1);
    var effect = W.captured(&env, .{ .number = @as(u32, 17) }, C.next);
    defer effect.deinit();
    for (0..2) |_| try std.testing.expectEqual(@as(u32, 17), fx.run(&env, effect).success);
}

test "CAP-10 LIFE-07 workflow shared owner retains the program and releases its capture on every allocation failure" {
    const Inputs = struct {
        pub const effect_owned_payload = true;
        drops: *usize,
        pub fn deinit(self: *@This()) void {
            self.drops.* += 1;
        }
        fn next(_: *const @This(), _: *const R) W.Step(u32) {
            return W.succeed(@as(u32, 31));
        }
    };
    const Check = struct {
        fn run(allocator: std.mem.Allocator) !void {
            var drops: usize = 0;
            var exhausted = false;
            {
                const backing = try allocator.alloc(u8, TOTAL_BYTES);
                defer allocator.free(backing);
                var prep = try mem.PreparingMemory.prepareBorrowed(2, memory_plan, backing);
                var memory = prep.seal();
                defer memory.release();

                const env: R = .{ .memory = memory, .work_region = WORK, .input = 1 };
                var owner = W.captureOwner(&env, Inputs{ .drops = &drops }, Inputs.next);
                var retained = owner.retain();
                owner.deinit();
                defer retained.deinit();
                var step = retained.step();
                var described = W.runOwned(&step);
                defer described.deinit();
                var result = fx.run(&env, described);
                defer result.deinit();
                exhausted = result == .die and result.die.kind == .out_of_memory;
                if (!exhausted) try std.testing.expect(result == .success and result.success == 31);
            }
            try std.testing.expectEqual(@as(usize, 1), drops);
            if (exhausted) return error.OutOfMemory;
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Check.run, .{});
}
