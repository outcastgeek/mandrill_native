const fx = @import("effect");
const C = struct { offset: u16 };
const R = struct { memory: fx.memory.Memory, work_region: fx.memory.RegionId = fx.memory.RegionId.named("work"), cleanup_region: fx.memory.RegionId = fx.memory.RegionId.named("cleanup") };
const E = enum { failure };
const Callbacks = struct {
    fn decode(_: *const C, input: anytype, _: *const R) fx.Effect(@TypeOf(input.*), E, R) {
        return fx.Effect(@TypeOf(input.*), E, R).succeed(input.*);
    }
    fn encode(_: *const C, input: anytype, _: *const R) fx.Effect(@TypeOf(input.*), E, R) {
        return fx.Effect(@TypeOf(input.*), E, R).succeed(input.*);
    }
};
pub fn main() void {
    const env: R = .{ .memory = undefined };
    var described = fx.dsl.makeCodec(&env, .{ .definition = fx.dsl.declareMetadata(.{ .kind = fx.dsl.CodecKind.contextual, .decode = Callbacks.decode, .encode = Callbacks.encode, .representation = u16 }), .inputs = C{ .offset = 1 } });
    described.deinit();
}
