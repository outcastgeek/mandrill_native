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

const META_BYTES = mem.demand.partitionBytes(true, 3, &.{});
const WORK_BYTES = mem.demand.partitionBytes(false, 3, &.{
    mem.AllocationSpec.of(u64, 1024),
});
const CLEANUP_BYTES = mem.demand.partitionBytes(false, 3, &.{
    PrepIo.headerAllocationSpec(),
    PrepIo.taskPoolAllocationSpec(CONTROL),
    mem.AllocationSpec.of(u64, 256),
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

const DefaultMode = enum { success, fail, die, interrupted };
const Env = struct {
    memory: mem.Memory,
    work_region: mem.RegionId = WORK,
    cleanup_region: mem.RegionId = CLEANUP,
    defaults: *usize,
    live: ?*usize = null,
    default_mode: DefaultMode = .success,
    invalid_default: bool = false,
};
const policy: fx.SchemaBuilder.RecordPolicy = .{ .unknown_fields = .reject, .duplicate_fields = .reject, .issues = .first };
const limits: fx.SchemaBuilder.ParseLimits = .{ .max_document_bytes = 256, .max_depth = 8, .max_value_bytes = 128, .max_integer_digits = 16 };

fn defaultCount(env: *const Env) i64 {
    env.defaults.* += 1;
    return 9;
}

const DefaultBytes = struct {
    pub const effect_owned_payload = true;
    bytes: fx.OwnedSlice(u8),
    live: *usize,
    valid: bool,
    pub fn deinit(self: *@This()) void {
        std.debug.assert(self.live.* > 0);
        self.live.* -= 1;
        self.bytes.deinit();
    }
};
const defaultCodec = fx.PureCodec(DefaultBytes, std.json.Value).init(struct {
    fn decode(_: *const std.json.Value) fx.Result(DefaultBytes, Issue) {
        return .{ .err = Issue.pure(.decode, .invalid_value) };
    }
}.decode, struct {
    fn encode(value: *const DefaultBytes) fx.Result(std.json.Value, Issue) {
        if (!value.valid) return .{ .err = Issue.pure(.encode, .invalid_value) };
        return .{ .ok = .{ .string = value.bytes.items } };
    }
}.encode);

fn freshDefault(env: *const Env) fx.Exit(DefaultBytes, Issue) {
    env.defaults.* += 1;
    const alloc = env.memory.allocator(WORK) catch return .{ .die = fx.Defect.out_of_memory("work region unavailable") };
    const bytes = alloc.dupe(u8, "fresh default") catch return .{ .die = fx.Defect.out_of_memory("default bytes allocation failed") };
    env.live.?.* += 1;
    return .{ .success = .{ .bytes = .{ .items = bytes, .allocator = alloc }, .live = env.live.?, .valid = !env.invalid_default } };
}

fn laterDefault(env: *const Env) fx.Exit(i64, Issue) {
    return switch (env.default_mode) {
        .success => .{ .success = 7 },
        .fail => .{ .fail = Issue.init(env, .decode, .invalid_value) },
        .die => .{ .die = fx.Defect.init(.explicit, "default defect") },
        .interrupted => .interrupted,
    };
}

fn JsonObject(comptime W: type) type {
    return struct {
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
        pub fn init(env: *const W, _: usize) fx.Exit(Builder, Issue) {
            const alloc = env.memory.allocator(WORK) catch return .{ .die = fx.Defect.out_of_memory("work region unavailable") };
            return .{ .success = .{ .allocator = alloc } };
        }
        pub fn put(_: *const W, builder: *Builder, name: []const u8, value: *const Representation) fx.Exit(void, Issue) {
            builder.values.put(builder.allocator, name, value.*) catch return .{ .die = fx.Defect.out_of_memory("object builder put failed") };
            return .{ .success = {} };
        }
        pub fn finish(_: *const W, builder: *Builder) fx.Exit(Representation, Issue) {
            const values = builder.values;
            builder.values = .{};
            return .{ .success = .{ .object = values } };
        }
        pub fn discard(builder: *Builder) void {
            builder.values.deinit(builder.allocator);
        }
    };
}

test "CODEC-01 INF-07 inferred JSON record fields preserve required optional default presence and existing schema methods" {
    var backing: mem.StaticBacking(3, memory_plan) = .{};
    var prep = try mem.PreparingMemory.prepareBorrowed(3, memory_plan, backing.slice());
    var memory = prep.seal();
    defer memory.release();

    const Record = comptime fx.dsl.schemaRecord(Env, .{ .fields = .{
        .answer = .{ .codec = fx.JsonCodec.signed_integer, .presence = .required },
        .name = .{ .codec = fx.JsonCodec.borrowed_string, .presence = .optional },
        .count = .{ .codec = fx.JsonCodec.signed_integer, .presence = .defaulted, .default = defaultCount },
    }, .policy = policy });
    comptime if (@FieldType(Record.Decoded, "answer") != i64 or @FieldType(Record.Decoded, "name") != ?[]const u8 or @FieldType(Record.Decoded, "count") != i64) @compileError("record field value types must derive from actual codecs and presence");
    var defaults: usize = 0;
    const env: Env = .{ .memory = memory, .defaults = &defaults };
    const work_alloc = try memory.allocator(WORK);
    var object: std.json.ObjectMap = .{};
    defer object.deinit(work_alloc);
    try object.put(work_alloc, "answer", .{ .integer = 41 });
    var input: std.json.Value = .{ .object = object };
    var decode_eff = Record.decode(&input);
    const Summary = struct { answer: i64, name_null: bool, count: i64, encoded: fx.OwnedSlice(u8) };
    var decode_summary = decode_eff.flatMapOwned(&env, Summary, struct {
        fn summarize(rec: Record.Decoded, current: *const Env) fx.Effect(Summary, Issue, Env) {
            var enc = Record.encodeBytes(&rec);
            defer enc.deinit();
            const enc_out = fx.run(current, enc);
            return switch (enc_out) {
                .success => |bytes| fx.Effect(Summary, Issue, Env).fromOwnedSuccess(current, .{
                    .answer = Record.get("answer", &rec).*,
                    .name_null = Record.get("name", &rec).* == null,
                    .count = Record.get("count", &rec).*,
                    .encoded = bytes,
                }),
                .fail => |e| fx.Effect(Summary, Issue, Env).fromOwnedOutcome(current, .{ .fail = e }),
                .die => |d| fx.Effect(Summary, Issue, Env).die(d),
                .interrupted => fx.Effect(Summary, Issue, Env).interrupted(),
                .finalization_failed => |f| fx.Effect(Summary, Issue, Env).fromOwnedOutcome(current, .{ .finalization_failed = f }),
            };
        }
    }.summarize);
    defer decode_summary.deinit();
    var result = fx.run(&env, decode_summary);
    defer result.deinit();
    try std.testing.expect(result == .success);
    try std.testing.expectEqual(@as(i64, 41), result.success.answer);
    try std.testing.expect(result.success.name_null);
    try std.testing.expectEqual(@as(i64, 9), result.success.count);
    try std.testing.expectEqual(@as(usize, 1), defaults);
    try std.testing.expectEqualStrings("{\"answer\":41,\"count\":9}", result.success.encoded.items);
    try object.put(work_alloc, "count", .{ .integer = 3 });
    input = .{ .object = object };
    var present_eff = Record.decode(&input);
    var present_count = present_eff.mapOwned(&env, struct {
        fn count(rec: Record.Decoded) i64 {
            return Record.get("count", &rec).*;
        }
    }.count);
    defer present_count.deinit();
    var present = fx.run(&env, present_count);
    defer present.deinit();
    try std.testing.expect(present == .success and present.success == 3);
    try std.testing.expectEqual(@as(usize, 1), defaults);
}

test "CODEC-01 CAP-08 inferred preserving JSON record generates extension ownership without outer cleanup code" {
    var backing: mem.StaticBacking(3, memory_plan) = .{};
    var prep = try mem.PreparingMemory.prepareBorrowed(3, memory_plan, backing.slice());
    var memory = prep.seal();
    defer memory.release();

    const Record = comptime fx.dsl.schemaRecord(Env, .{ .fields = .{
        .answer = .{ .codec = fx.JsonCodec.signed_integer, .presence = .required },
        .extras = .{ .extensions = true },
    }, .policy = .{ .unknown_fields = .preserve, .duplicate_fields = .reject, .issues = .first } });
    var defaults: usize = 0;
    const env: Env = .{ .memory = memory, .defaults = &defaults };
    const work_alloc = try memory.allocator(WORK);
    var object: std.json.ObjectMap = .{};
    defer object.deinit(work_alloc);
    try object.put(work_alloc, "answer", .{ .integer = 41 });
    try object.put(work_alloc, "extra", .{ .string = "retained by parsed document" });
    const input: std.json.Value = .{ .object = object };
    var decode_eff = Record.decode(&input);
    const Summary = struct { answer: i64, extra_match: bool, encoded: fx.OwnedSlice(u8) };
    var decode_summary = decode_eff.flatMapOwned(&env, Summary, struct {
        fn summarize(rec: @TypeOf(decode_eff).Success, current: *const Env) fx.Effect(Summary, @TypeOf(decode_eff).Error, Env) {
            var owned = rec;
            defer owned.deinit();
            const ans = Record.get("answer", &owned).*;
            const extra = Record.get("extras", &owned).values.get("extra").?.string;
            const extra_match = std.mem.eql(u8, extra, "retained by parsed document");
            var enc = Record.encodeBytes(&owned);
            defer enc.deinit();
            const encoded = fx.run(current, enc);
            return switch (encoded) {
                .success => |bytes| fx.Effect(Summary, @TypeOf(decode_eff).Error, Env).fromOwnedSuccess(current, .{
                    .answer = ans,
                    .extra_match = extra_match,
                    .encoded = bytes,
                }),
                .fail => |e| fx.Effect(Summary, @TypeOf(decode_eff).Error, Env).fromOwnedOutcome(current, .{ .fail = e }),
                .die => |d| fx.Effect(Summary, @TypeOf(decode_eff).Error, Env).die(d),
                .interrupted => fx.Effect(Summary, @TypeOf(decode_eff).Error, Env).interrupted(),
                .finalization_failed => |f| fx.Effect(Summary, @TypeOf(decode_eff).Error, Env).fromOwnedOutcome(current, .{ .finalization_failed = f }),
            };
        }
    }.summarize);
    defer decode_summary.deinit();
    var result = fx.run(&env, decode_summary);
    defer result.deinit();
    try std.testing.expect(result == .success);
    try std.testing.expectEqual(@as(i64, 41), result.success.answer);
    try std.testing.expect(result.success.extra_match);
    try std.testing.expectEqualStrings("{\"answer\":41,\"extra\":\"retained by parsed document\"}", result.success.encoded.items);
}

test "CODEC-01 CODEC-02 existing custom owned records retain a direct value field containing an untagged union" {
    var backing: mem.StaticBacking(3, memory_plan) = .{};
    var prep = try mem.PreparingMemory.prepareBorrowed(3, memory_plan, backing.slice());
    var memory = prep.seal();
    defer memory.release();

    const Inner = struct { raw: union { a: u8, b: u16 } };
    const Value = struct {
        pub const effect_owned_payload = true;
        value: Inner,
        pub fn deinit(_: *@This()) void {}
        pub fn clone(self: *const @This()) error{OutOfMemory}!@This() {
            return self.*;
        }
    };
    const C = comptime fx.PureCodec(Inner, std.json.Value).init(struct {
        fn decode(input: *const std.json.Value) fx.Result(Inner, Issue) {
            return .{ .ok = .{ .raw = .{ .b = @intCast(input.integer) } } };
        }
    }.decode, struct {
        fn encode(value: *const Inner) fx.Result(std.json.Value, Issue) {
            return .{ .ok = .{ .integer = value.raw.b } };
        }
    }.encode);
    const Schema = fx.SchemaBuilder.Record(Value, Env, .{fx.SchemaBuilder.required("value", C)}, policy);
    const Native = fx.NativeCodec.Record(Value, JsonObject(Env), Env, Env, .{fx.NativeField.required("value", C)}, true);
    var defaults: usize = 0;
    const env: Env = .{ .memory = memory, .defaults = &defaults };
    const work_alloc = try memory.allocator(WORK);
    var object: std.json.ObjectMap = .{};
    defer object.deinit(work_alloc);
    try object.put(work_alloc, "value", .{ .integer = 42 });
    const input: std.json.Value = .{ .object = object };
    var schema_eff = Schema.decode(&input);
    var schema_val = schema_eff.mapOwned(&env, struct {
        fn summarize(v: Value) u16 {
            return v.value.raw.b;
        }
    }.summarize);
    defer schema_val.deinit();
    var schema = fx.run(&env, schema_val);
    defer schema.deinit();
    try std.testing.expect(schema == .success and schema.success == 42);
    var native_eff = Native.decode(&input);
    var native_val = native_eff.mapOwned(&env, struct {
        fn summarize(v: Value) u16 {
            return v.value.raw.b;
        }
    }.summarize);
    defer native_val.deinit();
    var native = fx.run(&env, native_val);
    defer native.deinit();
    try std.testing.expect(native == .success and native.success == 42);
    const dummy: Value = .{ .value = .{ .raw = .{ .b = 42 } } };
    var encode_eff = Native.encode(&dummy);
    var encoded_val = encode_eff.flatMapOwned(&env, i64, struct {
        fn extract(v: std.json.Value, current: *const Env) fx.Effect(i64, Issue, Env) {
            var mut_v = v;
            const n = mut_v.object.get("value").?.integer;
            const a = current.memory.allocator(current.work_region) catch unreachable;
            mut_v.object.deinit(a);
            return fx.Effect(i64, Issue, Env).succeed(n);
        }
    }.extract);
    defer encoded_val.deinit();
    var encoded = fx.run(&env, encoded_val);
    defer encoded.deinit();
    try std.testing.expect(encoded == .success);
    try std.testing.expectEqual(@as(i64, 42), encoded.success);
}

test "CODEC-02 INF-07 native record derives distinct direction services and default representation factories" {
    var backing: mem.StaticBacking(3, memory_plan) = .{};
    var prep = try mem.PreparingMemory.prepareBorrowed(3, memory_plan, backing.slice());
    var memory = prep.seal();
    defer memory.release();

    const D = struct { memory: mem.Memory, work_region: mem.RegionId = WORK, cleanup_region: mem.RegionId = CLEANUP, increment: i64, defaults: *usize };
    const W = struct { memory: mem.Memory, work_region: mem.RegionId = WORK, cleanup_region: mem.RegionId = CLEANUP, offset: i64 };
    const Roles = struct {
        fn decode(input: *const std.json.Value) fx.Effect(i64, Issue, D) {
            return fx.Effect(i64, Issue, D).fromBorrowed(std.json.Value, input, struct {
                fn run(value: *const std.json.Value, env: *const D) fx.Exit(i64, Issue) {
                    if (value.* != .integer) return .{ .fail = Issue.init(env, .decode, .invalid_value) };
                    return .{ .success = value.integer + env.increment };
                }
            }.run);
        }
        fn encode(value: *const i64) fx.Effect(std.json.Value, Issue, W) {
            return fx.Effect(std.json.Value, Issue, W).fromBorrowed(i64, value, struct {
                fn run(input: *const i64, env: *const W) fx.Exit(std.json.Value, Issue) {
                    return .{ .success = .{ .integer = input.* + env.offset } };
                }
            }.run);
        }
        fn default(env: *const D) std.json.Value {
            env.defaults.* += 1;
            return .{ .integer = 7 };
        }
    };
    const C = comptime fx.dsl.codec(.{ .kind = .contextual, .decode = Roles.decode, .encode = Roles.encode });
    const Record = fx.dsl.nativeRecord(JsonObject(W), .{ .fields = .{
        .answer = .{ .codec = C, .presence = .required },
        .name = .{ .codec = fx.JsonCodec.borrowed_string, .presence = .optional },
        .count = .{ .codec = fx.JsonCodec.signed_integer, .presence = .defaulted, .default = Roles.default },
    }, .reject_unknown = true });
    comptime if (Record.DecodingEnvironment != D or Record.EncodingEnvironment != W) @compileError("native record must preserve independent services inferred from its actual callbacks");
    var defaults: usize = 0;
    const d: D = .{ .memory = memory, .increment = 1, .defaults = &defaults };
    const w: W = .{ .memory = memory, .offset = 2 };
    const work_alloc = try memory.allocator(WORK);
    var object: std.json.ObjectMap = .{};
    defer object.deinit(work_alloc);
    try object.put(work_alloc, "answer", .{ .integer = 41 });
    const input: std.json.Value = .{ .object = object };
    var decoding = Record.decode(&input);
    comptime if (@TypeOf(decoding) != fx.Effect(Record.Decoded, Issue, D)) @compileError("native decoding must expose exact Effect");
    var decoded_summary = decoding.mapOwned(&d, struct {
        fn summarize(v: Record.Decoded) struct { answer: i64, name_null: bool, count: i64 } {
            return .{ .answer = v.answer, .name_null = v.name == null, .count = v.count };
        }
    }.summarize);
    defer decoded_summary.deinit();
    var result = fx.run(&d, decoded_summary);
    defer result.deinit();
    try std.testing.expect(result == .success and result.success.answer == 42 and result.success.name_null and result.success.count == 7);
    try std.testing.expectEqual(@as(usize, 1), defaults);
    const val: Record.Decoded = .{ .answer = 42, .name = null, .count = 7 };
    var encoding = Record.encode(&val);
    comptime if (@TypeOf(encoding) != fx.Effect(std.json.Value, Issue, W)) @compileError("native encoding must expose exact Effect");
    const EncSummary = struct { answer: i64, count: i64, has_name: bool };
    var encoded_summary = encoding.flatMapOwned(&w, EncSummary, struct {
        fn summarize(v: std.json.Value, current: *const W) fx.Effect(EncSummary, Issue, W) {
            var mut_v = v;
            const summary: EncSummary = .{
                .answer = mut_v.object.get("answer").?.integer,
                .count = mut_v.object.get("count").?.integer,
                .has_name = mut_v.object.contains("name"),
            };
            const a = current.memory.allocator(current.work_region) catch unreachable;
            mut_v.object.deinit(a);
            return fx.Effect(EncSummary, Issue, W).succeed(summary);
        }
    }.summarize);
    defer encoded_summary.deinit();
    var encoded = fx.run(&w, encoded_summary);
    defer encoded.deinit();
    try std.testing.expect(encoded == .success);
    try std.testing.expectEqual(@as(i64, 44), encoded.success.answer);
    try std.testing.expectEqual(@as(i64, 7), encoded.success.count);
    try std.testing.expect(!encoded.success.has_name);
}

test "CODEC-01 inferred record retains duplicate unknown nullable and absent field policies with bounded parsing" {
    var backing: mem.StaticBacking(3, memory_plan) = .{};
    var prep = try mem.PreparingMemory.prepareBorrowed(3, memory_plan, backing.slice());
    var memory = prep.seal();
    defer memory.release();

    var defaults: usize = 0;
    const env: Env = .{ .memory = memory, .defaults = &defaults };
    inline for (.{ .reject, .first_wins, .last_wins }) |duplicate| {
        const Record = fx.dsl.schemaRecord(Env, .{ .fields = .{
            .answer = .{ .codec = fx.JsonCodec.signed_integer, .presence = .required },
            .maybe = .{ .codec = fx.JsonCodec.nullable(fx.JsonCodec.signed_integer), .presence = .optional },
        }, .policy = .{ .unknown_fields = .ignore, .duplicate_fields = duplicate, .issues = .first } });
        var parsed = Record.parseBytesDirect(&env, "{\"answer\":1,\"answer\":2,\"extra\":3}", limits);
        defer parsed.deinit();
        if (duplicate == .reject) {
            try std.testing.expect(parsed == .fail and parsed.fail.kind == .duplicate_field);
        } else {
            try std.testing.expect(parsed == .success);
            try std.testing.expectEqual(@as(i64, if (duplicate == .first_wins) 1 else 2), Record.get("answer", &parsed.success.value).*);
            try std.testing.expect(Record.get("maybe", &parsed.success.value).* == null);
        }
        var nullable = Record.parseBytesDirect(&env, "{\"answer\":1,\"maybe\":null}", limits);
        defer nullable.deinit();
        try std.testing.expect(nullable == .success);
        try std.testing.expect(Record.get("maybe", &nullable.success.value).* != null);
        try std.testing.expect(Record.get("maybe", &nullable.success.value).*.? == null);
        var limited = Record.parseBytesDirect(&env, "{\"answer\":1}", .{ .max_document_bytes = 8, .max_depth = 8, .max_value_bytes = 128 });
        defer limited.deinit();
        try std.testing.expect(limited == .fail and limited.fail.kind == .size_limit);
    }
    const Reject = fx.dsl.schemaRecord(Env, .{ .fields = .{ .answer = .{ .codec = fx.JsonCodec.signed_integer, .presence = .required } }, .policy = policy });
    var unknown = Reject.parseBytesDirect(&env, "{\"answer\":1,\"extra\":3}", limits);
    defer unknown.deinit();
    try std.testing.expect(unknown == .fail and unknown.fail.kind == .unknown_field);
    try std.testing.expectEqualStrings("extra", unknown.fail.path.?[0].field.items);
}

test "CODEC-01 LIFE-11 parsed inferred record keeps borrowed fields and extensions after source buffer and first owner are released" {
    var backing: mem.StaticBacking(3, memory_plan) = .{};
    var prep = try mem.PreparingMemory.prepareBorrowed(3, memory_plan, backing.slice());
    var memory = prep.seal();
    defer memory.release();

    const Record = fx.dsl.schemaRecord(Env, .{ .fields = .{
        .name = .{ .codec = fx.JsonCodec.borrowed_string, .presence = .required },
        .extras = .{ .extensions = true },
    }, .policy = .{ .unknown_fields = .preserve, .duplicate_fields = .reject, .issues = .first } });
    var defaults: usize = 0;
    const env: Env = .{ .memory = memory, .defaults = &defaults };
    const work_alloc = try memory.allocator(WORK);
    const source = try work_alloc.dupe(u8, "{\"name\":\"retained\",\"extra\":\"also retained\"}");
    var parsed = Record.parseBytesDirect(&env, source, limits);
    work_alloc.free(source);
    try std.testing.expect(parsed == .success);
    var retained = try parsed.success.clone();
    parsed.deinit();
    defer retained.deinit();
    try std.testing.expectEqualStrings("retained", Record.get("name", &retained.value).*);
    try std.testing.expectEqualStrings("also retained", Record.get("extras", &retained.value).values.get("extra").?.string);
    var encoded = fx.run(&env, Record.encodeBytes(&retained.value));
    defer encoded.deinit();
    try std.testing.expect(encoded == .success);
    try std.testing.expectEqualStrings("{\"name\":\"retained\",\"extra\":\"also retained\"}", encoded.success.items);
}

test "CODEC-06 CAP-08 owned defaults move into generated record storage and release on later failure defect interruption or failed validation" {
    var backing: mem.StaticBacking(3, memory_plan) = .{};
    var prep = try mem.PreparingMemory.prepareBorrowed(3, memory_plan, backing.slice());
    var memory = prep.seal();
    defer memory.release();

    const Record = fx.dsl.schemaRecord(Env, .{ .fields = .{
        .first = .{ .codec = defaultCodec, .presence = .defaulted, .default = freshDefault },
        .later = .{ .codec = fx.JsonCodec.signed_integer, .presence = .defaulted, .default = laterDefault },
    }, .policy = policy });
    inline for (.{ .success, .fail, .die, .interrupted }) |mode| {
        var defaults: usize = 0;
        var live: usize = 0;
        const env: Env = .{ .memory = memory, .defaults = &defaults, .live = &live, .default_mode = mode };
        const work_alloc = try memory.allocator(WORK);
        var object: std.json.ObjectMap = .{};
        defer object.deinit(work_alloc);
        const input: std.json.Value = .{ .object = object };
        var decode_eff = Record.decode(&input);
        var decode_summary = decode_eff.mapOwned(&env, struct {
            fn summarize(rec: @TypeOf(decode_eff).Success) struct { ok: bool, later: i64, live_at_return: usize } {
                var owned = rec;
                defer owned.deinit();
                const first = Record.get("first", &owned);
                return .{
                    .ok = std.mem.eql(u8, first.bytes.items, "fresh default"),
                    .later = Record.get("later", &owned).*,
                    .live_at_return = first.live.*,
                };
            }
        }.summarize);
        defer decode_summary.deinit();
        var result = fx.run(&env, decode_summary);
        try std.testing.expectEqual(@as(usize, 1), defaults);
        switch (@as(DefaultMode, mode)) {
            .success => {
                try std.testing.expect(result == .success);
                try std.testing.expectEqual(@as(usize, 1), result.success.live_at_return);
                try std.testing.expect(result.success.ok);
                try std.testing.expectEqual(@as(i64, 7), result.success.later);
            },
            .fail => try std.testing.expect(result == .fail),
            .die => try std.testing.expect(result == .die),
            .interrupted => try std.testing.expect(result == .interrupted),
        }
        try std.testing.expectEqual(@as(usize, 0), live);
        result.deinit();
        try std.testing.expectEqual(@as(usize, 0), live);
    }
    var defaults: usize = 0;
    var live: usize = 0;
    const env: Env = .{ .memory = memory, .defaults = &defaults, .live = &live, .invalid_default = true };
    const input: std.json.Value = .{ .object = .{} };
    var invalid_eff = Record.decode(&input);
    var invalid_summary = invalid_eff.mapOwned(&env, struct {
        fn ok(value: @TypeOf(invalid_eff).Success) bool {
            var owned = value;
            owned.deinit();
            return true;
        }
    }.ok);
    defer invalid_summary.deinit();
    var invalid = fx.run(&env, invalid_summary);
    defer invalid.deinit();
    try std.testing.expect(invalid == .fail and invalid.fail.direction == .decode);
    try std.testing.expectEqualStrings("first", invalid.fail.path.?[0].field.items);
    try std.testing.expectEqual(@as(usize, 0), live);
}

test "CODEC-02 CODEC-06 LIFE-11 pending native record retains initialized owned fields through join and transfers them beyond frame teardown" {
    const D = struct {
        memory: mem.Memory,
        io: IoTopo,
        work_region: mem.RegionId = WORK,
        cleanup_region: mem.RegionId = CLEANUP,
        defaults: *usize,
        live: *usize,
        gate: *Gate,
    };
    const PendingBytes = struct {
        pub const effect_owned_payload = true;
        storage: DefaultBytes,
        pub fn deinit(self: *@This()) void {
            self.storage.deinit();
        }
        pub fn clone(self: *const @This()) error{OutOfMemory}!@This() {
            const bytes = try self.storage.bytes.clone();
            self.storage.live.* += 1;
            return .{ .storage = .{ .bytes = bytes, .live = self.storage.live, .valid = self.storage.valid } };
        }
    };
    const Roles = struct {
        fn decodeFirst(input: *const std.json.Value) fx.Effect(PendingBytes, Issue, D) {
            return fx.Effect(PendingBytes, Issue, D).fromBorrowed(std.json.Value, input, struct {
                fn run(_: *const std.json.Value, env: *const D) fx.Exit(PendingBytes, Issue) {
                    const made = freshDefault(&.{ .memory = env.memory, .defaults = env.defaults, .live = env.live });
                    return switch (made) {
                        .success => |value| .{ .success = .{ .storage = value } },
                        .fail => |issue| .{ .fail = issue },
                        .die => |defect| .{ .die = defect },
                        .interrupted => .interrupted,
                        .finalization_failed => |details| .{ .finalization_failed = details },
                    };
                }
            }.run);
        }
        fn encodeFirst(value: *const PendingBytes) fx.Effect(std.json.Value, Issue, D) {
            return fx.Effect(std.json.Value, Issue, D).fromBorrowed(PendingBytes, value, struct {
                fn run(input: *const PendingBytes, _: *const D) fx.Exit(std.json.Value, Issue) {
                    return .{ .success = .{ .string = input.storage.bytes.items } };
                }
            }.run);
        }
        fn decodeLater(_: *const std.json.Value) fx.Effect(i64, Issue, D) {
            return fx.Effect(i64, Issue, D).fromAsync(struct {
                fn start(env: *const D, tok: ?*const fx.Cancellation) fx.Exit(i64, Issue) {
                    return env.gate.wait(tok);
                }
            }.start);
        }
        fn encodeLater(value: *const i64) fx.Effect(std.json.Value, Issue, D) {
            return fx.Effect(std.json.Value, Issue, D).fromBorrowed(i64, value, struct {
                fn run(input: *const i64, _: *const D) fx.Exit(std.json.Value, Issue) {
                    return .{ .success = .{ .integer = input.* } };
                }
            }.run);
        }
    };
    const first = comptime fx.dsl.codec(.{ .kind = .contextual, .decode = Roles.decodeFirst, .encode = Roles.encodeFirst });
    const later = comptime fx.dsl.codec(.{ .kind = .contextual, .decode = Roles.decodeLater, .encode = Roles.encodeLater });
    const Record = fx.dsl.nativeRecord(JsonObject(D), .{ .fields = .{
        .first = .{ .codec = first, .presence = .required },
        .later = .{ .codec = later, .presence = .required },
    }, .reject_unknown = true });
    inline for (.{ false, true }) |cancel| {
        var backing: mem.StaticBacking(3, memory_plan) = .{};
        var prep = try mem.PreparingMemory.prepareBorrowed(3, memory_plan, backing.slice());
        var prep_io = try PrepIo.prepare(&prep, .{});
        var io_topo = prep_io.seal();
        defer io_topo.deinit();
        var memory = prep.seal();
        defer memory.release();

        var gate: Gate = .{ .io = io_topo.controlIo(), .result = .{ .success = 7 } };
        var defaults: usize = 0;
        var live: usize = 0;
        const env: D = .{ .memory = memory, .io = io_topo, .defaults = &defaults, .live = &live, .gate = &gate };
        const work_alloc = try memory.allocator(WORK);
        var object: std.json.ObjectMap = .{};
        try object.put(work_alloc, "first", .null);
        try object.put(work_alloc, "later", .{ .integer = 7 });
        const input: std.json.Value = .{ .object = object };
        var described = Record.decode(&input);
        var summarized = described.mapOwned(&env, struct {
            fn summarize(rec: @TypeOf(described).Success) struct { ok: bool, later: i64, live_at_return: usize } {
                var owned = rec;
                defer owned.deinit();
                return .{
                    .ok = std.mem.eql(u8, owned.value.first.storage.bytes.items, "fresh default"),
                    .later = owned.value.later,
                    .live_at_return = owned.value.first.storage.live.*,
                };
            }
        }.summarize);
        var pending = fx.runAsync(CONTROL, &env, summarized);
        summarized.deinit();
        gate.started.waitUncancelable(io_topo.controlIo());
        try std.testing.expectEqual(@as(usize, 1), live);
        try std.testing.expectEqual(@as(usize, 1), defaults);
        if (cancel) pending.request();
        gate.proceed.set(io_topo.controlIo());
        var result = pending.join();
        pending.deinit();
        object.deinit(work_alloc);
        try std.testing.expect(gate.joined.load(.acquire));
        if (cancel) {
            try std.testing.expect(result == .interrupted);
            try std.testing.expectEqual(@as(usize, 0), live);
        } else {
            try std.testing.expect(result == .success);
            try std.testing.expectEqual(@as(usize, 1), result.success.live_at_return);
            try std.testing.expect(result.success.ok);
            try std.testing.expectEqual(@as(i64, 7), result.success.later);
        }
        result.deinit();
        try std.testing.expectEqual(@as(usize, 0), live);
    }
}

test "CODEC-06 CAP-08 generated default ownership adapts Exit composite values without cloning their exclusive owners" {
    var backing: mem.StaticBacking(3, memory_plan) = .{};
    var prep = try mem.PreparingMemory.prepareBorrowed(3, memory_plan, backing.slice());
    var memory = prep.seal();
    defer memory.release();

    const Value = struct { token: DefaultBytes };
    const Roles = struct {
        fn decode(_: *const std.json.Value) fx.Result(Value, Issue) {
            return .{ .err = Issue.pure(.decode, .invalid_value) };
        }
        fn encode(value: *const Value) fx.Result(std.json.Value, Issue) {
            return .{ .ok = .{ .integer = @intCast(value.token.bytes.items.len) } };
        }
        fn default(env: *const Env) fx.Exit(Value, Issue) {
            const made = freshDefault(env);
            return switch (made) {
                .success => |token| .{ .success = .{ .token = token } },
                .fail => |issue| .{ .fail = issue },
                .die => |defect| .{ .die = defect },
                .interrupted => .interrupted,
                .finalization_failed => |details| .{ .finalization_failed = details },
            };
        }
    };
    const C = comptime fx.dsl.codec(.{ .kind = .pure, .decode = Roles.decode, .encode = Roles.encode });
    const Record = fx.dsl.schemaRecord(Env, .{ .fields = .{
        .owned = .{ .codec = C, .presence = .defaulted, .default = Roles.default },
    }, .policy = policy });
    var defaults: usize = 0;
    var live: usize = 0;
    const env: Env = .{ .memory = memory, .defaults = &defaults, .live = &live };
    const input: std.json.Value = .{ .object = .{} };
    var described = Record.decode(&input);
    try std.testing.expectEqual(@as(usize, 0), defaults);
    for (0..2) |_| {
        var view = described.borrow();
        var summarized = view.mapOwned(&env, struct {
            fn summarize(rec: @TypeOf(described).Success) struct { ok: bool, live_now: usize } {
                var owned = rec;
                defer owned.deinit();
                const tok = &Record.get("owned", &owned).value.token;
                return .{ .ok = std.mem.eql(u8, tok.bytes.items, "fresh default"), .live_now = tok.live.* };
            }
        }.summarize);
        defer summarized.deinit();
        var result = fx.run(&env, summarized);
        try std.testing.expect(result == .success);
        try std.testing.expect(result.success.ok);
        try std.testing.expectEqual(@as(usize, 1), result.success.live_now);
        result.deinit();
        try std.testing.expectEqual(@as(usize, 0), live);
    }
    try std.testing.expectEqual(@as(usize, 2), defaults);
}

test "CODEC-06 LIFE-01 native default retains owned finalization metadata while prior field owners unwind" {
    var backing: mem.StaticBacking(3, memory_plan) = .{};
    var prep = try mem.PreparingMemory.prepareBorrowed(3, memory_plan, backing.slice());
    var memory = prep.seal();
    defer memory.release();

    const Later = struct {
        fn create(env: *const Env) fx.Exit(i64, Issue) {
            var primary = Issue.init(env, .decode, .invalid_value);
            primary.prependField("factory") catch {
                primary.deinit();
                return .{ .die = fx.Defect.out_of_memory("primary issue allocation failed") };
            };
            var cleanup = Issue.init(env, .decode, .invalid_value);
            cleanup.prependField("release") catch {
                primary.deinit();
                cleanup.deinit();
                return .{ .die = fx.Defect.out_of_memory("cleanup issue allocation failed") };
            };
            return .{ .finalization_failed = .{ .primary = .{ .failed = primary }, .first = .{ .release_failure = cleanup } } };
        }
    };
    const Record = fx.dsl.schemaRecord(Env, .{ .fields = .{
        .first = .{ .codec = defaultCodec, .presence = .defaulted, .default = freshDefault },
        .later = .{ .codec = fx.JsonCodec.signed_integer, .presence = .defaulted, .default = Later.create },
    }, .policy = policy });
    var defaults: usize = 0;
    var live: usize = 0;
    const env: Env = .{ .memory = memory, .defaults = &defaults, .live = &live };
    const input: std.json.Value = .{ .object = .{} };
    var described = Record.decode(&input);
    var summarized = described.mapOwned(&env, struct {
        fn ok(v: @TypeOf(described).Success) bool {
            var owned = v;
            owned.deinit();
            return true;
        }
    }.ok);
    defer summarized.deinit();
    var result = fx.run(&env, summarized);
    defer result.deinit();
    try std.testing.expectEqual(@as(usize, 0), live);
    try std.testing.expect(result == .finalization_failed);
    try std.testing.expect(result.finalization_failed.primary == .failed);
    try std.testing.expect(result.finalization_failed.first == .release_failure);
    try std.testing.expectEqualStrings("factory", result.finalization_failed.primary.failed.path.?[0].field.items);
    try std.testing.expectEqualStrings("release", result.finalization_failed.first.release_failure.path.?[0].field.items);
}
