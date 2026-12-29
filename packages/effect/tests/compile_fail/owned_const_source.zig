const std = @import("std");
const fx = @import("effect");
const Env = struct { memory: fx.memory.Memory, work_region: fx.memory.RegionId = fx.memory.RegionId.named("work") };
const P = fx.Effect(u16, u16, Env);

fn next(value: u16) P {
    return P.succeed(value);
}

pub fn main() void {
    const env: Env = .{ .memory = undefined };
    const source = P.succeed(7);
    _ = source.flatMapOwned(&env, u16, next);
}
