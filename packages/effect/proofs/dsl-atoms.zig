const std = @import("std");
const fx = @import("effect");
const mem = fx.memory;

const META: mem.RegionId = mem.RegionId.named("atom_meta");
const WORK: mem.RegionId = mem.RegionId.named("atom_work");
const CLEANUP: mem.RegionId = mem.RegionId.named("atom_cleanup");
const CONTROL_DOMAIN: fx.io.IoDomainId = fx.io.IoDomainId.named("atom_control");

const atom_io_plan = fx.io.comptimeIoPlan(1, .{
    .control = CONTROL_DOMAIN,
    .domains = .{.{
        .id = CONTROL_DOMAIN,
        .kind = .threaded,
        .capabilities = .{ .threaded = true, .control = true },
        .region = CLEANUP,
        .maximum_owned = 4,
    }},
});
const PrepIo = fx.io.PreparingIo(1, atom_io_plan);
const IoTopo = fx.io.IoTopology(1, atom_io_plan);

const atom_meta_bytes = mem.demand.partitionBytes(true, 3, &.{});
const atom_work_bytes = mem.demand.partitionBytes(false, 3, &.{
    mem.AllocationSpec.slice(u8, 64 * 1024, @alignOf(u64)),
});
const atom_cleanup_bytes = mem.demand.partitionBytes(false, 3, &.{
    PrepIo.headerAllocationSpec(),
    PrepIo.taskPoolAllocationSpec(CONTROL_DOMAIN),
    mem.AllocationSpec.of(u64, 2048),
});
const atom_plan = mem.comptimePlan(3, .{
    .total = mem.Bytes.new(mem.demand.sumBytes(&.{ atom_meta_bytes, atom_work_bytes, atom_cleanup_bytes })),
    .policy = .bounded_allocation,
    .metadata_region = META,
    .partitions = .{
        .{ .id = META, .capacity = mem.Bytes.new(atom_meta_bytes) },
        .{ .id = WORK, .capacity = mem.Bytes.new(atom_work_bytes) },
        .{ .id = CLEANUP, .capacity = mem.Bytes.new(atom_cleanup_bytes) },
    },
});
var atom_backing: mem.StaticBacking(3, atom_plan) = .{};

const R = struct {
    memory: mem.Memory,
    work_region: mem.RegionId,
    cleanup_region: mem.RegionId,
    io: IoTopo,
};

fn key(env: *const R, name: []const u8) !fx.OwnedSlice(u8) {
    const alloc = try env.memory.allocator(env.work_region);
    const encoded = fx.PrimaryKey.encodeDirect(alloc, "dsl-atoms", &.{.{ .text = name }});
    if (encoded != .success) return error.OutOfMemory;
    return encoded.success;
}

test "ATOM-05 stale revisions and copied evaluation generations cannot publish" {
    var prep = try mem.PreparingMemory.prepareBorrowed(3, atom_plan, atom_backing.slice());
    var prep_io = try PrepIo.prepare(&prep, .{});
    var topo = prep_io.seal();
    defer topo.deinit();
    var memory = prep.seal();
    defer memory.release();

    const env: R = .{ .memory = memory, .work_region = WORK, .cleanup_region = CLEANUP, .io = topo };
    const registry = fx.AtomRegistry(CONTROL_DOMAIN).create(&env, .{ .max_nodes = 16, .max_dependencies_per_node = 8 }, 8, 8).success;
    defer registry.deinit();
    var owner = try key(&env, "owner");
    defer owner.deinit();
    var dependency = try key(&env, "dependency");
    defer dependency.deinit();
    const ticket = registry.beginEvaluation(owner.items).success;
    const revision = registry.observedRevision(dependency.items).success;
    var changed = registry.invalidate(dependency.items);
    changed.deinit();
    var stale = registry.publishEvaluation(owner.items, ticket, &.{.{ .key = dependency.items, .revision = revision }});
    defer stale.deinit();
    try std.testing.expect(stale == .success and stale.success == .stale);
    const newer = registry.beginEvaluation(owner.items).success;
    var published = registry.publishEvaluation(owner.items, newer, &.{});
    defer published.deinit();
    try std.testing.expect(published == .success and published.success == .committed);
    var duplicate = registry.publishEvaluation(owner.items, newer, &.{});
    defer duplicate.deinit();
    try std.testing.expect(duplicate == .success and duplicate.success == .stale);
}

