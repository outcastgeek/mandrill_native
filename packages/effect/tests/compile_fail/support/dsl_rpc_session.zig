pub const fx = @import("effect");
pub const WORK: fx.memory.RegionId = fx.memory.RegionId.named("work");
pub const CLEANUP: fx.memory.RegionId = fx.memory.RegionId.named("cleanup");
pub const CONTROL: fx.io.IoDomainId = fx.io.IoDomainId.named("control");
pub const io_plan = fx.io.comptimeIoPlan(1, .{
    .control = CONTROL,
    .domains = .{.{
        .id = CONTROL,
        .kind = .threaded,
        .capabilities = .{ .threaded = true, .control = true },
        .region = CLEANUP,
        .maximum_owned = 4,
    }},
});
pub const IoTopo = fx.io.IoTopology(1, io_plan);
pub const Env = struct {
    memory: fx.memory.Memory,
    work_region: fx.memory.RegionId = WORK,
    cleanup_region: fx.memory.RegionId = CLEANUP,
    io: IoTopo,
};
pub const operation = fx.dsl.rpcStreamDefinition(.{ .name = "session.fixture", .version = 1, .request = fx.JsonCodec.signed_integer, .chunk = fx.JsonCodec.signed_integer, .terminal = fx.JsonCodec.null_value, .failure = fx.JsonCodec.signed_integer });
const Event = @TypeOf(operation).Event;
fn stream(_: *const i64, _: *const Env) fx.Stream(Event, i64, Env) {
    return fx.Stream(Event, i64, Env).fromManagedPull(fx.Effect(void, i64, Env).succeed({}), struct {
        fn next(_: void) fx.Effect(fx.Chunk(Event), i64, Env) {
            return fx.Effect(fx.Chunk(Event), i64, Env).fromOutcome(struct {
                fn done(_: *const Env) fx.Exit(fx.Chunk(Event), i64) {
                    return .{ .success = .end };
                }
            }.done);
        }
    }.next, struct {
        fn release(_: void) fx.Effect(void, i64, Env) {
            return fx.Effect(void, i64, Env).succeed({});
        }
    }.release);
}
fn Wire(comptime A: type) type {
    return struct {
        fn decode(_: *const fx.OwnedSlice(u8)) fx.Effect(A, fx.SchemaIssue.Issue, Env) {
            return fx.Effect(A, fx.SchemaIssue.Issue, Env).die(fx.Defect.init(.explicit, "fixture"));
        }
        fn encode(_: *const A) fx.Effect(fx.OwnedSlice(u8), fx.SchemaIssue.Issue, Env) {
            return fx.Effect(fx.OwnedSlice(u8), fx.SchemaIssue.Issue, Env).die(fx.Defect.init(.explicit, "fixture"));
        }
        const value = fx.RpcWireCodec(A, Env).init(decode, encode);
    };
}
pub const Server = fx.RpcStreamServer(operation.handledBy(Env, stream), Wire(i64).value, Wire(i64).value, Wire(void).value, Wire(i64).value, u8, struct {
    fn session(_: *const Env) *const fx.RpcSession(Env, u8) {
        unreachable;
    }
}.session, struct {
    fn policy(_: *const Env) fx.RpcSessionPolicy {
        unreachable;
    }
}.policy);
pub fn acquire(_: anytype, _: *const Env) fx.Effect(u32, u8, Env) {
    return fx.Effect(u32, u8, Env).succeed(1);
}
pub fn project(_: anytype, _: *const u32, env: *const Env) Env {
    return env.*;
}
pub fn use(_: anytype, _: *fx.Scope(i64, CONTROL), _: *const Env) fx.Effect(void, Server.Failure, Env) {
    return fx.Effect(void, Server.Failure, Env).succeed({});
}
pub fn environment() Env {
    return .{ .memory = undefined, .io = undefined };
}
