const std = @import("std");
const fx = @import("effect");
const mem = fx.memory;

const Issue = fx.SchemaIssue.Issue;
const META: mem.RegionId = mem.RegionId.named("ep_meta");
const WORK: mem.RegionId = mem.RegionId.named("ep_work");
const CLEANUP: mem.RegionId = mem.RegionId.named("ep_cleanup");
const CONTROL_DOMAIN: fx.io.IoDomainId = fx.io.IoDomainId.named("ep_control");

const ep_io_plan = fx.io.comptimeIoPlan(1, .{
    .control = CONTROL_DOMAIN,
    .domains = .{.{
        .id = CONTROL_DOMAIN,
        .kind = .threaded,
        .capabilities = .{ .threaded = true, .control = true },
        .region = CLEANUP,
        .maximum_owned = 2,
    }},
});
const PrepIo = fx.io.PreparingIo(1, ep_io_plan);
const IoTopo = fx.io.IoTopology(1, ep_io_plan);

const ep_meta_bytes = mem.demand.partitionBytes(true, 3, &.{});
const ep_work_bytes = mem.demand.partitionBytes(false, 3, &.{
    mem.AllocationSpec.slice(u8, 32 * 1024, @alignOf(u64)),
});
const ep_cleanup_bytes = mem.demand.partitionBytes(false, 3, &.{
    PrepIo.headerAllocationSpec(),
    PrepIo.taskPoolAllocationSpec(CONTROL_DOMAIN),
    mem.AllocationSpec.of(u64, 1024),
});
const ep_plan = mem.comptimePlan(3, .{
    .total = mem.Bytes.new(mem.demand.sumBytes(&.{ ep_meta_bytes, ep_work_bytes, ep_cleanup_bytes })),
    .policy = .bounded_allocation,
    .metadata_region = META,
    .partitions = .{
        .{ .id = META, .capacity = mem.Bytes.new(ep_meta_bytes) },
        .{ .id = WORK, .capacity = mem.Bytes.new(ep_work_bytes) },
        .{ .id = CLEANUP, .capacity = mem.Bytes.new(ep_cleanup_bytes) },
    },
});
var ep_backing: mem.StaticBacking(3, ep_plan) = .{};

const Counts = struct { states: usize = 0, payloads: usize = 0 };
const R = struct {
    memory: mem.Memory,
    work_region: mem.RegionId,
    cleanup_region: mem.RegionId,
    io: IoTopo,
    handled: *usize,
    counts: ?*Counts = null,
    storage: ?*const fx.KeyValueStore(@This(), void) = null,
};
const F = enum { invalid_amount };
const Handler = struct {
    fn deposit(value: *const i64, env: *const R) fx.Effect(i64, void, R) {
        env.handled.* += 1;
        return fx.Effect(i64, void, R).succeed(value.*);
    }
    fn double(value: *const bool, env: *const R) fx.Effect(i64, void, R) {
        env.handled.* += 1;
        return fx.Effect(i64, void, R).succeed(if (value.*) 2 else 1);
    }
    fn add(state: *i64, value: *const i64) fx.Result(void, F) {
        if (value.* < 0) return .{ .err = .invalid_amount };
        state.* += value.*;
        return .{ .ok = {} };
    }
    fn multiply(state: *i64, value: *const bool) void {
        if (value.*) state.* *= 2;
    }
};
const deposit = fx.dsl.event(.{ .tag = "deposit", .version = 1, .payload = fx.JsonCodec.signed_integer, .success = fx.JsonCodec.signed_integer, .failure = fx.JsonCodec.null_value, .handler = Handler.deposit });
const double = fx.dsl.event(.{ .tag = "double", .version = 2, .payload = fx.JsonCodec.boolean, .success = fx.JsonCodec.signed_integer, .failure = fx.JsonCodec.null_value, .handler = Handler.double });
const Projection = fx.dsl.projection(.{ .state = fx.JsonCodec.signed_integer, .cases = .{ fx.dsl.eventCase(deposit, Handler.add), fx.dsl.eventCase(double, Handler.multiply) }, .limits = .{ .max_document_bytes = 256, .max_depth = 8, .max_value_bytes = 64, .max_integer_digits = 10 } });

