const fx = @import("effect");
const Env = struct { memory: fx.memory.Memory, work_region: fx.memory.RegionId = fx.memory.RegionId.named("work"), cleanup_region: fx.memory.RegionId = fx.memory.RegionId.named("cleanup"), offset: i64 };
const Other = struct { memory: fx.memory.Memory, work_region: fx.memory.RegionId = fx.memory.RegionId.named("work"), cleanup_region: fx.memory.RegionId = fx.memory.RegionId.named("cleanup"), distinct: bool };
const policy = .{ .unknown_fields = .reject, .duplicate_fields = .reject, .issues = .first };
const Request = fx.dsl.schemaRecord(Env, .{ .fields = .{ .value = .{ .codec = fx.JsonCodec.signed_integer, .presence = .required } }, .policy = policy });
const Success = fx.dsl.schemaRecord(Other, .{ .fields = .{ .value = .{ .codec = fx.JsonCodec.signed_integer, .presence = .required } }, .policy = policy });
fn handle(input: anytype, env: anytype) fx.Effect(Success.Decoded, void, @typeInfo(@TypeOf(env)).pointer.child) {
    return fx.Effect(Success.Decoded, void, @typeInfo(@TypeOf(env)).pointer.child).succeed(.{ .value = input.value + env.offset });
}
pub fn main() void {
    const definition = comptime fx.dsl.rpcUnaryDefinition(.{ .name = "ambiguous.codecs", .version = 1, .request = Request, .success = Success, .failure = fx.JsonCodec.null_value });
    _ = fx.dsl.rpcHandled(.{ .definition = definition, .handler = handle, .environment = Env });
}
