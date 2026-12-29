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
pub fn main() void {
    const env = fixture.environment();
    var described = fx.dsl.makeRpcHandler(&env, .{ .definition = fx.dsl.declareMetadata(.{ .operation = fixture.operation, .handler = handle }), .inputs = .{} });
    described.deinit();
}
