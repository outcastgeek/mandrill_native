const fx = @import("effect");
const Env = struct { dummy: u8 };
const P = fx.Effect(u16, u32, Env);
pub fn main() void {
    const env: Env = .{ .dummy = 1 };
    const program = P.fromOwnedOutcome(&env, .{ .success = 3 });
    _ = program;
}
