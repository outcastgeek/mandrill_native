//! EX-04: typed unary and streaming operations under one managed RPC session.
//! Uses `mem.SlotPool(Iterator)`, `mem.BufferPool`, `comptimePlan` + `StaticBacking`,
//! and segmented `IoTopology` with zero OS heap allocations.
const std = @import("std");
const fx = @import("effect");
const mem = fx.memory;

const META: mem.RegionId = mem.RegionId.named("metadata");
const POOLS: mem.RegionId = mem.RegionId.named("pools");
const WORK: mem.RegionId = mem.RegionId.named("work_frames");
const CLEANUP: mem.RegionId = mem.RegionId.named("cleanup_frames");
const OUTPUTS: mem.RegionId = mem.RegionId.named("outputs");

const RPC_DOMAIN: fx.io.IoDomainId = fx.io.IoDomainId.named("rpc");
const CONTROL: fx.io.IoDomainId = fx.io.IoDomainId.named("control");

const PARTITION_COUNT: usize = 5;
const CAPACITY: usize = 4;
const SESSION_BUF_BYTES: usize = 64;

pub const io_plan = fx.io.plan(2, .{
    .control = CONTROL,
    .domains = .{
        .{
            .id = RPC_DOMAIN,
            .kind = .threaded,
            .capabilities = .{ .threaded = true, .cpu_parallel = true, .blocking_safe = true },
            .region = POOLS,
            .maximum_owned = CAPACITY,
        },
        .{
            .id = CONTROL,
            .kind = .threaded,
            .capabilities = .{ .threaded = true, .control = true },
            .region = CLEANUP,
            .maximum_owned = CAPACITY,
        },
    },
});
const PrepIo = fx.io.PreparingIo(2, io_plan);
pub const IoTopo = fx.io.IoTopology(2, io_plan);

pub const Counts = struct {
    acquired: usize = 0,
    projected: usize = 0,
    constructed: usize = 0,
    readers: usize = 0,
    reader_closed: usize = 0,
    environment_closed: usize = 0,
    release_calls: usize = 0,
    service_closed: usize = 0,
};

const operation = fx.dsl.rpcStreamDefinition(.{
    .name = "managed.stream",
    .version = 1,
    .request = fx.JsonCodec.signed_integer,
    .chunk = fx.JsonCodec.signed_integer,
    .terminal = fx.JsonCodec.null_value,
    .failure = fx.JsonCodec.signed_integer,
});
const Event = @TypeOf(operation).Event;

const Service = struct {
    pub const effect_owned_payload = true;
    counts: *Counts,
    value: i64,

    pub fn deinit(self: *@This()) void {
        std.debug.assert(self.counts.environment_closed == self.counts.projected);
        self.counts.service_closed += 1;
    }
};

pub const Iterator = struct {
    service: *const Service,
    events: [2]Event,
    index: usize = 0,
    self_lease: ?IteratorPool.Lease = null,
};
pub const IteratorPool = mem.SlotPool(Iterator);

pub const Root = struct {
    memory: mem.Memory,
    io: IoTopo,
    work_region: mem.RegionId,
    cleanup_region: mem.RegionId,
    frames: mem.RunFrames,
    iterators: IteratorPool,
    buffers: mem.BufferPool,
    counts: *Counts,
    session: ?*const fx.RpcSession(HandlerEnv, u8) = null,
};

const DomainScope = fx.Scope(i64, CONTROL);

const HandlerEnv = struct {
    pub const effect_owned_payload = true;
    memory: mem.Memory,
    io: IoTopo,
    work_region: mem.RegionId,
    cleanup_region: mem.RegionId,
    iterators: IteratorPool,
    counts: *Counts,
    service: *const Service,
    request: *const i64,
    session: ?*const fx.RpcSession(HandlerEnv, u8),
    reader_failure: bool,

    pub fn deinit(self: *@This()) void {
        std.debug.assert(self.counts.readers == self.counts.reader_closed);
        std.debug.assert(self.counts.service_closed == 0);
        self.counts.environment_closed += 1;
    }
};

const Stream = fx.Stream(Event, i64, HandlerEnv);
const Pull = fx.Effect(fx.Chunk(Event), i64, HandlerEnv);