fn page(allocator: std.mem.Allocator, tags: []const []const u8, texts: []const []const u8) !fx.EventReadPage {
    const entries = try allocator.alloc(fx.EventEntry, tags.len);
    var count: usize = 0;
    errdefer {
        for (entries[0..count]) |*entry| entry.deinit();
        allocator.free(entries);
    }
    for (tags, texts, 0..) |tag, text, i| {
        const tag_bytes = try allocator.dupe(u8, tag);
        errdefer allocator.free(tag_bytes);
        const event_id = try allocator.dupe(u8, "fixture-event-id");
        errdefer allocator.free(event_id);
        const encoded = try allocator.dupe(u8, text);
        entries[i] = .{
            .tag = .{ .items = tag_bytes, .allocator = allocator },
            .event_id = .{ .items = event_id, .allocator = allocator },
            .encoded = .{ .items = encoded, .allocator = allocator },
            .cursor = .{ .sequence = i + 1 },
            .schema_version = if (std.mem.eql(u8, tag, "double")) 2 else 1,
        };
        count += 1;
    }
    return .{ .entries = .{ .items = entries, .allocator = allocator }, .next = .{ .sequence = entries.len }, .more = false };
}

test "EVENT-01 EVENT-02 INF-09 COMP-03 typed event cases derive decoder identity and pure fold associations" {
    var prep = try mem.PreparingMemory.prepareBorrowed(3, ep_plan, ep_backing.slice());
    var prep_io = try PrepIo.prepare(&prep, .{});
    var topo = prep_io.seal();
    defer topo.deinit();
    var memory = prep.seal();
    defer memory.release();
    const alloc = try memory.allocator(WORK);

    var handled: usize = 0;
    const env: R = .{ .memory = memory, .work_region = WORK, .cleanup_region = CLEANUP, .io = topo, .handled = &handled };
    var history = try page(alloc, &.{ "deposit", "double" }, &.{ "4", "true" });
    defer history.deinit();
    const initial: i64 = 1;
    var program = Projection.replayPage(&env, &initial, .before_first, &history);
    defer program.deinit();
    comptime if (@TypeOf(program) != fx.Effect(fx.EventProjection.Replayed(i64), fx.EventProjection.Error(F), R)) @compileError("typed replay must remain exact inferred Effect");
    var result = fx.run(&env, program);
    defer result.deinit();
    try std.testing.expect(result == .success);
    try std.testing.expectEqual(@as(i64, 10), result.success.state);
    try std.testing.expectEqual(@as(u64, 2), result.success.cursor.sequence);
    try std.testing.expectEqual(@as(usize, 0), handled);
    try std.testing.expectEqual(@as(i64, 1), initial);
}

const OwnedState = struct {
    pub const effect_owned_payload = true;
    allocator: std.mem.Allocator,
    bytes: []u8,
    amount: i64,
    counts: *Counts,
    pub fn deinit(self: *@This()) void {
        self.allocator.free(self.bytes);
        self.counts.states -= 1;
    }
    pub fn clone(self: *const @This()) error{OutOfMemory}!@This() {
        const bytes = try self.allocator.dupe(u8, self.bytes);
        self.counts.states += 1;
        return .{ .allocator = self.allocator, .bytes = bytes, .amount = self.amount, .counts = self.counts };
    }
};
const OwnedAmount = struct {
    pub const effect_owned_payload = true;
    allocator: std.mem.Allocator,
    bytes: []u8,
    value: i64,
    counts: *Counts,
    pub fn deinit(self: *@This()) void {
        self.allocator.free(self.bytes);
        self.counts.payloads -= 1;
    }
};
const Owned = struct {
    const Decode = fx.Effect(OwnedAmount, Issue, R);
    const FoldError = enum { out_of_memory, invalid };
    fn decode(input: *const std.json.Value) Decode {
        return Decode.fromBorrowed(std.json.Value, input, convert);
    }
    fn convert(input: *const std.json.Value, env: *const R) fx.Exit(OwnedAmount, Issue) {
        if (input.* != .number_string) return .{ .fail = Issue.init(env, .decode, .invalid_value) };
        const value = std.fmt.parseInt(i64, input.number_string, 10) catch return .{ .fail = Issue.init(env, .decode, .invalid_number) };
        const alloc = env.memory.allocator(env.work_region) catch
            return .{ .die = fx.Defect.out_of_memory("event work region unavailable") };
        const bytes = alloc.dupe(u8, input.number_string) catch
            return .{ .die = fx.Defect.out_of_memory("event payload bytes allocation failed") };
        env.counts.?.payloads += 1;
        return .{ .success = .{ .allocator = alloc, .bytes = bytes, .value = value, .counts = env.counts.? } };
    }
    fn encode(input: *const OwnedAmount) fx.Effect(std.json.Value, Issue, R) {
        return fx.Effect(std.json.Value, Issue, R).fromBorrowed(OwnedAmount, input, struct {
            fn value(payload: *const OwnedAmount, _: *const R) fx.Exit(std.json.Value, Issue) {
                return .{ .success = .{ .number_string = payload.bytes } };
            }
        }.value);
    }
    fn handler(input: *const OwnedAmount, _: *const R) fx.Effect(i64, void, R) {
        return fx.Effect(i64, void, R).succeed(input.value);
    }
    fn fold(state: *OwnedState, payload: *const OwnedAmount) fx.Result(void, FoldError) {
        if (payload.value < 0) return .{ .err = .invalid };
        const bytes = state.allocator.dupe(u8, payload.bytes) catch return .{ .err = .out_of_memory };
        state.allocator.free(state.bytes);
        state.bytes = bytes;
        state.amount += payload.value;
        return .{ .ok = {} };
    }
    fn decodeState(_: *const std.json.Value) fx.Result(OwnedState, Issue) {
        return .{ .err = Issue.pure(.decode, .invalid_value) };
    }
    fn encodeState(state: *const OwnedState) fx.Result(std.json.Value, Issue) {
        return .{ .ok = .{ .integer = state.amount } };
    }
};
const owned_codec = fx.Codec(OwnedAmount, std.json.Value, R, R).init(Owned.decode, Owned.encode);
const owned_handler = fx.dsl.event(.{ .tag = "owned", .version = 1, .payload = owned_codec, .success = fx.JsonCodec.signed_integer, .failure = fx.JsonCodec.null_value, .handler = Owned.handler });
const owned_state_codec = fx.PureCodec(OwnedState, std.json.Value).init(Owned.decodeState, Owned.encodeState);
const OwnedProjection = fx.dsl.projection(.{ .state = owned_state_codec, .cases = .{fx.dsl.events.caseWith(owned_handler, .{ .fold = Owned.fold, .duplicate_fields = .reject })}, .limits = .{ .max_document_bytes = 256, .max_depth = 8, .max_value_bytes = 64 } });

