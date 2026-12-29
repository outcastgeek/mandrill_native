const std = @import("std");
const fx = @import("effect");
const mem = fx.memory;

const Issue = fx.SchemaIssue.Issue;
const META: mem.RegionId = mem.RegionId.named("cc_meta");
const WORK: mem.RegionId = mem.RegionId.named("cc_work");
const Env = struct { memory: mem.Memory, work_region: mem.RegionId };

const cc_meta_bytes = mem.demand.partitionBytes(true, 2, &.{});
const cc_work_bytes = mem.demand.partitionBytes(false, 2, &.{
    mem.AllocationSpec.slice(u8, 16 * 1024, @alignOf(u64)),
});
const cc_plan = mem.comptimePlan(2, .{
    .total = mem.Bytes.new(mem.demand.sumBytes(&.{ cc_meta_bytes, cc_work_bytes })),
    .policy = .bounded_allocation,
    .metadata_region = META,
    .partitions = .{
        .{ .id = META, .capacity = mem.Bytes.new(cc_meta_bytes) },
        .{ .id = WORK, .capacity = mem.Bytes.new(cc_work_bytes) },
    },
});
var cc_backing: mem.StaticBacking(2, cc_plan) = .{};

const Bits = union { word: i64, bits: u64 };
const Roles = struct {
    fn decode(input: *const std.json.Value) fx.Result(Bits, Issue) {
        return switch (fx.JsonCodec.signed_integer.decodeDirect(input)) {
            .ok => |value| .{ .ok = .{ .word = value } },
            .err => |issue| .{ .err = issue },
        };
    }
    fn encode(value: *const Bits) fx.Result(std.json.Value, Issue) {
        return .{ .ok = .{ .integer = value.word } };
    }
};
const codec = fx.dsl.codec(.{ .kind = .pure, .decode = Roles.decode, .encode = Roles.encode, .shape = fx.JsonCodec.signed_integer.encoded_shape });
const Record = fx.dsl.schemaRecord(Env, .{ .fields = .{ .raw = .{ .codec = codec, .presence = .required } }, .policy = .{ .unknown_fields = .reject, .duplicate_fields = .reject, .issues = .first } });
const Variant = fx.dsl.variant(Env, .{ .discriminator = "kind", .payload = "data", .cases = .{ .raw = .{ .tag = "bits-v1", .codec = codec } } });
const Object = struct {
    pub const Representation = std.json.Value;
    pub const Builder = struct { allocator: std.mem.Allocator, values: std.json.ObjectMap = .{} };
    pub fn count(input: *const Representation) usize {
        return if (input.* == .object) input.object.count() else 0;
    }
    pub fn nameAt(input: *const Representation, index: usize) []const u8 {
        return input.object.keys()[index];
    }
    pub fn find(input: *const Representation, name: []const u8) ?*const Representation {
        return if (input.* == .object) input.object.getPtr(name) else null;
    }
    pub fn init(env: *const Env, _: usize) fx.Exit(Builder, Issue) {
        const alloc = env.memory.allocator(env.work_region) catch
            return .{ .die = fx.Defect.out_of_memory("codec object builder region unavailable") };
        return .{ .success = .{ .allocator = alloc } };
    }
    pub fn put(_: *const Env, builder: *Builder, name: []const u8, value: *const Representation) fx.Exit(void, Issue) {
        builder.values.put(builder.allocator, name, value.*) catch
            return .{ .die = fx.Defect.out_of_memory("codec object builder map exhausted") };
        return .{ .success = {} };
    }
    pub fn finish(_: *const Env, builder: *Builder) fx.Exit(Representation, Issue) {
        const values = builder.values;
        builder.values = .{};
        return .{ .success = .{ .object = values } };
    }
    pub fn discard(builder: *Builder) void {
        builder.values.deinit(builder.allocator);
    }
};
const Native = fx.dsl.nativeRecord(Object, .{ .decode_env = Env, .fields = .{ .raw = .{ .codec = codec, .presence = .required } }, .reject_unknown = true });
const Preserving = fx.dsl.schemaRecord(Env, .{ .fields = .{
    .raw = .{ .codec = codec, .presence = .required },
    .extras = .{ .extensions = true },
}, .policy = .{ .unknown_fields = .preserve, .duplicate_fields = .reject, .issues = .first } });
const preserved_source = "{\"raw\":41,\"extra\":\"retained\"}";

