const fx = @import("effect");
const E = enum { expected };
const R = void;
const num = fx.Effect(u32, E, R).succeed(1);
fn pred(_: u32) bool {
    return true;
}
pub fn main() void {
    _ = fx.dsl.streams.filter(&num, pred);
}