const E = enum { expected, registry };
const never_cancel: fx.Cancellation = .{};
const TrackedEnv = struct {
    cancellation: *const fx.Cancellation = &never_cancel,
    released: ?*usize = null,
    memory: mem.Memory,
    work_region: mem.RegionId,
    cleanup_region: mem.RegionId,
    io: IoTopo,
    registry: *fx.AtomRegistry(CONTROL_DOMAIN),
    owner: []const u8,
    predicate: []const u8,
    b: []const u8,
    c: []const u8,
    choose_b: bool,
    fail_b: bool = false,
    change_b_during_read: bool = false,
};
const TestAtoms = struct {
    fn predicateKey(env: *const TrackedEnv) []const u8 {
        return env.predicate;
    }
    fn bKey(env: *const TrackedEnv) []const u8 {
        return env.b;
    }
    fn cKey(env: *const TrackedEnv) []const u8 {
        return env.c;
    }
    fn ownerKey(env: *const TrackedEnv) []const u8 {
        return env.owner;
    }
    fn predicateRead(_: *const TrackedEnv) fx.Effect(bool, E, TrackedEnv) {
        return fx.Effect(bool, E, TrackedEnv).sync(struct {
            fn run(env: *const TrackedEnv) bool {
                return env.choose_b;
            }
        }.run);
    }
    fn bRead(_: *const TrackedEnv) fx.Effect(u32, E, TrackedEnv) {
        return fx.Effect(u32, E, TrackedEnv).fromOutcome(struct {
            fn run(env: *const TrackedEnv) fx.Exit(u32, E) {
                if (env.fail_b) return .{ .fail = .expected };
                if (env.change_b_during_read) {
                    var changed = env.registry.invalidate(env.b);
                    changed.deinit();
                }
                return .{ .success = 11 };
            }
        }.run);
    }
    fn cRead(_: *const TrackedEnv) fx.Effect(u32, E, TrackedEnv) {
        return fx.Effect(u32, E, TrackedEnv).succeed(23);
    }
    fn registry(env: *const TrackedEnv) *fx.AtomRegistry(CONTROL_DOMAIN) {
        return env.registry;
    }
    fn mapError(_: fx.AtomRegistryError) E {
        return .registry;
    }
    const predicate = fx.Atom(bool, E, TrackedEnv).readOnly("predicate", 1, predicateKey, &.{}, predicateRead);
    const b = fx.Atom(u32, E, TrackedEnv).readOnly("b", 1, bKey, &.{}, bRead);
    const c = fx.Atom(u32, E, TrackedEnv).readOnly("c", 1, cKey, &.{}, cRead);
    const owner = fx.Atom(u32, E, TrackedEnv).readOnly("owner", 1, ownerKey, &.{}, cRead);
    const program = fx.AtomProgram.branch(fx.AtomProgram.read(predicate), fx.AtomProgram.read(b), fx.AtomProgram.read(c));
};

test "ATOM-01 ATOM-02 actual reads replace branch dependencies without a manual list" {
    var prep = try mem.PreparingMemory.prepareBorrowed(3, atom_plan, atom_backing.slice());
    var prep_io = try PrepIo.prepare(&prep, .{});
    var topo = prep_io.seal();
    defer topo.deinit();
    var memory = prep.seal();
    defer memory.release();

    const runtime: R = .{ .memory = memory, .work_region = WORK, .cleanup_region = CLEANUP, .io = topo };
    const registry = fx.AtomRegistry(CONTROL_DOMAIN).create(&runtime, .{ .max_nodes = 16, .max_dependencies_per_node = 8 }, 8, 8).success;
    defer registry.deinit();
    var owner = try key(&runtime, "owner");
    defer owner.deinit();
    var predicate = try key(&runtime, "predicate");
    defer predicate.deinit();
    var b = try key(&runtime, "b");
    defer b.deinit();
    var c = try key(&runtime, "c");
    defer c.deinit();
    var env: TrackedEnv = .{ .memory = memory, .work_region = WORK, .cleanup_region = CLEANUP, .io = topo, .registry = registry, .owner = owner.items, .predicate = predicate.items, .b = b.items, .c = c.items, .choose_b = true };
    const described = comptime fx.AtomProgram.evaluate(TestAtoms.owner, TestAtoms.program, TestAtoms.registry, TestAtoms.mapError);
    comptime {
        if (@TypeOf(described) != fx.Effect(fx.AtomProgram.Published(u32), E, TrackedEnv)) @compileError("tracked evaluation must be exact Effect");
    }
    var first = fx.run(&env, described);
    defer first.deinit();
    try std.testing.expectEqual(@as(u32, 11), first.success.value.current);
    var dependents = registry.graph.dependents(b.items);
    defer dependents.deinit();
    try std.testing.expectEqual(@as(usize, 1), dependents.success.items.len);
    env.choose_b = false;
    var second = fx.run(&env, described);
    defer second.deinit();
    try std.testing.expectEqual(@as(u32, 23), second.success.value.current);
    var old = registry.graph.dependents(b.items);
    defer old.deinit();
    try std.testing.expectEqual(@as(usize, 0), old.success.items.len);
    var current = registry.graph.dependents(c.items);
    defer current.deinit();
    try std.testing.expectEqual(@as(usize, 1), current.success.items.len);
}

