//! EX-08: activation resources own typed replay and atomic checkpoint work.
//! Uses `mem.SlotPool(Live)`, `comptimePlan` + `StaticBacking`, `IoTopology`,
//! `fx.dsl.env`, and `fx.dsl.err` with zero OS heap allocations.
const std = @import("std");
const fx = @import("effect");
const mem = fx.memory;
const rpc = @import("rpc_session.zig");
const A = fx.dsl.activation;

const META: mem.RegionId = mem.RegionId.named("metadata");
const POOLS: mem.RegionId = mem.RegionId.named("pools");
const WORK: mem.RegionId = mem.RegionId.named("work_frames");
const CLEANUP: mem.RegionId = mem.RegionId.named("cleanup_frames");
const CONTROL: fx.io.IoDomainId = fx.io.IoDomainId.named("control");

const PARTITION_COUNT: usize = 4;
const CAPACITY: usize = 1;

pub const E = enum { stale, unavailable, invalid, projection, persistence, conflict, rpc };

pub const io_plan = fx.io.plan(1, .{
    .control = CONTROL,
    .domains = .{
        .{
            .id = CONTROL,
            .kind = .threaded,
            .capabilities = .{ .threaded = true, .control = true },
            .region = CLEANUP,
            .maximum_owned = CAPACITY,
        },
    },
});
const PrepIo = fx.io.PreparingIo(1, io_plan);
pub const IoTopo = fx.io.IoTopology(1, io_plan);

pub const Live = struct { generation: u64 };
pub const LivePool = mem.SlotPool(Live);
pub const LiveLease = LivePool.Lease;

pub const R = struct {
    memory: mem.Memory,
    io: IoTopo,
    work_region: mem.RegionId,
    cleanup_region: mem.RegionId,
    frames: mem.RunFrames,
    lives: LivePool,
    generation: u64 = 1,
    acquired: *usize,
    released: *usize,
    resource: *const Resource = undefined,
    checkpoints: *const Store = undefined,
    rpc: ?*const rpc.Root = null,
};

const Store = fx.AtomicProjectionCheckpoint(R, void);
const Resource = fx.ClusterEntityResource(LiveLease, E, R);
const Number = fx.Effect(i64, E, R);

const Event = fx.dsl.event(.{
    .tag = "credit",
    .version = 1,
    .payload = fx.JsonCodec.signed_integer,
    .success = fx.JsonCodec.signed_integer,
    .failure = fx.JsonCodec.null_value,
    .handler = Calls.event,
});
const Projection = fx.dsl.projection(.{
    .state = fx.JsonCodec.signed_integer,
    .cases = .{fx.dsl.eventCase(Event, Calls.fold)},
    .limits = .{ .max_document_bytes = 128, .max_depth = 4, .max_value_bytes = 32 },
});

const Loaded = struct {
    state: i64,
    cursor: fx.EventCursor,
    revision: fx.ProjectionCheckpointRevision,
};
const Input = struct {
    id: []const u8,
    generation: u64,
    history: *const fx.EventReadPage,
};
const Work = struct {
    request: *const Input,
    resource: fx.ResourceValue(LiveLease),
};

const WorkFrame = struct {
    state: i64,
    generation: u64,
};

const META_BYTES = mem.demand.partitionBytes(true, PARTITION_COUNT, &.{});
const POOL_BYTES = mem.demand.partitionBytes(false, PARTITION_COUNT, &.{
    LivePool.storageSpec(CAPACITY),
});
const WORK_BYTES = mem.demand.partitionBytes(false, PARTITION_COUNT, &.{
    mem.FramePool(.work).storageSpec(16, @max(@sizeOf(WorkFrame), 2048), @max(@alignOf(WorkFrame), 16)),
    mem.AllocationSpec.slice(u8, 32768, 16),
});
const CLEANUP_BYTES = mem.demand.partitionBytes(false, PARTITION_COUNT, &.{
    mem.FramePool(.cleanup).storageSpec(16, @max(@sizeOf(WorkFrame), 2048), @max(@alignOf(WorkFrame), 16)),
    mem.AllocationSpec.slice(u8, 16384, 16),
    PrepIo.headerAllocationSpec(),
    PrepIo.taskPoolAllocationSpec(CONTROL),
});
const TOTAL_BYTES = mem.demand.sumBytes(&.{ META_BYTES, POOL_BYTES, WORK_BYTES, CLEANUP_BYTES });