const WorkFrame = struct {
    request: i64,
    count: u32,
};

const META_BYTES = mem.demand.partitionBytes(true, PARTITION_COUNT, &.{});
const POOL_BYTES = mem.demand.partitionBytes(false, PARTITION_COUNT, &.{
    IteratorPool.storageSpec(CAPACITY),
    PrepIo.taskPoolAllocationSpec(RPC_DOMAIN),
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
const OUTPUT_BYTES = mem.demand.partitionBytes(false, PARTITION_COUNT, &.{
    mem.SlotPool(mem.Buffer).storageSpec(CAPACITY),
    mem.AllocationSpec.slice(u8, CAPACITY * SESSION_BUF_BYTES, 1),
});
const TOTAL_BYTES = mem.demand.sumBytes(&.{
    META_BYTES,
    POOL_BYTES,
    WORK_BYTES,
    CLEANUP_BYTES,
    OUTPUT_BYTES,
});

const memory_plan = mem.comptimePlan(PARTITION_COUNT, .{
    .total = mem.Bytes.new(TOTAL_BYTES),
    .policy = .bounded_allocation,
    .metadata_region = META,
    .partitions = .{
        .{ .id = META, .capacity = mem.Bytes.new(META_BYTES) },
        .{ .id = POOLS, .capacity = mem.Bytes.new(POOL_BYTES) },
        .{ .id = WORK, .capacity = mem.Bytes.new(WORK_BYTES) },
        .{ .id = CLEANUP, .capacity = mem.Bytes.new(CLEANUP_BYTES) },
        .{ .id = OUTPUTS, .capacity = mem.Bytes.new(OUTPUT_BYTES) },
    },
});

var static_backing: mem.StaticBacking(PARTITION_COUNT, memory_plan) = .{};

const Streaming = struct {
    fn allocate(env: *const HandlerEnv) fx.Exit(*Iterator, i64) {
        std.debug.assert(env.counts.service_closed == 0);
        const lease = env.iterators.tryCheckout() catch {
            return .{ .die = fx.Defect.out_of_memory("IteratorPool exhausted") };
        };
        const it = lease.valuePtr();
        it.* = .{
            .service = env.service,
            .events = .{
                .{ .chunk = env.service.value + env.request.* },
                .{ .terminal = {} },
            },
            .index = 0,
            .self_lease = lease,
        };
        env.counts.readers += 1;
        return .{ .success = it };
    }

    fn emit(current: *const Iterator, _: *const HandlerEnv) fx.Exit(fx.Chunk(Event), i64) {
        std.debug.assert(current.service.counts.service_closed == 0);
        if (current.index == current.events.len) return .{ .success = .end };
        const mutable = @constCast(current);
        const index = mutable.index;
        mutable.index += 1;
        return .{ .success = .{ .inline_one = current.events[index] } };
    }

    fn next(iterator: *Iterator) Pull {
        return Pull.fromBorrowed(Iterator, iterator, emit);
    }

    fn release(iterator: *Iterator) fx.Effect(void, i64, HandlerEnv) {
        return fx.Effect(void, i64, HandlerEnv).fromBorrowed(Iterator, iterator, struct {
            fn close(current: *const Iterator, env: *const HandlerEnv) fx.Exit(void, i64) {
                std.debug.assert(current.service.counts.service_closed == 0);
                env.counts.reader_closed += 1;
                const mutable = @constCast(current);
                if (mutable.self_lease) |*owned| {
                    owned.release();
                    mutable.self_lease = null;
                }
                return if (env.reader_failure) .{ .fail = 66 } else .{ .success = {} };
            }
        }.close);
    }

    fn construct(_: *const i64, env: *const HandlerEnv) Stream {
        env.counts.constructed += 1;
        return Stream.fromManagedPull(
            fx.Effect(*Iterator, i64, HandlerEnv).fromOutcome(allocate),
            next,
            release,
        );
    }
};

const handler = operation.handledBy(HandlerEnv, Streaming.construct);

fn Wire(comptime T: type) type {
    return struct {
        fn decode(input: *const fx.OwnedSlice(u8)) fx.Effect(T, fx.SchemaIssue.Issue, HandlerEnv) {
            return fx.Effect(T, fx.SchemaIssue.Issue, HandlerEnv).fromBorrowed(fx.OwnedSlice(u8), input, struct {
                fn read(bytes: *const fx.OwnedSlice(u8), _: *const HandlerEnv) fx.Exit(T, fx.SchemaIssue.Issue) {
                    if (comptime T == void) {
                        return if (bytes.items.len == 0)
                            .{ .success = {} }
                        else
                            .{ .fail = fx.SchemaIssue.Issue.pure(.decode, .invalid_value) };
                    }
                    if (bytes.items.len != 8) {
                        return .{ .fail = fx.SchemaIssue.Issue.pure(.decode, .invalid_value) };
                    }
                    return .{ .success = std.mem.readInt(i64, @ptrCast(bytes.items.ptr), .little) };
                }
            }.read);
        }

        fn encode(input: *const T) fx.Effect(fx.OwnedSlice(u8), fx.SchemaIssue.Issue, HandlerEnv) {
            return fx.Effect(fx.OwnedSlice(u8), fx.SchemaIssue.Issue, HandlerEnv).fromBorrowed(T, input, struct {
                fn write(payload: *const T, env: *const HandlerEnv) fx.Exit(fx.OwnedSlice(u8), fx.SchemaIssue.Issue) {
                    const alloc = env.memory.allocator(env.work_region) catch {
                        return .{ .die = fx.Defect.out_of_memory("missing work region allocator") };
                    };
                    const bytes = alloc.alloc(u8, if (T == void) 0 else 8) catch {
                        return .{ .die = fx.Defect.out_of_memory("wire encode allocation failed") };
                    };
                    if (comptime T != void) {
                        std.mem.writeInt(i64, @ptrCast(bytes.ptr), payload.*, .little);
                    }
                    return .{ .success = .{ .items = bytes, .allocator = alloc } };
                }
            }.write);
        }

        const value = fx.RpcWireCodec(T, HandlerEnv).init(decode, encode);
    };
}

const Server = fx.RpcStreamServer(
    handler,
    Wire(i64).value,
    Wire(i64).value,
    Wire(void).value,
    Wire(i64).value,
    u8,
    struct {
        fn select(env: *const HandlerEnv) *const fx.RpcSession(HandlerEnv, u8) {
            return env.session.?;
        }
    }.select,
    struct {
        fn select(_: *const HandlerEnv) fx.RpcSessionPolicy {
            return .{
                .max_inflight = 4,
                .max_pending_frames = 8,
                .frame_limits = .{ .max_frame_bytes = 2048, .max_buffered_bytes = 4096 },
                .envelope_limits = .{
                    .max_envelope_bytes = 2048,
                    .max_operation_bytes = 128,
                    .max_payload_bytes = 1024,
                    .max_metadata_entries = 8,
                    .max_metadata_bytes = 256,
                },
            };
        }
    }.select,
);

const unary = fx.dsl.rpcUnary(.{
    .name = "managed.quote",
    .version = 1,
    .request = fx.JsonCodec.signed_integer,
    .success = fx.JsonCodec.signed_integer,
    .failure = fx.JsonCodec.signed_integer,
    .handler = struct {
        fn quote(input: *const i64, env: *const HandlerEnv) fx.Effect(i64, i64, HandlerEnv) {
            return fx.Effect(i64, i64, HandlerEnv).succeed(env.service.value + input.*);
        }
    }.quote,
});

const Registry = fx.dsl.rpcRegistry(.{ unary, handler });
const Body = fx.Effect(u32, Server.Failure, HandlerEnv);

const ConfigurationOwner = struct {
    pub const effect_owned_payload = true;
    lease: mem.BufferLease,
    live: *usize,

    fn create(buffers: *mem.BufferPool, live: *usize) !@This() {
        var lease = try buffers.checkout();
        errdefer lease.release();
        try lease.append("managed session");
        live.* += 1;
        return .{ .lease = lease, .live = live };
    }

    pub fn deinit(self: *@This()) void {
        self.lease.release();
        self.live.* -= 1;
    }
};

const Callbacks = struct {
    const mapDomain = fx.dsl.err.tag(Server.Failure, .domain);

    fn acquire(_: anytype, _: *const Root) fx.Effect(Service, u8, Root) {
        return fx.Effect(Service, u8, Root).fromOutcome(struct {
            fn create(env: *const Root) fx.Exit(Service, u8) {
                env.counts.acquired += 1;
                return .{ .success = .{ .counts = env.counts, .value = 41 } };
            }
        }.create);
    }

    fn project(configuration: anytype, service: *const Service, env: *const Root) HandlerEnv {
        env.counts.projected += 1;
        return .{
            .memory = env.memory,
            .io = env.io,
            .work_region = env.work_region,
            .cleanup_region = env.cleanup_region,
            .iterators = env.iterators,
            .counts = env.counts,
            .service = service,
            .request = &configuration.request,
            .session = env.session,
            .reader_failure = configuration.reader_failure,
        };
    }

    const Loop = struct { pull: Pull, count: u32, early: bool };

    fn consume(pull: Pull, count: u32, early: bool, env: *const HandlerEnv) Body {
        var pending = pull.borrow();
        var mapped = pending.mapErrorOwned(env, mapDomain);
        return mapped.flatMapCapturedOwned(
            env,
            u32,
            Loop{ .pull = pull.borrow(), .count = count, .early = early },
            struct {
                fn read(stored: *const Loop, chunk: fx.Chunk(Event), current: *const HandlerEnv) Body {
                    var owned = chunk;
                    defer owned.deinit();
                    if (owned.isEnd()) return Body.succeed(stored.count);
                    const next_count = stored.count + @as(u32, @intCast(owned.len()));
                    std.debug.assert(current.counts.constructed == 1);
                    std.debug.assert(current.counts.service_closed == 0);
                    if (stored.early) return Body.succeed(next_count);
                    return consume(stored.pull, next_count, false, current);
                }
            }.read,
        );
    }

    fn streamUse(configuration: anytype, _: *DomainScope, env: *const HandlerEnv) Body {
        const C = @typeInfo(@TypeOf(configuration)).pointer.child;
        return Body.fromOwned(env, configuration, struct {
            fn openAndRun(stored: *const *const C, current: *const HandlerEnv) fx.Exit(u32, Server.Failure) {
                const source = handler.openWith(fx.RpcContext.empty, &stored.*.request, current);
                var opening = source.open();
                var opened = opening.mapErrorOwned(current, mapDomain);
                var body = opened.flatMapCapturedOwned(
                    current,
                    u32,
                    stored.*,
                    struct {
                        fn run(cfg: *const *const C, reader: Server.Reader, env_inner: *const HandlerEnv) Body {
                            const Capture = struct {
                                pub const effect_owned_payload = true;
                                reader: Server.Reader,
                                early: bool,
                                pub fn deinit(self: *@This()) void {
                                    self.reader.deinit();
                                }
                            };
                            return Body.fromOwned(env_inner, Capture{ .reader = reader, .early = cfg.*.early }, struct {
                                fn step(cap: *const Capture, env_step: *const HandlerEnv) fx.Exit(u32, Server.Failure) {
                                    var eff = consume(cap.reader.pull(), 0, cap.early, env_step);
                                    defer eff.deinit();
                                    return fx.run(env_step, eff);
                                }
                            }.step);
                        }
                    }.run,
                );
                defer body.deinit();
                return fx.run(current, body);
            }
        }.openAndRun);
    }

    fn use(configuration: anytype, scope: *DomainScope, env: *const HandlerEnv) Body {
        var invoked = Registry.invoke(unary.operation, &configuration.request);
        var mapped = invoked.mapErrorOwned(env, mapDomain);
        return mapped.flatMapCapturedOwned(
            env,
            u32,
            .{ .configuration = configuration, .scope = scope },
            struct {
                fn quoted(input: anytype, value: i64, current: *const HandlerEnv) Body {
                    if (value != current.service.value + input.configuration.request) {
                        return Body.fromOwnedOutcome(current, .{ .fail = .{ .domain = -1 } });
                    }
                    return streamUse(input.configuration, input.scope, current);
                }
            }.quoted,
        );
    }

    fn release(_: anytype, service: *const Service, _: anytype, env: *const Root) fx.Effect(void, u8, Root) {
        std.debug.assert(service.counts.readers == service.counts.reader_closed);
        std.debug.assert(service.counts.environment_closed == service.counts.projected);
        env.counts.release_calls += 1;
        return fx.Effect(void, u8, Root).succeed({});
    }
};

pub fn describe(env: *const Root, early: bool) fx.Effect(u32, fx.RpcMiddlewareFailure(Server.Failure, u8), Root) {
    return fx.dsl.withRpcSession(env, .{
        .definition = fx.dsl.declareMetadata(.{
            .server = Server,
            .acquire = Callbacks.acquire,
            .project = Callbacks.project,
            .use = Callbacks.use,
            .release = Callbacks.release,
        }),
        .inputs = .{
            .request = @as(i64, @intCast(env.counts.acquired + 1)),
            .early = early,
            .reader_failure = false,
        },
    });
}

fn check(early: bool) !void {
    var preparing = try mem.PreparingMemory.prepareBorrowed(PARTITION_COUNT, memory_plan, static_backing.slice());
    var preparing_io = try PrepIo.prepare(&preparing, .{});

    const iterators = try preparing.slots(Iterator, POOLS, CAPACITY, {}, struct {
        fn init(_: void, _: usize) mem.MemoryError!Iterator {
            return undefined;
        }
    }.init);
    var buffers = try preparing.buffers(OUTPUTS, CAPACITY, SESSION_BUF_BYTES);
    const work_frames = try preparing.workFrames(WORK, 16, @max(@sizeOf(WorkFrame), 2048), @max(@alignOf(WorkFrame), 16));
    const cleanup_frames = try preparing.cleanupFrames(CLEANUP, 16, @max(@sizeOf(WorkFrame), 2048), @max(@alignOf(WorkFrame), 16));
    const run_frames: mem.RunFrames = .{ .work = work_frames, .cleanup = cleanup_frames };

    var io_topology = preparing_io.seal();
    defer io_topology.deinit();
    var memory = preparing.seal();
    defer memory.release();

    const baseline_work = (try memory.usage(WORK)).active_allocations;
    const baseline_cleanup = (try memory.usage(CLEANUP)).active_allocations;

    var live: usize = 0;
    var counts: Counts = .{};
    const env: Root = .{
        .memory = memory,
        .io = io_topology,
        .work_region = WORK,
        .cleanup_region = CLEANUP,
        .frames = run_frames,
        .iterators = iterators,
        .buffers = buffers,
        .counts = &counts,
    };

    var description = fx.dsl.withRpcSession(&env, .{
        .definition = fx.dsl.declareMetadata(.{
            .server = Server,
            .acquire = Callbacks.acquire,
            .project = Callbacks.project,
            .use = Callbacks.use,
            .release = Callbacks.release,
        }),
        .inputs = .{
            .owner = try ConfigurationOwner.create(&buffers, &live),
            .request = @as(i64, @intCast(counts.acquired + 1)),
            .early = early,
            .reader_failure = false,
        },
    });
    var result = fx.runFramed(&env, description, run_frames, null);
    description.deinit();
    defer result.deinit();

    switch (result) {
        .success => |count| try std.testing.expectEqual(@as(u32, if (early) 1 else 2), count),
        .fail => return error.RpcFailure,
        .die => return error.Defect,
        .interrupted => return error.Interrupted,
        .finalization_failed => return error.CleanupFailure,
    }
    try std.testing.expectEqual(@as(usize, 0), live);
    try std.testing.expectEqual(@as(usize, 1), counts.reader_closed);
    try std.testing.expectEqual(counts.projected, counts.environment_closed);
    try std.testing.expectEqual(counts.acquired, counts.service_closed);
    try std.testing.expectEqual(@as(usize, 0), iterators.usage().active);
    try std.testing.expectEqual(@as(usize, 0), buffers.usage().active);
    try std.testing.expectEqual(baseline_work, (try memory.usage(WORK)).active_allocations);
    try std.testing.expectEqual(baseline_cleanup, (try memory.usage(CLEANUP)).active_allocations);
}

pub fn main() !void {
    try check(false);
}

test "EX-04 managed typed unary and streaming session retains service through EOF and early close" {
    try check(false);
    try check(true);
}