test "CODEC-03 inferred pure codec retains ordinary non owning untagged application values" {
    comptime if (@TypeOf(codec).Decoded != Bits) @compileError("non owning codec channels must retain their original type");
    var decoded = codec.decodeDirect(&.{ .integer = 41 });
    defer decoded.deinit();
    try std.testing.expect(decoded == .ok and decoded.ok.word == 41);
    var encoded = codec.encodeDirect(&decoded.ok);
    defer encoded.deinit();
    try std.testing.expect(encoded == .ok and encoded.ok.integer == 41);
    const lifted = comptime codec.asCodec();
    const described = comptime lifted.decode(&.{ .integer = 42 });
    comptime if (@TypeOf(described) != fx.Effect(Bits, Issue, void)) @compileError("native untagged value must remain an ordinary Effect channel");
    const word_only = comptime described.map(struct {
        fn word(value: Bits) i64 {
            return value.word;
        }
    }.word);
    var result = fx.run(&@as(void, {}), word_only);
    defer result.deinit();
    try std.testing.expect(result == .success and result.success == 42);
}

test "CODEC-01 inferred record retains a pure codec untagged field without generating an owner" {
    var prep = try mem.PreparingMemory.prepareBorrowed(2, cc_plan, cc_backing.slice());
    var memory = prep.seal();
    defer memory.release();
    const env: Env = .{ .memory = memory, .work_region = WORK };
    const alloc = try memory.allocator(WORK);
    var object: std.json.ObjectMap = .{};
    defer object.deinit(alloc);
    try object.put(alloc, "raw", .{ .integer = 41 });
    const input: std.json.Value = .{ .object = object };
    var dec = Record.decode(&input);
    var summary = dec.flatMapOwned(&env, fx.OwnedSlice(u8), struct {
        fn inspect(value: @TypeOf(Record.decode(&input)).Success, current: *const Env) fx.Effect(fx.OwnedSlice(u8), Issue, Env) {
            std.debug.assert(Record.get("raw", &value).word == 41);
            return fx.Effect(fx.OwnedSlice(u8), Issue, Env).fromOwnedOutcome(current, Record.encodeBytesDirect(current, &value));
        }
    }.inspect);
    defer summary.deinit();
    var encoded = fx.run(&env, summary);
    defer encoded.deinit();
    try std.testing.expect(encoded == .success);
    try std.testing.expectEqualStrings("{\"raw\":41}", encoded.success.items);
}

test "CODEC-01 inferred tagged variant can contain an ordinary non owning untagged payload" {
    var prep = try mem.PreparingMemory.prepareBorrowed(2, cc_plan, cc_backing.slice());
    var memory = prep.seal();
    defer memory.release();
    const env: Env = .{ .memory = memory, .work_region = WORK };
    var value = Variant.make("raw", .{ .word = 41 });
    try std.testing.expectEqual(@as(i64, 41), Variant.project("raw", &value).?.word);
    var encoded = fx.run(&env, Variant.encodeBytes(&value));
    defer encoded.deinit();
    try std.testing.expect(encoded == .success);
    try std.testing.expectEqualStrings("{\"kind\":\"bits-v1\",\"data\":41}", encoded.success.items);
    var parsed = Variant.parseBytesDirect(&env, encoded.success.items, .{ .max_document_bytes = 128, .max_depth = 4, .max_value_bytes = 64 });
    defer parsed.deinit();
    try std.testing.expect(parsed == .success and parsed.success.value.raw.word == 41);
}