test "ATOM-03 ATOM-05 failed and revision-stale reads preserve committed dependencies" {
    var prep = try mem.PreparingMemory.prepareBorrowed(3, atom_plan, atom_backing.slice());
    var prep_io = try PrepIo.prepare(&prep, .{});
    var topo = prep_io.seal();
    defer topo.deinit();
    var memory = prep.seal();
    defer memory.release();

    const runtime: R = .{ .memory = memory, .work_region = WORK, .cleanup_region = CLEANUP, .io = topo };
    const registry = fx.AtomRegistry(CONTROL_DOMAIN).create(&runtime, .{ .max_nodes = 16, .max_dependencies_per_node = 8 }, 8, 8).success;
    defer registry.deinit();
    var owner = try key(&runtime, "owner");
    defer owner.deinit();
    var predicate = try key(&runtime, "predicate");
    defer predicate.deinit();
    var b = try key(&runtime, "b");
    defer b.deinit();
    var c = try key(&runtime, "c");
    defer c.deinit();
    var env: TrackedEnv = .{ .memory = memory, .work_region = WORK, .cleanup_region = CLEANUP, .io = topo, .registry = registry, .owner = owner.items, .predicate = predicate.items, .b = b.items, .c = c.items, .choose_b = false };
    const described = comptime fx.AtomProgram.evaluate(TestAtoms.owner, TestAtoms.program, TestAtoms.registry, TestAtoms.mapError);
    var first = fx.run(&env, described);
    first.deinit();
    const generation = registry.graph.generation;
    env.choose_b = true;
    env.fail_b = true;
    var failure = fx.run(&env, described);
    defer failure.deinit();
    try std.testing.expect(failure == .fail and failure.fail == .expected);
    try std.testing.expectEqual(generation, registry.graph.generation);
    env.fail_b = false;
    env.change_b_during_read = true;
    var stale = fx.run(&env, described);
    defer stale.deinit();
    try std.testing.expect(stale.success.value == .stale);
    try std.testing.expectEqual(generation, registry.graph.generation);
}

test "COMP-04 LIFE-01 atom commit in finalizer does not mask cancellation of outer body" {
    var prep = try mem.PreparingMemory.prepareBorrowed(3, atom_plan, atom_backing.slice());
    var prep_io = try PrepIo.prepare(&prep, .{});
    var topo = prep_io.seal();
    defer topo.deinit();
    var memory = prep.seal();
    defer memory.release();

    const runtime: R = .{ .memory = memory, .work_region = WORK, .cleanup_region = CLEANUP, .io = topo };
    const registry = fx.AtomRegistry(CONTROL_DOMAIN).create(&runtime, .{ .max_nodes = 16, .max_dependencies_per_node = 8 }, 8, 8).success;
    defer registry.deinit();
    var owner = try key(&runtime, "owner");
    defer owner.deinit();
    var predicate = try key(&runtime, "predicate");
    defer predicate.deinit();
    var b = try key(&runtime, "b");
    defer b.deinit();
    var c = try key(&runtime, "c");
    defer c.deinit();
    var cancellation: fx.Cancellation = .{};
    var released: usize = 0;
    const env: TrackedEnv = .{ .memory = memory, .work_region = WORK, .cleanup_region = CLEANUP, .io = topo, .registry = registry, .owner = owner.items, .predicate = predicate.items, .b = b.items, .c = c.items, .choose_b = true, .cancellation = &cancellation, .released = &released };
    const Outer = fx.Effect(u8, E, TrackedEnv);
    const Unit = fx.Effect(void, E, TrackedEnv);
    const Bracket = struct {
        fn body(_: u8) Unit {
            return Unit.succeed({});
        }
        fn release(_: u8, _: fx.PrimaryOutcome(E), current: *const TrackedEnv) Unit {
            var evaluated = comptime fx.AtomProgram.evaluate(TestAtoms.owner, TestAtoms.program, TestAtoms.registry, TestAtoms.mapError);
            return evaluated.flatMapOwned(current, void, struct {
                fn after(value: fx.AtomProgram.Published(u32), active: *const TrackedEnv) Unit {
                    var published = value;
                    published.deinit();
                    active.released.?.* += 1;
                    @constCast(active.cancellation).request();
                    return Unit.succeed({});
                }
            }.after);
        }
    };
    var result = fx.run(&env, comptime Outer.succeed(1).acquireRelease(Bracket.body, Bracket.release));
    defer result.deinit();
    try std.testing.expect(result == .interrupted);
    try std.testing.expectEqual(@as(usize, 1), released);
    try std.testing.expect(registry.graph.generation > 0);
}

