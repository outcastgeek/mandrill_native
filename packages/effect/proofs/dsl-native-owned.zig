const std = @import("std");
const fx = @import("effect");
const mem = fx.memory;
const Issue = fx.SchemaIssue.Issue;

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

const Gate = struct {
    io: std.Io,
    started: std.Io.Event = .unset,
    proceed: std.Io.Event = .unset,
    joined: std.atomic.Value(bool) = .init(false),
    result: fx.Exit(i64, Issue),

    fn wait(self: *Gate, tok: ?*const fx.Cancellation) fx.Exit(i64, Issue) {
        self.started.set(self.io);
        self.proceed.waitUncancelable(self.io);
        self.joined.store(true, .release);
        if (tok) |t| if (t.isRequested()) return .interrupted;
        return self.result;
    }
};

const Counts = struct { live: usize = 0, defaults: usize = 0, decoded: usize = 0, released: usize = 0 };
const Env = struct {
    memory: mem.Memory,
    io: IoTopo,
    work_region: mem.RegionId = WORK,
    cleanup_region: mem.RegionId = CLEANUP,
    counts: *Counts,
    gate: *Gate,
};

const META_BYTES = mem.demand.partitionBytes(true, 3, &.{});
const WORK_BYTES = mem.demand.partitionBytes(false, 3, &.{
    mem.AllocationSpec.of(Wire, 32),
    mem.AllocationSpec.of(u64, 128),
});
const CLEANUP_BYTES = mem.demand.partitionBytes(false, 3, &.{
    PrepIo.headerAllocationSpec(),
    PrepIo.taskPoolAllocationSpec(CONTROL),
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

const Wire = struct {
    pub const effect_owned_payload = true;
    pub const effect_output_owner_witness = true;
    kind: enum { empty_object, scalar, object },
    number: i64 = 0,
    counts: ?*Counts = null,
    child: ?*Wire = null,
    allocator: ?std.mem.Allocator = null,
    pub fn deinit(self: *@This()) void {
        if (self.kind == .object) {
            self.child.?.deinit();
            self.allocator.?.destroy(self.child.?);
        }
        if (self.counts) |counts| {
            std.debug.assert(counts.live > 0);
            counts.live -= 1;
            counts.released += 1;
        }
        self.* = undefined;
    }
    pub fn clone(self: *const @This()) error{OutOfMemory}!@This() {
        var result = self.*;
        if (self.kind == .object) {
            const child = try self.allocator.?.create(Wire);
            errdefer self.allocator.?.destroy(child);
            child.* = try self.child.?.clone();
            result.child = child;
        }
        if (self.counts) |counts| counts.live += 1;
        return result;
    }
};

const Object = struct {
    pub const Representation = Wire;
    pub const Builder = struct { value: ?Wire = null };
    pub fn count(input: *const Wire) usize {
        return if (input.kind == .object) 1 else 0;
    }
    pub fn nameAt(_: *const Wire, index: usize) []const u8 {
        std.debug.assert(index == 0);
        return "answer";
    }
    pub fn find(input: *const Wire, name: []const u8) ?*const Wire {
        return if (input.kind == .object and std.mem.eql(u8, name, "answer")) input.child else null;
    }
    pub fn init(_: *const Env, _: usize) fx.Exit(Builder, Issue) {
        return .{ .success = .{} };
    }
    pub fn put(env: *const Env, builder: *Builder, name: []const u8, value: *const Wire) fx.Exit(void, Issue) {
        if (!std.mem.eql(u8, name, "answer") or builder.value != null) return .{ .fail = Issue.init(env, .encode, .invalid_value) };
        builder.value = value.clone() catch return .{ .die = fx.Defect.out_of_memory("wire clone failed") };
        return .{ .success = {} };
    }
    pub fn finish(env: *const Env, builder: *Builder) fx.Exit(Wire, Issue) {
        const alloc = env.memory.allocator(WORK) catch return .{ .die = fx.Defect.out_of_memory("work region unavailable") };
        const child = alloc.create(Wire) catch return .{ .die = fx.Defect.out_of_memory("wire child allocation failed") };
        child.* = builder.value.?;
        builder.value = null;
        return .{ .success = .{ .kind = .object, .child = child, .allocator = alloc } };
    }
    pub fn discard(builder: *Builder) void {
        if (builder.value) |*value| value.deinit();
        builder.value = null;
    }
};

const Roles = struct {
    fn default(env: *const Env) Wire {
        env.counts.defaults += 1;
        env.counts.live += 1;
        return .{ .kind = .scalar, .number = 41, .counts = env.counts };
    }
    fn decode(input: *const Wire) fx.Effect(i64, Issue, Env) {
        return fx.Effect(i64, Issue, Env).deferBorrowed(Wire, input, struct {
            fn run(value: *const Wire, env: *const Env) fx.Effect(i64, Issue, Env) {
                std.debug.assert(value.kind == .scalar and value.counts.?.live > 0);
                env.counts.decoded += 1;
                if (env.gate.result == .success) env.gate.result.success = value.number + 1;
                return fx.Effect(i64, Issue, Env).fromAsync(struct {
                    fn start(current: *const Env, tok: ?*const fx.Cancellation) fx.Exit(i64, Issue) {
                        return current.gate.wait(tok);
                    }
                }.start);
            }
        }.run);
    }
    fn encode(input: *const i64) fx.Effect(Wire, Issue, Env) {
        return fx.Effect(Wire, Issue, Env).fromBorrowed(i64, input, struct {
            fn run(value: *const i64, env: *const Env) fx.Exit(Wire, Issue) {
                env.counts.live += 1;
                return .{ .success = .{ .kind = .scalar, .number = value.*, .counts = env.counts } };
            }
        }.run);
    }
};

const codec = fx.dsl.codec(.{ .kind = .contextual, .decode = Roles.decode, .encode = Roles.encode });
const Record = fx.dsl.nativeRecord(Object, .{ .fields = .{
    .answer = .{ .codec = codec, .presence = .defaulted, .default = Roles.default },
}, .reject_unknown = true });

test "CODEC-02 CODEC-06 native owned default representation survives suspension and releases after success failure defect interruption or cancellation" {
    inline for (.{ .success, .fail, .die, .interrupted, .cancel }) |mode| {
        var backing: mem.StaticBacking(3, memory_plan) = .{};
        var prep = try mem.PreparingMemory.prepareBorrowed(3, memory_plan, backing.slice());
        var prep_io = try PrepIo.prepare(&prep, .{});
        var io_topo = prep_io.seal();
        defer io_topo.deinit();
        var memory = prep.seal();
        defer memory.release();

        var counts: Counts = .{};
        var gate: Gate = .{
            .io = io_topo.controlIo(),
            .result = switch (mode) {
                .success, .cancel => .{ .success = 0 },
                .fail => .{ .fail = Issue.pure(.decode, .invalid_value) },
                .die => .{ .die = fx.Defect.init(.explicit, "native wire failure") },
                .interrupted => .interrupted,
                else => unreachable,
            },
        };
        const env: Env = .{ .memory = memory, .io = io_topo, .counts = &counts, .gate = &gate };
        const input: Wire = .{ .kind = .empty_object };
        var described = Record.decode(&input);
        var pending = fx.runAsync(CONTROL, &env, described);
        described.deinit();
        gate.started.waitUncancelable(io_topo.controlIo());
        try std.testing.expectEqual(@as(usize, 1), counts.defaults);
        try std.testing.expectEqual(@as(usize, 1), counts.decoded);
        try std.testing.expectEqual(@as(usize, 1), counts.live);
        if (mode == .cancel) pending.request();
        gate.proceed.set(io_topo.controlIo());
        var result = pending.join();
        pending.deinit();
        defer result.deinit();
        try std.testing.expect(gate.joined.load(.acquire));
        try std.testing.expectEqual(@as(usize, 0), counts.live);
        try std.testing.expectEqual(@as(usize, 1), counts.released);
        switch (mode) {
            .success => try std.testing.expect(result == .success and result.success.answer == 42),
            .fail => {
                try std.testing.expect(result == .fail);
                try std.testing.expectEqualStrings("answer", result.fail.path.?[0].field.items);
            },
            .die => try std.testing.expect(result == .die),
            .interrupted, .cancel => try std.testing.expect(result == .interrupted),
            else => unreachable,
        }
    }
}

test "CODEC-02 LIFE-11 native encoded representation owns its copied fields after record execution frames are gone" {
    var backing: mem.StaticBacking(3, memory_plan) = .{};
    var prep = try mem.PreparingMemory.prepareBorrowed(3, memory_plan, backing.slice());
    var prep_io = try PrepIo.prepare(&prep, .{});
    var io_topo = prep_io.seal();
    defer io_topo.deinit();
    var memory = prep.seal();
    defer memory.release();

    var counts: Counts = .{};
    var gate: Gate = .{ .io = io_topo.controlIo(), .result = .{ .success = 0 } };
    const env: Env = .{ .memory = memory, .io = io_topo, .counts = &counts, .gate = &gate };
    const value: Record.Decoded = .{ .answer = 42 };
    var described = Record.encode(&value);
    var result = fx.run(&env, described);
    described.deinit();
    try std.testing.expect(result == .success and result.success.kind == .object);
    try std.testing.expectEqual(@as(i64, 42), result.success.child.?.number);
    try std.testing.expectEqual(@as(usize, 1), counts.live);
    try std.testing.expectEqual(@as(usize, 1), counts.released);
    result.deinit();
    try std.testing.expectEqual(@as(usize, 0), counts.live);
    try std.testing.expectEqual(@as(usize, 2), counts.released);
}

test "CODEC-02 CODEC-06 LIFE-07 native owning default and encoded object roll back under tight regional budget" {
    var backing: mem.StaticBacking(3, memory_plan) = .{};
    var prep = try mem.PreparingMemory.prepareBorrowed(3, memory_plan, backing.slice());
    var prep_io = try PrepIo.prepare(&prep, .{});
    var io_topo = prep_io.seal();
    defer io_topo.deinit();
    var memory = prep.seal();
    defer memory.release();

    var counts: Counts = .{};
    var gate: Gate = .{ .io = io_topo.controlIo(), .result = .{ .success = 0 } };
    gate.proceed.set(io_topo.controlIo());
    const env: Env = .{ .memory = memory, .io = io_topo, .counts = &counts, .gate = &gate };
    const input: Wire = .{ .kind = .empty_object };
    var decoded = fx.run(&env, Record.decode(&input));
    try std.testing.expect(decoded == .success and decoded.success.answer == 42);
    try std.testing.expectEqual(@as(usize, 0), counts.live);
    var encoded = fx.run(&env, Record.encode(&decoded.success));
    try std.testing.expect(encoded == .success and encoded.success.child.?.number == 42);
    encoded.deinit();
    decoded.deinit();
    try std.testing.expectEqual(@as(usize, 0), counts.live);
    try std.testing.expectEqual(@as(usize, 0), (try memory.usage(WORK)).active_allocations);

    var tight_backing: mem.StaticBacking(3, tiny_plan) = .{};
    var tight_prep = try mem.PreparingMemory.prepareBorrowed(3, tiny_plan, tight_backing.slice());
    var tight_prep_io = try PrepIo.prepare(&tight_prep, .{});
    var tight_io = tight_prep_io.seal();
    defer tight_io.deinit();
    var tight_mem = tight_prep.seal();
    defer tight_mem.release();

    var tight_counts: Counts = .{};
    var tight_gate: Gate = .{ .io = tight_io.controlIo(), .result = .{ .success = 0 } };
    tight_gate.proceed.set(tight_io.controlIo());
    const tight_env: Env = .{ .memory = tight_mem, .io = tight_io, .counts = &tight_counts, .gate = &tight_gate };
    var tight_enc = fx.run(&tight_env, Record.encode(&Record.Decoded{ .answer = 42 }));
    defer tight_enc.deinit();
    try std.testing.expect(tight_enc == .die and tight_enc.die.kind == .out_of_memory);
    try std.testing.expectEqual(@as(usize, 0), tight_counts.live);
    try std.testing.expectEqual(@as(usize, 0), (try tight_mem.usage(WORK)).active_allocations);
}
