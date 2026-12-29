//! Separate-package coverage: every dependency below comes from the public module.
const std = @import("std");
const fx = @import("effect");

pub const control_id: fx.io.IoDomainId = fx.io.IoDomainId.named("control");
pub const meta_region: fx.memory.RegionId = fx.memory.RegionId.named("meta");
pub const work_region: fx.memory.RegionId = fx.memory.RegionId.named("work");
pub const cleanup_region: fx.memory.RegionId = fx.memory.RegionId.named("cleanup");

pub const io_plan = fx.io.comptimeIoPlan(1, .{
    .domains = .{
        .{
            .id = control_id,
            .kind = .custom,
            .capabilities = .{ .control = true },
            .region = work_region,
            .maximum_owned = 16,
        },
    },
    .control = control_id,
});

pub const ConsumerIo = fx.io.IoTopology(1, io_plan);

pub fn workAlloc(env: anytype) std.mem.Allocator {
    return env.memory.allocator(env.work_region) catch @panic("consumer work region unavailable");
}

pub fn cleanupAlloc(env: anytype) std.mem.Allocator {
    return env.memory.allocator(env.cleanup_region) catch @panic("consumer cleanup region unavailable");
}

const Counts = struct { live: usize = 0, opened: usize = 0, closed: usize = 0, environments: usize = 0, releases: usize = 0, services: usize = 0, answer: i64 = 0 };
const Root = struct {
    memory: fx.memory.Memory,
    work_region: fx.memory.RegionId,
    cleanup_region: fx.memory.RegionId,
    io: ConsumerIo,
    counts: *Counts,
};
const Service = struct {
    pub const effect_owned_payload = true;
    counts: *Counts,
    pub fn deinit(self: *@This()) void {
        std.debug.assert(self.counts.environments == 1 and self.counts.closed == self.counts.opened);
        self.counts.services += 1;
    }
};
const Env = struct {
    pub const effect_owned_payload = true;
    memory: fx.memory.Memory,
    work_region: fx.memory.RegionId,
    cleanup_region: fx.memory.RegionId,
    io: ConsumerIo,
    service: *const Service,
    pub fn deinit(self: *@This()) void {
        std.debug.assert(self.service.counts.closed == self.service.counts.opened);
        std.debug.assert(self.service.counts.services == 0);
        self.service.counts.environments += 1;
    }
};
const Owner = struct {
    pub const effect_owned_payload = true;
    live: *usize,
    pub fn deinit(self: *@This()) void {
        self.live.* -= 1;
    }
};
const operation = fx.dsl.rpcStreamDefinition(.{ .name = "consumer.dsl.stream", .version = 1, .request = fx.JsonCodec.signed_integer, .chunk = fx.JsonCodec.signed_integer, .terminal = fx.JsonCodec.null_value, .failure = fx.JsonCodec.signed_integer });
const Event = @TypeOf(operation).Event;
const Stream = fx.Stream(Event, i64, Env);
const Iterator = struct { events: [2]Event, emitted: bool = false };
const Native = struct {
    fn create(env: *const Env) fx.Exit(*Iterator, i64) {
        std.debug.assert(env.service.counts.live == 1);
        const iterator = workAlloc(env).create(Iterator) catch return .{ .die = fx.Defect.out_of_memory("Iterator allocation failed") };
        iterator.* = .{ .events = .{ .{ .chunk = env.service.counts.answer }, .{ .terminal = {} } } };
        env.service.counts.opened += 1;
        return .{ .success = iterator };
    }
    fn pull(iterator: *Iterator) fx.Effect(fx.Chunk(Event), i64, Env) {
        return fx.Effect(fx.Chunk(Event), i64, Env).fromBorrowed(Iterator, iterator, struct {
            fn read(current: *const Iterator, _: *const Env) fx.Exit(fx.Chunk(Event), i64) {
                if (current.emitted) return .{ .success = .end };
                @constCast(current).emitted = true;
                return .{ .success = .{ .borrowed = &current.events } };
            }
        }.read);
    }
    fn close(iterator: *Iterator) fx.Effect(void, i64, Env) {
        return fx.Effect(void, i64, Env).fromBorrowed(Iterator, iterator, struct {
            fn release(current: *const Iterator, env: *const Env) fx.Exit(void, i64) {
                std.debug.assert(env.service.counts.live == 1 and env.service.counts.environments == 0);
                env.service.counts.closed += 1;
                workAlloc(env).destroy(@constCast(current));
                return .{ .success = {} };
            }
        }.release);
    }
    fn stream(_: *const i64, _: *const Env) Stream {
        return Stream.fromManagedPull(fx.Effect(*Iterator, i64, Env).fromOutcome(create), pull, close);
    }
    fn captured(configuration: anytype, context: *const fx.RpcContext, request: *const i64, env: *const Env) Stream {
        std.debug.assert(context.correlation == 43 and configuration.owner.live.* == 1);
        env.service.counts.answer = request.* + configuration.offset;
        return stream(request, env);
    }
};
fn Wire(comptime T: type) type {
    return struct {
        fn decode(input: *const fx.OwnedSlice(u8)) fx.Effect(T, fx.SchemaIssue.Issue, Env) {
            return fx.Effect(T, fx.SchemaIssue.Issue, Env).fromBorrowed(fx.OwnedSlice(u8), input, struct {
                fn parse(supplied: *const fx.OwnedSlice(u8), env: *const Env) fx.Exit(T, fx.SchemaIssue.Issue) {
                    if (T == void) return .{ .success = {} };
                    const parsed = std.fmt.parseInt(T, supplied.items, 10) catch return .{ .fail = fx.SchemaIssue.Issue.init(env, .decode, .invalid_value) };
                    return .{ .success = parsed };
                }
            }.parse);
        }
        fn encode(input: *const T) fx.Effect(fx.OwnedSlice(u8), fx.SchemaIssue.Issue, Env) {
            return fx.Effect(fx.OwnedSlice(u8), fx.SchemaIssue.Issue, Env).fromBorrowed(T, input, struct {
                fn write(supplied: *const T, env: *const Env) fx.Exit(fx.OwnedSlice(u8), fx.SchemaIssue.Issue) {
                    const alloc = workAlloc(env);
                    const output = (if (T == void) alloc.dupe(u8, "null") else std.fmt.allocPrint(alloc, "{d}", .{supplied.*})) catch return .{ .die = fx.Defect.out_of_memory("RPC wire encode failed") };
                    return .{ .success = .{ .items = output, .allocator = alloc } };
                }
            }.write);
        }
        const codec = fx.RpcWireCodec(T, Env).init(decode, encode);
    };
}
const Server = fx.RpcStreamServer(operation.handledBy(Env, Native.stream), Wire(i64).codec, Wire(i64).codec, Wire(void).codec, Wire(i64).codec, u8, struct {
    fn session(_: *const Env) *const fx.RpcSession(Env, u8) {
        unreachable;
    }
}.session, struct {
    fn policy(_: *const Env) fx.RpcSessionPolicy {
        unreachable;
    }
}.policy);
const Body = fx.Effect(i64, Server.Failure, Env);
const Registry = struct {
    fn use(registry: anytype, inputs: anytype, env: *const Env) Body {
        var opening = registry.openWith(inputs.scope, operation, inputs.context, inputs.request);
        var mapped = opening.mapErrorOwned(env, struct {
            fn domain(value: i64) Server.Failure {
                return .{ .domain = value };
            }
        }.domain);
        return mapped.flatMapCapturedOwned(env, i64, {}, struct {
            fn read(_: *const void, reader: Server.Reader, current: *const Env) Body {
                return Body.fromOwned(current, reader, struct {
                    fn step(cap: *const Server.Reader, env_inner: *const Env) fx.Exit(i64, Server.Failure) {
                        var pull = cap.pull();
                        var aligned = pull.mapErrorOwned(env_inner, struct {
                            fn domain(value: i64) Server.Failure {
                                return .{ .domain = value };
                            }
                        }.domain);
                        var mapped_answer = aligned.mapOwned(env_inner, struct {
                            fn answer(chunk: fx.Chunk(Event)) i64 {
                                var owned_chunk = chunk;
                                defer owned_chunk.deinit();
                                return owned_chunk.slice()[0].chunk;
                            }
                        }.answer);
                        defer mapped_answer.deinit();
                        return fx.run(env_inner, mapped_answer);
                    }
                }.step);
            }
        }.read);
    }
};
const Managed = struct {
    fn acquire(_: anytype, _: *const Root) fx.Effect(Service, u8, Root) {
        return fx.Effect(Service, u8, Root).fromOutcome(struct {
            fn create(env: *const Root) fx.Exit(Service, u8) {
                return .{ .success = .{ .counts = env.counts } };
            }
        }.create);
    }
    fn project(_: anytype, service: *const Service, env: *const Root) Env {
        return .{
            .memory = env.memory,
            .work_region = env.work_region,
            .cleanup_region = env.cleanup_region,
            .io = env.io,
            .service = service,
        };
    }
    fn use(configuration: anytype, scope: *fx.Scope(i64, control_id), env: *const Env) Body {
        env.service.counts.live += 1;
        var context = fx.RpcContext.empty;
        context.correlation = 43;
        return fx.dsl.withRpcRegistry(env, .{ .definition = fx.dsl.declareMetadata(.{ .use = Registry.use }), .inputs = .{ .bindings = .{.{ .definition = fx.dsl.declareMetadata(.{ .operation = operation, .handler = Native.captured }), .inputs = .{ .owner = Owner{ .live = &env.service.counts.live }, .offset = configuration.offset } }}, .request = @as(i64, 17), .context = context, .scope = scope } });
    }
    fn release(_: anytype, service: *const Service, _: anytype, _: *const Root) fx.Effect(void, u8, Root) {
        std.debug.assert(service.counts.closed == 1 and service.counts.environments == 1);
        service.counts.releases += 1;
        return fx.Effect(void, u8, Root).succeed({});
    }
};

