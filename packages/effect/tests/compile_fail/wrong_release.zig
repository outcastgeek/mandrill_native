const fx = @import("effect");
const Env = struct { memory: fx.memory.Memory, work_region: fx.memory.RegionId = fx.memory.RegionId.named("work"), cleanup_region: fx.memory.RegionId = fx.memory.RegionId.named("cleanup") };
const P = fx.Effect(u16, u32, Env);
fn body(_: u16) P {
    return P.succeed(3);
}
fn invalidRelease(_: u16) fx.Effect(void, u32, Env) {
    return .succeed({});
}
pub fn main() void {
    const program = comptime P.succeed(3).acquireRelease(body, invalidRelease);
    _ = program;
}