test "CODEC-02 inferred native record retains ordinary non owning untagged field types" {
    var prep = try mem.PreparingMemory.prepareBorrowed(2, cc_plan, cc_backing.slice());
    var memory = prep.seal();
    defer memory.release();
    const env: Env = .{ .memory = memory, .work_region = WORK };
    const alloc = try memory.allocator(WORK);
    var object: std.json.ObjectMap = .{};
    defer object.deinit(alloc);
    try object.put(alloc, "raw", .{ .integer = 41 });
    const input: std.json.Value = .{ .object = object };
    var dec = Native.decode(&input);
    var roundtrip = dec.flatMapOwned(&env, bool, struct {
        fn inspect(decoded: @TypeOf(Native.decode(&input)).Success, run_env: *const Env) fx.Effect(bool, Issue, Env) {
            std.debug.assert(decoded.raw.word == 41);
            var enc = Native.encode(&decoded);
            var checked = enc.mapOwned(run_env, struct {
                fn verify(encoded: std.json.Value, r_env: *const Env) bool {
                    const a = r_env.memory.allocator(r_env.work_region) catch return false;
                    var obj = encoded;
                    defer obj.object.deinit(a);
                    return obj == .object and obj.object.get("raw").?.integer == 41;
                }
            }.verify);
            defer checked.deinit();
            return fx.Effect(bool, Issue, Env).fromOwnedOutcome(run_env, fx.run(run_env, checked));
        }
    }.inspect);
    defer roundtrip.deinit();
    var encoded = fx.run(&env, roundtrip);
    defer encoded.deinit();
    try std.testing.expect(encoded == .success and encoded.success);
}

test "CODEC-01 CAP-08 LIFE-11 inferred owner mixes an untagged value with owned preserved fields across clone and final cleanup" {
    var prep = try mem.PreparingMemory.prepareBorrowed(2, cc_plan, cc_backing.slice());
    var memory = prep.seal();
    defer memory.release();
    const env: Env = .{ .memory = memory, .work_region = WORK };
    var parsed = Preserving.parseBytesDirect(&env, preserved_source, .{ .max_document_bytes = 128, .max_depth = 4, .max_value_bytes = 64 });
    try std.testing.expect(parsed == .success);
    var retained = try parsed.success.clone();
    parsed.deinit();
    try std.testing.expectEqual(@as(i64, 41), Preserving.get("raw", &retained.value).word);
    try std.testing.expectEqualStrings("retained", Preserving.get("extras", &retained.value).values.get("extra").?.string);
    var encoded = fx.run(&env, Preserving.encodeBytes(&retained.value));
    retained.deinit();
    defer encoded.deinit();
    try std.testing.expect(encoded == .success);
    try std.testing.expectEqualStrings(preserved_source, encoded.success.items);
}

test "CODEC-01 CODEC-06 LIFE-07 mixed untagged and owned inferred fields clean partial clones under tight regional budget" {
    const empty_work = comptime mem.demand.partitionBytes(false, 2, &.{});
    const tight_plan = comptime mem.comptimePlan(2, .{
        .total = mem.Bytes.new(mem.demand.sumBytes(&.{ cc_meta_bytes, empty_work })),
        .policy = .bounded_allocation,
        .metadata_region = META,
        .partitions = .{
            .{ .id = META, .capacity = mem.Bytes.new(cc_meta_bytes) },
            .{ .id = WORK, .capacity = mem.Bytes.new(empty_work) },
        },
    });
    var tight_backing: mem.StaticBacking(2, tight_plan) = .{};
    var tight_prep = try mem.PreparingMemory.prepareBorrowed(2, tight_plan, tight_backing.slice());
    var tight_memory = tight_prep.seal();
    defer tight_memory.release();

    const tight_env: Env = .{ .memory = tight_memory, .work_region = WORK };
    var failed = Preserving.parseBytesDirect(&tight_env, preserved_source, .{ .max_document_bytes = 128, .max_depth = 4, .max_value_bytes = 64 });
    defer failed.deinit();
    try std.testing.expect(failed == .die and failed.die.kind == .out_of_memory);
}
