const std = @import("std");
const fx = @import("effect");

const Env = struct { memory: fx.memory.Memory, work_region: fx.memory.RegionId = fx.memory.RegionId.named("work"), cleanup_region: fx.memory.RegionId = fx.memory.RegionId.named("cleanup"), io: std.Io };
const Incomplete = fx.RpcProtocolBuilder(void, Env).streaming("stream", 1)
    .request(fx.JsonCodec.signed_integer)
    .chunk(fx.JsonCodec.signed_integer)
    .terminal(fx.JsonCodec.null_value)
    .failure(fx.JsonCodec.null_value);

fn unary(request: *const i64, _: *const Env) fx.Effect(i64, void, Env) {
    return fx.Effect(i64, void, Env).succeed(request.*);
}

pub fn main() void {
    _ = Incomplete.handledBy(unary);
}
