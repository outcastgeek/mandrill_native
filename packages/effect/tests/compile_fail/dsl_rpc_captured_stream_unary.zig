const unary = fx.dsl.rpcUnaryDefinition(.{ .name = "unary.fixture", .version = 1, .request = fx.JsonCodec.signed_integer, .success = fx.JsonCodec.signed_integer, .failure = fx.JsonCodec.signed_integer });
fn unaryHandler(_: anytype, _: *const i64, _: *const fixture.Env) fx.Effect(i64, i64, fixture.Env) {
    return fx.Effect(i64, i64, fixture.Env).succeed(1);
}
const fixture = @import("support/dsl_rpc_session.zig");
const fx = fixture.fx;
const Op = @TypeOf(fixture.operation);
const Stream = fx.Stream(Op.Event, i64, fixture.Env);
fn handle(_: anytype, _: *const i64, _: *const fixture.Env) Stream {
    return Stream.fromManagedPull(fx.Effect(void, i64, fixture.Env).succeed({}), struct {
        fn next(_: void) fx.Effect(fx.Chunk(Op.Event), i64, fixture.Env) {
            return fx.Effect(fx.Chunk(Op.Event), i64, fixture.Env).fromOutcome(struct {
                fn done(_: *const fixture.Env) fx.Exit(fx.Chunk(Op.Event), i64) {
                    return .{ .success = .end };
                }
            }.done);
        }
    }.next, struct {
        fn release(_: void) fx.Effect(void, i64, fixture.Env) {
            return fx.Effect(void, i64, fixture.Env).succeed({});
        }
    }.release);
}

fn use(registry: anytype, inputs: anytype, _: *const fixture.Env) @TypeOf(registry.open(inputs.scope, unary, inputs.request)) {
    return registry.open(inputs.scope, unary, inputs.request);
}
pub fn main() void {
    const env = fixture.environment();
    var scope: fx.Scope(i64, fixture.CONTROL) = undefined;
    var described = fx.dsl.withRpcRegistry(&env, .{
        .definition = fx.dsl.declareMetadata(.{ .use = use }),
        .inputs = .{ .bindings = .{.{ .definition = fx.dsl.declareMetadata(.{ .operation = unary, .handler = unaryHandler }), .inputs = .{} }}, .scope = &scope, .request = @as(i64, 1) },
    });
    described.deinit();
}