const memory_plan = mem.comptimePlan(PARTITION_COUNT, .{
    .total = mem.Bytes.new(TOTAL_BYTES),
    .policy = .bounded_allocation,
    .metadata_region = META,
    .partitions = .{
        .{ .id = META, .capacity = mem.Bytes.new(META_BYTES) },
        .{ .id = POOLS, .capacity = mem.Bytes.new(POOL_BYTES) },
        .{ .id = WORK, .capacity = mem.Bytes.new(WORK_BYTES) },
        .{ .id = CLEANUP, .capacity = mem.Bytes.new(CLEANUP_BYTES) },
    },
});

var static_backing: mem.StaticBacking(PARTITION_COUNT, memory_plan) = .{};

pub const Calls = struct {
    const select = fx.dsl.env.field(R, "resource");
    const storageError = fx.dsl.err.deinitTo(E, .persistence, Store.Failure);
    const projectionError = fx.dsl.err.deinitTo(E, .projection, Projection.Error);

    fn event(value: *const i64, _: *const R) fx.Effect(i64, void, R) {
        return fx.Effect(i64, void, R).succeed(value.*);
    }

    fn fold(state: *i64, value: *const i64) void {
        state.* += value.*;
    }

    pub fn acquire(_: ?*anyopaque, env: *const R, selected_token: A.Token) Resource.AcquireEffect {
        return fx.dsl.outcomeCaptured(E, env, selected_token.generation, struct {
            fn create(generation: *const u64, current: *const R) fx.Exit(LiveLease, E) {
                const lease = current.lives.tryCheckout() catch {
                    return .{ .fail = .unavailable };
                };
                lease.valuePtr().* = .{ .generation = generation.* };
                current.acquired.* += 1;
                return .{ .success = lease };
            }
        }.create);
    }

    pub fn release(_: ?*anyopaque, env: *const R, live: LiveLease, _: fx.PrimaryOutcome(E)) fx.Effect(void, E, R) {
        return fx.dsl.outcomeCaptured(E, env, live, struct {
            fn destroy(stored: *const LiveLease, current: *const R) fx.Exit(void, E) {
                var owned = stored.*;
                owned.release();
                current.released.* += 1;
                return .{ .success = {} };
            }
        }.destroy);
    }

    fn token(input: *const Input, _: *const R) A.Token {
        return .{
            .address = .{ .group = "accounts", .entity_key = input.id },
            .owner_id = "projection-worker",
            .generation = input.generation,
        };
    }

    fn enter(data: ?*anyopaque, selected: A.Token, _: fx.WallInstant) A.Fence.Enter {
        const env: *const R = @ptrCast(@alignCast(data.?));
        if (selected.generation != env.generation) return .stale;
        return .{
            .held = .{
                .userdata = null,
                .until = .never,
                .release_fn = struct {
                    fn close(_: ?*anyopaque) void {}
                }.close,
            },
        };
    }

    fn fence(_: *const Input, env: *const R) A.Fence {
        return .{ .userdata = @constCast(env), .enter = enter };
    }

    fn now(_: *const R) fx.WallInstant {
        return .{ .unix_nanoseconds = 0 };
    }

    fn activationError(problem: A.Error) E {
        return switch (problem) {
            .stale => .stale,
            .invalid_token => .invalid,
            .unavailable => .unavailable,
        };
    }

    fn load(work: *const Work, env: *const R) fx.Effect(Loaded, E, R) {
        var reading = env.checkpoints.vtable.read(env.checkpoints.userdata, env, work.request.id);
        var mapped = reading.mapErrorOwned(env, storageError);
        return mapped.flatMapOwned(env, Loaded, struct {
            fn decode(checkpoint: ?fx.ProjectionCheckpoint, _: *const R) fx.Effect(Loaded, E, R) {
                var owned = checkpoint;
                defer if (owned) |*value| value.deinit();
                if (owned) |value| {
                    if (value.state_schema_version != 1) return fx.Effect(Loaded, E, R).fail(.invalid);
                    const amount = std.fmt.parseInt(i64, value.encoded_state.items, 10) catch {
                        return fx.Effect(Loaded, E, R).fail(.invalid);
                    };
                    return fx.Effect(Loaded, E, R).succeed(.{
                        .state = amount,
                        .cursor = value.cursor,
                        .revision = .{ .present = value.cursor },
                    });
                }
                return fx.Effect(Loaded, E, R).succeed(.{
                    .state = 0,
                    .cursor = .before_first,
                    .revision = .absent,
                });
            }
        }.decode);
    }

    fn replay(work: *const Work, loaded: *const Loaded, env: *const R) fx.Effect(fx.EventProjection.Replayed(i64), E, R) {
        var described = Projection.replayPage(env, &loaded.state, loaded.cursor, work.request.history);
        return described.mapErrorOwned(env, projectionError);
    }

    fn encode(replayed: *const fx.EventProjection.Replayed(i64), _: *const R) fx.Effect(fx.OwnedSlice(u8), E, R) {
        return fx.Effect(fx.OwnedSlice(u8), E, R).fromBorrowed(
            fx.EventProjection.Replayed(i64),
            replayed,
            struct {
                fn bytes(value: *const fx.EventProjection.Replayed(i64), current: *const R) fx.Exit(fx.OwnedSlice(u8), E) {
                    const alloc = current.memory.allocator(current.work_region) catch {
                        return .{ .die = fx.Defect.out_of_memory("missing work region allocator") };
                    };
                    const encoded = std.fmt.allocPrint(alloc, "{d}", .{value.state}) catch {
                        return .{ .die = fx.Defect.out_of_memory("projection encode allocation failed") };
                    };
                    return .{ .success = .{ .items = encoded, .allocator = alloc } };
                }
            }.bytes,
        );
    }

    fn publish(
        work: *const Work,
        loaded: *const Loaded,
        replayed: *const fx.EventProjection.Replayed(i64),
        encoded: *const fx.OwnedSlice(u8),
        env: *const R,
    ) Number {
        if (work.resource.value.valueConstPtr().generation != env.generation) return Number.fail(.stale);
        if (replayed.cursor.sequence == loaded.cursor.sequence) return Number.succeed(replayed.state);
        var committing = env.checkpoints.vtable.compare_and_publish(
            env.checkpoints.userdata,
            env,
            work.request.id,
            loaded.revision,
            replayed.cursor,
            1,
            encoded.items,
        );
        var mapped = committing.mapErrorOwned(env, storageError);
        return mapped.flatMapCapturedOwned(env, i64, replayed.state, struct {
            fn committed(value: *const i64, result: fx.ProjectionCheckpointCommit, _: *const R) Number {
                return switch (result) {
                    .committed => Number.succeed(value.*),
                    .conflict => Number.fail(.conflict),
                    .possibly_committed => Number.fail(.persistence),
                };
            }
        }.committed);
    }

    fn rpcError(problem: anytype) E {
        var owned = problem;
        defer owned.deinit();
        return .rpc;
    }

    fn session(total: *const i64, env: *const R) Number {
        if (env.rpc == null) return Number.succeed(total.*);
        const alloc = env.memory.allocator(env.work_region) catch {
            return Number.die(fx.Defect.out_of_memory("missing work region allocator"));
        };
        const description = rpc.describe(env.rpc.?, false);
        var projected = fx.Effect(u32, @TypeOf(description).Error, R).fromOwned(env, description, struct {
            fn invoke(desc: *const @TypeOf(description), current: *const R) fx.Exit(u32, @TypeOf(description).Error) {
                return fx.run(current.rpc.?, desc.borrow());
            }
        }.invoke);
        _ = alloc;
        var mapped = projected.mapErrorOwned(env, rpcError);
        return mapped.flatMapCapturedOwned(env, i64, total.*, struct {
            fn done(value: *const i64, _: u32, _: *const R) Number {
                return Number.succeed(value.*);
            }
        }.done);
    }

    fn use(work: *const Work, _: A.Token, env: *const R) Number {
        return fx.dsl.outcomeCaptured(E, env, work.*, struct {
            fn run(w: *const Work, current: *const R) fx.Exit(i64, E) {
                var loaded_eff = load(w, current);
                const loaded_exit = fx.run(current, loaded_eff);
                loaded_eff.deinit();
                const loaded = switch (loaded_exit) {
                    .success => |l| l,
                    .fail => |e| return .{ .fail = e },
                    .die => |d| return .{ .die = d },
                    .interrupted => return .interrupted,
                    .finalization_failed => |f| return .{ .finalization_failed = f },
                };

                var replayed_eff = replay(w, &loaded, current);
                const replayed_exit = fx.run(current, replayed_eff);
                replayed_eff.deinit();
                const replayed = switch (replayed_exit) {
                    .success => |r| r,
                    .fail => |e| return .{ .fail = e },
                    .die => |d| return .{ .die = d },
                    .interrupted => return .interrupted,
                    .finalization_failed => |f| return .{ .finalization_failed = f },
                };

                var encoded_eff = encode(&replayed, current);
                var encoded_exit = fx.run(current, encoded_eff);
                encoded_eff.deinit();
                defer encoded_exit.deinit();
                const encoded = switch (encoded_exit) {
                    .success => |*enc| enc,
                    .fail => |e| return .{ .fail = e },
                    .die => |d| return .{ .die = d },
                    .interrupted => return .interrupted,
                    .finalization_failed => |f| return .{ .finalization_failed = f },
                };

                var published_eff = publish(w, &loaded, &replayed, encoded, current);
                const published_exit = fx.run(current, published_eff);
                published_eff.deinit();
                const published = switch (published_exit) {
                    .success => |p| p,
                    .fail => |e| return .{ .fail = e },
                    .die => |d| return .{ .die = d },
                    .interrupted => return .interrupted,
                    .finalization_failed => |f| return .{ .finalization_failed = f },
                };

                var session_eff = session(&published, current);
                defer session_eff.deinit();
                return fx.run(current, session_eff);
            }
        }.run);
    }

    fn acquired(
        request: *const *const Input,
        resource: fx.ResourceValue(LiveLease),
        _: *const R,
    ) @TypeOf(A.use(Work{ .request = request.*, .resource = resource }, use)) {
        return A.use(Work{ .request = request.*, .resource = resource }, use);
    }

    fn start(input: *const Input, env: *const R) Number {
        return A.run(
            env,
            input.*,
            A.bindCaptured(A.acquire(select), input, acquired),
            .{ .token = token, .fence = fence, .now = now, .map_error = activationError },
        );
    }
};