const Repeated = struct {
    fn second(_: u32) @TypeOf(fx.AtomProgram.read(TestAtoms.b)) {
        return fx.AtomProgram.read(TestAtoms.b);
    }
    const program = fx.AtomProgram.bind(fx.AtomProgram.read(TestAtoms.b), second);
};

test "ATOM-01 ATOM-04 ATOM-08 nested repeated reads deduplicate conflicting revisions stay stale and cycles or explicit limits preserve committed edges" {
    const Mode = enum { repeated, conflict, cycle, limit };
    inline for (comptime std.meta.tags(Mode)) |mode| {
        var prep = try mem.PreparingMemory.prepareBorrowed(3, atom_plan, atom_backing.slice());
        var prep_io = try PrepIo.prepare(&prep, .{});
        var topo = prep_io.seal();
        defer topo.deinit();
        var memory = prep.seal();
        defer memory.release();

        const runtime: R = .{ .memory = memory, .work_region = WORK, .cleanup_region = CLEANUP, .io = topo };
        var owner = try key(&runtime, "owner");
        defer owner.deinit();
        var predicate = try key(&runtime, "predicate");
        defer predicate.deinit();
        var b = try key(&runtime, "b");
        defer b.deinit();
        var c = try key(&runtime, "c");
        defer c.deinit();
        const registry = fx.AtomRegistry(CONTROL_DOMAIN).create(&runtime, .{ .max_nodes = 16, .max_dependencies_per_node = 1 }, 8, 8).success;
        defer registry.deinit();
        var env: TrackedEnv = .{ .memory = memory, .work_region = WORK, .cleanup_region = CLEANUP, .io = topo, .registry = registry, .owner = owner.items, .predicate = predicate.items, .b = b.items, .c = c.items, .choose_b = true };
        var baseline = fx.run(&env, comptime fx.AtomProgram.evaluate(TestAtoms.owner, fx.AtomProgram.read(TestAtoms.c), TestAtoms.registry, TestAtoms.mapError));
        defer baseline.deinit();
        try std.testing.expect(baseline == .success and baseline.success.value == .current);
        const generation = registry.graph.generation;
        if (mode == .cycle) env.b = owner.items;
        if (mode == .conflict) env.change_b_during_read = true;
        const selected = comptime if (mode == .limit) TestAtoms.program else Repeated.program;
        var evaluated = fx.run(&env, comptime fx.AtomProgram.evaluate(TestAtoms.owner, selected, TestAtoms.registry, TestAtoms.mapError));
        defer evaluated.deinit();
        if (mode == .repeated) {
            try std.testing.expect(evaluated == .success and evaluated.success.value == .current);
            var dependents = registry.graph.dependents(b.items);
            defer dependents.deinit();
            try std.testing.expectEqual(@as(usize, 1), dependents.success.items.len);
        } else {
            if (mode == .conflict) try std.testing.expect(evaluated == .success and evaluated.success.value == .stale) else try std.testing.expect(evaluated == .fail and evaluated.fail == .registry);
            try std.testing.expectEqual(generation, registry.graph.generation);
            var previous = registry.graph.dependents(c.items);
            defer previous.deinit();
            try std.testing.expectEqual(@as(usize, 1), previous.success.items.len);
        }
    }
}
