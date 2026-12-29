const std = @import("std");
const fx = @import("effect");
const Env = struct { memory: fx.memory.Memory, work_region: fx.memory.RegionId = fx.memory.RegionId.named("work") };
const P = fx.Effect(u16, u16, Env);

fn wrong(_: u16) fx.Effect(u16, u32, Env) {
    return fx.Effect(u16, u32, Env).succeed(7);
}

pub fn main() void {
    const env: Env = .{ .memory = undefined };
    var source = P.succeed(7);
    _ = source.flatMapOwned(&env, u16, wrong);
}