pub fn exercise(memory: fx.memory.Memory, io_topo: ConsumerIo) void {
    exerciseCodecs(memory);
    exerciseWriter(memory);
    exercisePrograms(memory, io_topo);
    var counts: Counts = .{};
    const env: Root = .{
        .memory = memory,
        .work_region = work_region,
        .cleanup_region = cleanup_region,
        .io = io_topo,
        .counts = &counts,
    };
    var program = fx.dsl.withRpcSession(&env, .{ .definition = fx.dsl.declareMetadata(.{ .server = Server, .acquire = Managed.acquire, .project = Managed.project, .use = Managed.use, .release = Managed.release }), .inputs = .{ .offset = @as(i64, @intCast(counts.opened + 25)) } });
    comptime if (@TypeOf(program) != fx.Effect(i64, fx.RpcMiddlewareFailure(Server.Failure, u8), Root)) @compileError("public managed session must remain the exact existing Effect");
    std.debug.assert(counts.opened == 0);
    var result = fx.run(&env, program);
    program.deinit();
    defer result.deinit();
    std.debug.assert(result == .success and result.success == 42);
    std.debug.assert(counts.live == 0 and counts.closed == 1 and counts.environments == 1 and counts.releases == 1 and counts.services == 1);
}

fn exerciseCodecs(memory: fx.memory.Memory) void {
    const CodecEnv = struct {
        memory: fx.memory.Memory,
        work_region: fx.memory.RegionId,
        cleanup_region: fx.memory.RegionId,
    };
    const E = enum { invalid };
    const Functions = struct {
        fn decode(configuration: anytype, input: anytype) fx.Result(u16, E) {
            return .{ .ok = @as(u16, input.*) + configuration.offset };
        }
        fn encode(configuration: anytype, input: anytype, _: *const CodecEnv) fx.Effect(u8, E, CodecEnv) {
            return fx.Effect(u8, E, CodecEnv).succeed(@intCast(input.* - configuration.offset));
        }
    };
    var live: usize = 1;
    const env: CodecEnv = .{
        .memory = memory,
        .work_region = work_region,
        .cleanup_region = cleanup_region,
    };
    var description = fx.dsl.makeCodec(&env, .{ .definition = fx.dsl.declareMetadata(.{ .kind = fx.dsl.CodecKind.pure_decode, .decode = Functions.decode, .encode = Functions.encode }), .inputs = .{ .owner = Owner{ .live = &live }, .offset = @as(u16, @intCast(live + 2)) } });
    var made = fx.run(&env, description);
    std.debug.assert(made == .success);
    const Codec = @TypeOf(made).Success;
    comptime if (!Codec.pure_decoding or Codec.pure_encoding or Codec.DecodingEnvironment != void or Codec.EncodingEnvironment != CodecEnv) @compileError("public mixed codec must retain explicit directional purity and services");
    var input = made.success.representation(39);
    var decoded = made.success.decodeDirect(&input);
    std.debug.assert(decoded == .ok and decoded.ok.value == 42);
    var pure_program = made.success.decode(&input);
    const unit: void = {};
    var lifted = fx.run(&unit, pure_program);
    pure_program.deinit();
    std.debug.assert(lifted == .success and lifted.success.value == 42);
    var program = made.success.encode(&decoded.ok);
    comptime if (@TypeOf(program) != fx.Effect(Codec.Representation, Codec.Error, CodecEnv)) @compileError("public captured codec must return the exact existing Effect");
    var encoded = fx.run(&env, program);
    program.deinit();
    decoded.deinit();
    lifted.deinit();
    input.deinit();
    made.deinit();
    description.deinit();
    std.debug.assert(encoded == .success and encoded.success.value == 39 and live == 1);
    encoded.deinit();
    std.debug.assert(live == 0);
}