test "EVENT-07 owning contextual event payloads and private projection state survive replay" {
    var prep = try mem.PreparingMemory.prepareBorrowed(3, ep_plan, ep_backing.slice());
    var prep_io = try PrepIo.prepare(&prep, .{});
    var topo = prep_io.seal();
    defer topo.deinit();
    var memory = prep.seal();
    defer memory.release();
    const alloc = try memory.allocator(WORK);

    var handled: usize = 0;
    var counts: Counts = .{};
    const env: R = .{ .memory = memory, .work_region = WORK, .cleanup_region = CLEANUP, .io = topo, .handled = &handled, .counts = &counts };
    var history = try page(alloc, &.{ "owned", "owned" }, &.{ "3", "4" });
    defer history.deinit();
    var initial: OwnedState = .{ .allocator = alloc, .bytes = try alloc.dupe(u8, "initial"), .amount = 1, .counts = &counts };
    counts.states += 1;
    defer initial.deinit();
    var program = OwnedProjection.replayPage(&env, &initial, .before_first, &history);
    var summarized = program.mapOwned(&env, struct {
        fn summarize(res: @TypeOf(program).Success) struct { amount: i64, bytes: fx.OwnedSlice(u8) } {
            var owned = res;
            defer owned.deinit();
            const copy = owned.state.allocator.dupe(u8, owned.state.bytes) catch @panic("summary alloc failed");
            return .{ .amount = owned.state.amount, .bytes = .{ .items = copy, .allocator = owned.state.allocator } };
        }
    }.summarize);
    defer summarized.deinit();
    var result = fx.run(&env, summarized);
    try std.testing.expect(result == .success);
    try std.testing.expectEqual(@as(i64, 8), result.success.amount);
    try std.testing.expectEqualStrings("4", result.success.bytes.items);
    result.deinit();
    try std.testing.expectEqual(@as(usize, 1), counts.states);
    try std.testing.expectEqual(@as(usize, 0), counts.payloads);
    try std.testing.expectEqualStrings("initial", initial.bytes);
}