pub fn project(env: *const R, input: Input) Number {
    return fx.dsl.owned(env, input, Calls.start);
}

pub fn history(allocator: std.mem.Allocator, sequence: u64, amount: []const u8) !fx.EventReadPage {
    const entries = try allocator.alloc(fx.EventEntry, 1);
    errdefer allocator.free(entries);
    const tag = try allocator.dupe(u8, "credit");
    errdefer allocator.free(tag);
    const id = try allocator.dupe(u8, "credit-identity");
    errdefer allocator.free(id);
    entries[0] = .{
        .tag = .{ .items = tag, .allocator = allocator },
        .event_id = .{ .items = id, .allocator = allocator },
        .encoded = .{ .items = try allocator.dupe(u8, amount), .allocator = allocator },
        .schema_version = 1,
        .cursor = .{ .sequence = sequence },
    };
    return .{
        .entries = .{ .items = entries, .allocator = allocator },
        .next = .{ .sequence = sequence },
        .more = false,
    };
}

fn check() !void {
    var preparing = try mem.PreparingMemory.prepareBorrowed(PARTITION_COUNT, memory_plan, static_backing.slice());
    var preparing_io = try PrepIo.prepare(&preparing, .{});

    const lives = try preparing.slots(Live, POOLS, CAPACITY, {}, struct {
        fn init(_: void, _: usize) mem.MemoryError!Live {
            return .{ .generation = 0 };
        }
    }.init);
    const work_frames = try preparing.workFrames(WORK, 16, @max(@sizeOf(WorkFrame), 2048), @max(@alignOf(WorkFrame), 16));
    const cleanup_frames = try preparing.cleanupFrames(CLEANUP, 16, @max(@sizeOf(WorkFrame), 2048), @max(@alignOf(WorkFrame), 16));
    const run_frames: mem.RunFrames = .{ .work = work_frames, .cleanup = cleanup_frames };

    var io_topology = preparing_io.seal();
    defer io_topology.deinit();
    var memory = preparing.seal();
    defer memory.release();

    const baseline_work = (try memory.usage(WORK)).active_allocations;
    const baseline_cleanup = (try memory.usage(CLEANUP)).active_allocations;
    const work_alloc = try memory.allocator(WORK);

    {
        var acquired: usize = 0;
        var released: usize = 0;
        var env: R = .{
            .memory = memory,
            .io = io_topology,
            .work_region = WORK,
            .cleanup_region = CLEANUP,
            .frames = run_frames,
            .lives = lives,
            .acquired = &acquired,
            .released = &released,
        };
        const resource = Resource.fromProvider(null, &.{ .acquire = Calls.acquire, .release = Calls.release });
        env.resource = &resource;

        var checkpoint_mem = fx.MemoryProjectionCheckpoint(R).init(work_alloc, io_topology.controlIo());
        defer checkpoint_mem.deinit();
        const store = checkpoint_mem.capability();
        env.checkpoints = &store;

        var encoded_id = fx.PrimaryKey.encodeDirect(work_alloc, "account", &.{.{ .text = "one" }});
        defer encoded_id.deinit();
        if (encoded_id != .success) return error.OutOfMemory;
        const account_id = encoded_id.success.items;

        var first = try history(work_alloc, 1, "7");
        defer first.deinit();
        var description = project(&env, .{ .id = account_id, .generation = 1, .history = &first });
        var result = fx.runFramed(&env, description, run_frames, null);
        description.deinit();
        defer result.deinit();
        try std.testing.expect(result == .success);
        try std.testing.expectEqual(@as(i64, 7), result.success);

        var malformed = try history(work_alloc, 2, "invalid-json");
        defer malformed.deinit();
        var broken = project(&env, .{ .id = account_id, .generation = 1, .history = &malformed });
        var failed = fx.runFramed(&env, broken, run_frames, null);
        broken.deinit();
        defer failed.deinit();
        try std.testing.expect(failed == .fail and failed.fail == .projection);

        var unchanged_read = store.vtable.read(store.userdata, &env, account_id);
        defer unchanged_read.deinit();
        var unchanged = fx.runFramed(&env, unchanged_read, run_frames, null);
        defer unchanged.deinit();
        try std.testing.expect(unchanged == .success and unchanged.success != null);
        try std.testing.expectEqual(@as(u64, 1), unchanged.success.?.cursor.sequence);
        try std.testing.expectEqualStrings("7", unchanged.success.?.encoded_state.items);

        env.generation = 2;
        var second = try history(work_alloc, 2, "5");
        defer second.deinit();
        var stale = project(&env, .{ .id = account_id, .generation = 1, .history = &second });
        var rejected = fx.runFramed(&env, stale, run_frames, null);
        stale.deinit();
        defer rejected.deinit();
        try std.testing.expect(rejected == .fail and rejected.fail == .stale);

        var fresh = project(&env, .{ .id = account_id, .generation = 2, .history = &second });
        var updated = fx.runFramed(&env, fresh, run_frames, null);
        fresh.deinit();
        defer updated.deinit();
        try std.testing.expect(updated == .success);
        try std.testing.expectEqual(@as(i64, 12), updated.success);
        try std.testing.expectEqual(@as(usize, 3), acquired);
        try std.testing.expectEqual(acquired, released);
        try std.testing.expectEqual(@as(usize, 0), lives.usage().active);

        var reading = store.vtable.read(store.userdata, &env, account_id);
        defer reading.deinit();
        var checkpoint = fx.runFramed(&env, reading, run_frames, null);
        defer checkpoint.deinit();
        try std.testing.expect(checkpoint == .success and checkpoint.success != null);
        try std.testing.expectEqual(@as(u64, 2), checkpoint.success.?.cursor.sequence);
        try std.testing.expectEqualStrings("12", checkpoint.success.?.encoded_state.items);
    }

    try std.testing.expectEqual(baseline_work, (try memory.usage(WORK)).active_allocations);
    try std.testing.expectEqual(baseline_cleanup, (try memory.usage(CLEANUP)).active_allocations);
}

pub fn main() !void {
    try check();
}

test "EX-08 activation reacquisition typed event replay and atomic state cursor persistence inside StaticBacking" {
    try check();
}
