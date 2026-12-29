const fx = @import("effect");

const Env = struct {
    memory: fx.memory.PreparingMemory,
};

pub fn main() void {
    const env: Env = undefined;
    const program = fx.Effect(u32, void, Env).succeed(7);
    _ = fx.run(&env, program);
}
