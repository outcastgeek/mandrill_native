const fx = @import("effect");
const E = enum { expected };
const R = void;
const r1 = fx.dsl.streams.Range(u32).init(0, 2);
const s1 = fx.dsl.streams.range(u32, E, R, &r1);
fn bad(_: u32) u32 {
    return 1;
}
pub fn main() void {
    _ = fx.dsl.streams.filter(&s1, bad);
}