fn exerciseWriter(memory: fx.memory.Memory) void {
    const WriterEnv = struct {
        memory: fx.memory.Memory,
        work_region: fx.memory.RegionId,
        cleanup_region: fx.memory.RegionId,
    };
    const Functions = struct {
        fn decode(_: anytype, input: *const std.json.Value) fx.Result(i64, fx.SchemaIssue.Issue) {
            return fx.JsonCodec.signed_integer.decodeDirect(input);
        }
        fn encode(_: anytype, input: *const i64) fx.Result(std.json.Value, fx.SchemaIssue.Issue) {
            return fx.JsonCodec.signed_integer.encodeDirect(input);
        }
        fn write(configuration: anytype, input: *const i64, output: *fx.JsonWriter.Writer) fx.Exit(void, fx.SchemaIssue.Issue) {
            const adjusted = input.* + configuration.offset;
            return fx.JsonCodec.signed_integer.writeJson(&adjusted, output);
        }
        fn limits(_: *const WriterEnv) fx.JsonWriter.Limits {
            return .{ .max_output_bytes = 64, .max_json_depth = 4, .max_value_bytes = 32, .max_integer_digits = 16 };
        }
    };
    var live: usize = 1;
    const env: WriterEnv = .{
        .memory = memory,
        .work_region = work_region,
        .cleanup_region = cleanup_region,
    };
    var description = fx.dsl.makeCodec(&env, .{ .definition = fx.dsl.declareMetadata(.{ .kind = fx.dsl.CodecKind.pure, .decode = Functions.decode, .encode = Functions.encode, .writer = Functions.write }), .inputs = .{ .owner = Owner{ .live = &live }, .offset = @as(i64, @intCast(live + 2)) } });
    var made = fx.run(&env, description);
    std.debug.assert(made == .success);
    const Codec = @TypeOf(made).Success;
    comptime if (!Codec.has_explicit_writer) @compileError("public captured writer requires explicit validated evidence");
    var input = made.success.value(39);
    var validated = made.success.validateDirect(&input);
    std.debug.assert(validated == .ok);
    validated.deinit();
    var program = made.success.writeWith(&input, Functions.limits);
    comptime if (@TypeOf(program) != fx.Effect(fx.OwnedSlice(u8), Codec.Error, WriterEnv)) @compileError("public captured writer must remain the exact Effect with inferred caller environment");
    var output = fx.run(&env, program);
    program.deinit();
    input.deinit();
    made.deinit();
    description.deinit();
    std.debug.assert(live == 0);
    std.debug.assert(output == .success and std.mem.eql(u8, output.success.items, "42"));
    output.deinit();
}