const Persistence = struct {
    const Failure = fx.PersistenceError(void);
    const Out = fx.Effect(i64, Failure, R);
    const Input = struct {
        key: fx.OwnedSlice(u8),
        owner: struct {
            pub const effect_owned_payload = true;
            disposed: *usize,
            pub fn deinit(self: *@This()) void {
                self.disposed.* += 1;
            }
        },
    };
    fn encode(value: *const i64, env: *const R) fx.Exit(fx.OwnedSlice(u8), Issue) {
        const alloc = env.memory.allocator(env.work_region) catch
            return .{ .die = fx.Defect.out_of_memory("persistence work region unavailable") };
        const bytes = std.fmt.allocPrint(alloc, "{d}", .{value.*}) catch
            return .{ .die = fx.Defect.out_of_memory("persistence encode allocation failed") };
        return .{ .success = .{ .items = bytes, .allocator = alloc } };
    }
    fn encodeError(_: *const void, env: *const R) fx.Exit(fx.OwnedSlice(u8), Issue) {
        const alloc = env.memory.allocator(env.work_region) catch
            return .{ .die = fx.Defect.out_of_memory("persistence work region unavailable") };
        return .{ .success = .{ .items = alloc.dupe(u8, "unit") catch
            return .{ .die = fx.Defect.out_of_memory("persistence error bytes allocation failed") }, .allocator = alloc } };
    }
    fn decode(bytes: []const u8, env: *const R) fx.Exit(i64, Issue) {
        return .{ .success = std.fmt.parseInt(i64, bytes, 10) catch return .{ .fail = Issue.init(env, .decode, .invalid_number) } };
    }
    fn decodeError(_: []const u8, _: *const R) fx.Exit(void, Issue) {
        return .{ .success = {} };
    }
    const codec = fx.dsl.persistence.payloadCodec(.{ .encode_success = encode, .encode_failure = encodeError, .decode_success = decode, .decode_failure = decodeError });
    fn store(_: *const Input, env: *const R) *const fx.KeyValueStore(R, void) {
        return env.storage.?;
    }
    fn key(input: *const Input, _: *const R) []const u8 {
        return input.key.items;
    }
    fn expiry(_: *const Input, _: *const R) fx.Deadline {
        return .never;
    }
    fn body(view: anytype, env: *const R) Out {
        var writing = view.write(env, .{ .success = 27 });
        return writing.flatMapCapturedOwned(env, i64, view, struct {
            fn written(pointer: *const @TypeOf(view), ack: fx.WriteAcknowledgement, current: *const R) Out {
                if (ack != .committed) return Out.fromOwnedOutcome(current, .{ .fail = .uncertain_commit });
                var reading = pointer.*.read(current);
                return reading.mapOwned(current, struct {
                    fn value(read: fx.PersistedResultRead(i64, void)) i64 {
                        var owned = read;
                        defer owned.deinit();
                        std.debug.assert(owned == .found and owned.found.value == .success);
                        return owned.found.value.success;
                    }
                }.value);
            }
        }.written);
    }
    fn now(_: *const R) fx.WallInstant {
        return .{ .unix_nanoseconds = 0 };
    }
    const metadata = .{ .codec = codec, .schema_version = 3, .limits = .{ .max_payload_bytes = 1024, .max_cleanup_records = 8, .max_total_bytes = 4096 }, .store = store, .key = key, .expiry = expiry, .body = body };
};

test "EVENT-05 DECL-01 DECL-03 typed persistence derives channels and owns runtime keys through write and read" {
    var prep = try mem.PreparingMemory.prepareBorrowed(3, ep_plan, ep_backing.slice());
    var prep_io = try PrepIo.prepare(&prep, .{});
    var topo = prep_io.seal();
    defer topo.deinit();
    var memory = prep.seal();
    defer memory.release();
    const alloc = try memory.allocator(WORK);

    var handled: usize = 0;
    var disposed: usize = 0;
    var env: R = .{ .memory = memory, .work_region = WORK, .cleanup_region = CLEANUP, .io = topo, .handled = &handled };
    var persistence = fx.MemoryPersistence(R, Persistence.now).init(&env, alloc);
    defer persistence.deinit();
    const store = persistence.keyValue();
    env.storage = &store;
    const key = fx.PrimaryKey.encodeDirect(alloc, "projection", &.{.{ .text = "account" }});
    std.debug.assert(key == .success);
    var program = fx.dsl.persistence.declared(&env, .{ .definition = fx.dsl.declareMetadata(Persistence.metadata), .inputs = Persistence.Input{ .key = key.success, .owner = .{ .disposed = &disposed } } });
    comptime if (@TypeOf(program) != Persistence.Out) @compileError("captured persistence must expose exact inferred Effect");
    var result = fx.run(&env, program);
    program.deinit();
    defer result.deinit();
    try std.testing.expectEqual(@as(usize, 1), disposed);
    try std.testing.expect(result == .success);
    try std.testing.expectEqual(@as(i64, 27), result.success);
}

