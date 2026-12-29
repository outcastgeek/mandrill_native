const std = @import("std");
const fx = @import("effect");
const mem = fx.memory;
const Issue = fx.SchemaIssue.Issue;

const META: mem.RegionId = mem.RegionId.named("meta");
const WORK: mem.RegionId = mem.RegionId.named("work");
const CLEANUP: mem.RegionId = mem.RegionId.named("cleanup");

const Env = struct {
    memory: mem.Memory,
    work_region: mem.RegionId = WORK,
    cleanup_region: mem.RegionId = CLEANUP,
    defaults: *usize,
};
const Node = struct { value: i64, next: ?fx.dsl.RecursiveBox(@This()) };

const META_BYTES = mem.demand.partitionBytes(true, 3, &.{});
const WORK_BYTES = mem.demand.partitionBytes(false, 3, &.{
    mem.AllocationSpec.of(Node, 64),
    mem.AllocationSpec.of(u64, 256),
});
const CLEANUP_BYTES = mem.demand.partitionBytes(false, 3, &.{
    mem.AllocationSpec.of(u64, 64),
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
    mem.AllocationSpec.of(Node, 1),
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

fn defaultValue(env: anytype) i64 {
    env.defaults.* += 1;
    const R = @typeInfo(@TypeOf(env)).pointer.child;
    if (comptime @hasField(R, "cancel_on_default")) {
        if (env.cancel_on_default) env.cancellation.request();
    }
    return 99;
}
fn schema(comptime Context: type) type {
    return fx.dsl.schemaRecord(Context.Environment, .{ .value = Context.Value, .fields = .{
        .value = .{ .codec = fx.JsonCodec.signed_integer, .presence = .defaulted, .default = defaultValue },
        .next = .{ .codec = Context.Schema, .presence = .optional },
    }, .policy = .{ .unknown_fields = .reject, .duplicate_fields = .reject, .issues = .first } });
}
const Recursive = fx.dsl.recursiveSchema(Env, .{ .value = Node, .max_depth = 3, .reference = "node-v1", .schema = schema });
const limits: fx.SchemaBuilder.ParseLimits = .{ .max_document_bytes = 256, .max_depth = 16, .max_value_bytes = 64 };
const source = "{\"value\":1,\"next\":{\"value\":2}}";

test "CODEC-04 COMP-03 inferred recursive schema is lazy and derives composite node ownership without application cleanup methods" {
    comptime if (@hasDecl(Node, "deinit") or @hasDecl(Node, "clone")) @compileError("the application node must not supply mechanical ownership methods");
    comptime if (Recursive.Decoded != fx.dsl.RecursiveBox(Node)) @compileError("recursive schema must retain its exact generated node owner");
    var backing: mem.StaticBacking(3, memory_plan) = .{};
    var prep = try mem.PreparingMemory.prepareBorrowed(3, memory_plan, backing.slice());
    var memory = prep.seal();
    defer memory.release();

    var defaults: usize = 0;
    const env: Env = .{ .memory = memory, .defaults = &defaults };
    const input: std.json.Value = .{ .object = .{} };
    var unused = Recursive.decode(&input);
    comptime if (@TypeOf(unused) != fx.Effect(Recursive.Decoded, Issue, Env)) @compileError("recursive decoding must expose exact Effect");
    unused.deinit();
    try std.testing.expectEqual(@as(usize, 0), defaults);
    var result = fx.run(&env, Recursive.decode(&input));
    defer result.deinit();
    try std.testing.expect(result == .success and result.success.value.value == 99 and result.success.value.next == null);
    try std.testing.expectEqual(@as(usize, 1), defaults);
    try std.testing.expectEqualStrings("node-v1", Recursive.encodedNode().reference);
}

test "CODEC-04 CAP-08 LIFE-11 recursive inferred boxes clone nested owners and encoded bytes survive node teardown" {
    var backing: mem.StaticBacking(3, memory_plan) = .{};
    var prep = try mem.PreparingMemory.prepareBorrowed(3, memory_plan, backing.slice());
    var memory = prep.seal();
    defer memory.release();

    var defaults: usize = 0;
    const env: Env = .{ .memory = memory, .defaults = &defaults };
    var parsed = Recursive.parseBytesDirect(&env, source, limits);
    try std.testing.expect(parsed == .success);
    var retained = try parsed.success.clone();
    parsed.deinit();
    try std.testing.expectEqual(@as(i64, 1), retained.value.value.value);
    try std.testing.expectEqual(@as(i64, 2), retained.value.value.next.?.value.value);
    try std.testing.expect(retained.value.value.next.?.value.next == null);
    const encoding = Recursive.encodeBytes(&retained.value);
    comptime if (@TypeOf(encoding) != fx.Effect(fx.OwnedSlice(u8), Issue, Env)) @compileError("recursive encoding must expose exact Effect");
    var encoded = fx.run(&env, encoding);
    retained.deinit();
    defer encoded.deinit();
    try std.testing.expect(encoded == .success);
    try std.testing.expectEqualStrings(source, encoded.success.items);
}

test "CODEC-04 CODEC-07 recursive inferred schema preserves invocation local depth policy and owned issue paths" {
    var backing: mem.StaticBacking(3, memory_plan) = .{};
    var prep = try mem.PreparingMemory.prepareBorrowed(3, memory_plan, backing.slice());
    var memory = prep.seal();
    defer memory.release();

    const Bounded = fx.dsl.recursiveSchema(Env, .{ .value = Node, .max_depth = 2, .reference = "bounded-node-v1", .schema = schema });
    var defaults: usize = 0;
    const env: Env = .{ .memory = memory, .defaults = &defaults };
    var too_deep = Bounded.parseBytesDirect(&env, "{\"value\":1,\"next\":{\"value\":2,\"next\":{\"value\":3}}}", limits);
    defer too_deep.deinit();
    try std.testing.expect(too_deep == .fail and too_deep.fail.kind == .depth_limit);
    try std.testing.expectEqual(@as(usize, 2), too_deep.fail.path.?.len);
    for (too_deep.fail.path.?) |element| try std.testing.expectEqualStrings("next", element.field.items);
    var valid = Bounded.parseBytesDirect(&env, source, limits);
    defer valid.deinit();
    try std.testing.expect(valid == .success and valid.success.value.value.next.?.value.value == 2);
}

test "CODEC-04 CODEC-06 LIFE-07 recursive generated node owners roll back parsing cloning and encoding under tight regional budget" {
    var backing: mem.StaticBacking(3, memory_plan) = .{};
    var prep = try mem.PreparingMemory.prepareBorrowed(3, memory_plan, backing.slice());
    var memory = prep.seal();
    defer memory.release();

    var defaults: usize = 0;
    const env: Env = .{ .memory = memory, .defaults = &defaults };
    var parsed = Recursive.parseBytesDirect(&env, source, limits);
    try std.testing.expect(parsed == .success);
    var retained = try parsed.success.clone();
    var encoded = fx.run(&env, Recursive.encodeBytes(&retained.value));
    try std.testing.expect(encoded == .success);
    try std.testing.expectEqualStrings(source, encoded.success.items);
    encoded.deinit();
    retained.deinit();
    parsed.deinit();
    try std.testing.expectEqual(@as(usize, 0), (try memory.usage(WORK)).active_allocations);

    var tight_backing: mem.StaticBacking(3, tiny_plan) = .{};
    var tight_prep = try mem.PreparingMemory.prepareBorrowed(3, tiny_plan, tight_backing.slice());
    var tight_mem = tight_prep.seal();
    defer tight_mem.release();

    const tight_env: Env = .{ .memory = tight_mem, .defaults = &defaults };
    var tight_parsed = Recursive.parseBytesDirect(&tight_env, source, limits);
    defer tight_parsed.deinit();
    try std.testing.expect(tight_parsed == .die and tight_parsed.die.kind == .out_of_memory);
    try std.testing.expectEqual(@as(usize, 0), (try tight_mem.usage(WORK)).active_allocations);
}

test "CODEC-06 LIFE-07 late cancellation discards a completed inferred recursive node and every owned child" {
    const Runtime = struct {
        memory: mem.Memory,
        work_region: mem.RegionId = WORK,
        cleanup_region: mem.RegionId = CLEANUP,
        defaults: *usize,
        cancellation: *fx.Cancellation,
        cancel_on_default: bool,
    };
    const Described = fx.dsl.recursiveSchema(Runtime, .{ .value = Node, .max_depth = 3, .reference = "cancelled-node-v1", .schema = schema });

    var backing: mem.StaticBacking(3, memory_plan) = .{};
    var prep = try mem.PreparingMemory.prepareBorrowed(3, memory_plan, backing.slice());
    var memory = prep.seal();
    defer memory.release();

    var defaults: usize = 0;
    var cancellation: fx.Cancellation = .{};
    const env: Runtime = .{ .memory = memory, .defaults = &defaults, .cancellation = &cancellation, .cancel_on_default = true };
    const work_alloc = try memory.allocator(WORK);
    var object: std.json.ObjectMap = .{};
    defer object.deinit(work_alloc);
    try object.put(work_alloc, "value", .{ .integer = 1 });
    try object.put(work_alloc, "next", .{ .object = .{} });
    const input: std.json.Value = .{ .object = object };
    var result = fx.run(&env, Described.decode(&input));
    defer result.deinit();
    try std.testing.expect(result == .interrupted);
    try std.testing.expectEqual(@as(usize, 1), defaults);
    try std.testing.expect((try memory.usage(WORK)).high_water_backing >= 2 * @sizeOf(Node));
}