fn exercisePrograms(memory: fx.memory.Memory, io_topo: ConsumerIo) void {
    const R = struct {
        memory: fx.memory.Memory,
        work_region: fx.memory.RegionId,
        cleanup_region: fx.memory.RegionId,
        io: ConsumerIo,
        live: *usize,
        cancellation: *fx.Cancellation,
    };
    const E = enum { invalid };
    const Token = struct {
        pub const effect_owned_payload = true;
        live: *usize,
        pub fn deinit(self: *@This()) void {
            self.live.* -= 1;
        }
    };
    const State = struct { token: Token, number: u32 };
    const Functions = struct {
        fn acquire(ctx: anytype) fx.Effect(State, E, R) {
            return fx.Effect(State, E, R).fromBorrowed(R, ctx.env, struct {
                fn create(env: *const R, _: *const R) fx.Exit(State, E) {
                    env.live.* += 1;
                    return .{ .success = .{ .token = .{ .live = env.live }, .number = 41 } };
                }
            }.create);
        }
        fn project(ctx: anytype) u32 {
            return ctx.owned.number;
        }
        fn immediate(ctx: anytype) fx.Effect(u32, E, R) {
            ctx.env.cancellation.request();
            return fx.Effect(u32, E, R).succeed(1);
        }
        const projected = fx.dsl.program.compile(void, E, R, .{
            fx.dsl.program.effect("owned", .{ .run = acquire }),
            fx.dsl.program.native("number", .{ .run = project }),
        });
        const interrupted_prog = fx.dsl.program.compile(void, E, R, .{
            fx.dsl.program.effect("first", .{ .run = immediate }),
            fx.dsl.program.native("after", .{ .run = struct {
                fn run(_: anytype) u32 {
                    return 2;
                }
            }.run }),
        });
    };
    var live: usize = 0;
    var normal_cancellation: fx.Cancellation = .{};
    const unit: void = {};
    const env: R = .{
        .memory = memory,
        .work_region = work_region,
        .cleanup_region = cleanup_region,
        .io = io_topo,
        .live = &live,
        .cancellation = &normal_cancellation,
    };
    var projected = Functions.projected.run(&env, &unit);
    std.debug.assert(projected == .success and projected.success == 41 and live == 0);
    projected.deinit();
    var cancellation: fx.Cancellation = .{};
    const cancelled_env: R = .{
        .memory = memory,
        .work_region = work_region,
        .cleanup_region = cleanup_region,
        .io = io_topo,
        .live = &live,
        .cancellation = &cancellation,
    };
    var interrupted = Functions.interrupted_prog.run(&cancelled_env, &unit);
    std.debug.assert(interrupted == .interrupted and live == 0);
    interrupted.deinit();
    std.debug.assert(live == 0);
}