test "EVENT-03 EVENT-04 failed decode fold unknown identity and version never publish partial cursor or state" {
    const Mode = enum { decoding, fold, identity, version, history_gap, page_cursor };
    inline for (std.meta.tags(Mode)) |mode| {
        var prep = try mem.PreparingMemory.prepareBorrowed(3, ep_plan, ep_backing.slice());
        var prep_io = try PrepIo.prepare(&prep, .{});
        var topo = prep_io.seal();
        defer topo.deinit();
        var memory = prep.seal();
        defer memory.release();
        const alloc = try memory.allocator(WORK);

        var handled: usize = 0;
        const env: R = .{ .memory = memory, .work_region = WORK, .cleanup_region = CLEANUP, .io = topo, .handled = &handled };
        var history = try page(alloc, &.{ "deposit", "double" }, &.{ "4", if (mode == .decoding) "42" else "true" });
        defer history.deinit();
        if (mode == .fold) {
            alloc.free(history.entries.items[0].encoded.items);
            history.entries.items[0].encoded.items = try alloc.dupe(u8, "-1");
        }
        if (mode == .identity) {
            alloc.free(history.entries.items[1].tag.items);
            history.entries.items[1].tag.items = try alloc.dupe(u8, "foreign");
        }
        if (mode == .version) history.entries.items[1].schema_version = 3;
        if (mode == .history_gap) history.entries.items[1].cursor.sequence = 3;
        if (mode == .page_cursor) history.next.sequence = 3;
        const initial: i64 = 1;
        var program = Projection.replayPage(&env, &initial, .before_first, &history);
        defer program.deinit();
        var result = fx.run(&env, program);
        defer result.deinit();
        try std.testing.expect(result == .fail);
        switch (mode) {
            .decoding => try std.testing.expect(result.fail == .schema),
            .fold => try std.testing.expect(result.fail == .fold and result.fail.fold == .invalid_amount),
            .identity => try std.testing.expect(result.fail == .unknown_event),
            .version => try std.testing.expect(result.fail == .incompatible_version),
            .history_gap => try std.testing.expect(result.fail == .history_gap),
            .page_cursor => try std.testing.expect(result.fail == .malformed_page),
        }
        try std.testing.expectEqual(@as(i64, 1), initial);
        try std.testing.expectEqual(@as(usize, 0), handled);
    }
}

test "DECL-01 DECL-03 DECL-04 INF-08 entity and event declarations normalize codecs and mix with canonical registries" {
    var prep = try mem.PreparingMemory.prepareBorrowed(3, ep_plan, ep_backing.slice());
    var prep_io = try PrepIo.prepare(&prep, .{});
    var topo = prep_io.seal();
    defer topo.deinit();
    var memory = prep.seal();
    defer memory.release();

    const Helpers = struct {
        fn entity(payload: *const i64, _: *const R) fx.Effect(i64, void, R) {
            return fx.Effect(i64, void, R).succeed(payload.*);
        }
        fn request(_: *const R) *const i64 {
            return &@as(i64, 11);
        }
    };
    const declared = comptime fx.dsl.entity(.{ .group = "account", .version = 1, .request = fx.JsonCodec.signed_integer, .success = fx.JsonCodec.signed_integer, .failure = fx.JsonCodec.null_value, .handler = Helpers.entity });
    const legacy = comptime fx.ClusterEntity(@TypeOf(fx.JsonCodec.signed_integer), @TypeOf(fx.JsonCodec.signed_integer), @TypeOf(fx.JsonCodec.null_value)).define("legacy", 1, fx.JsonCodec.signed_integer, fx.JsonCodec.signed_integer, fx.JsonCodec.null_value).handledBy(R, Helpers.entity);
    const Registry = fx.ClusterEntityRegistry(.{ declared, legacy });
    try std.testing.expect(Registry.resolve("account", 1) == .ok);
    try std.testing.expect(Registry.resolve("legacy", 1) == .ok);
    var handled: usize = 0;
    const env: R = .{ .memory = memory, .work_region = WORK, .cleanup_region = CLEANUP, .io = topo, .handled = &handled };
    const description = comptime declared.invoke(Helpers.request);
    comptime if (@TypeOf(description) != fx.Effect(i64, void, R)) @compileError("entity invocation must remain exact Effect");
    var result = fx.run(&env, description);
    defer result.deinit();
    try std.testing.expect(result == .success and result.success == 11);
    const Events = fx.EventGroup(.{ deposit, double });
    try std.testing.expect(Events.resolve("deposit", 1) == .ok);
    try std.testing.expect(Events.resolve("double", 2) == .ok);
}
