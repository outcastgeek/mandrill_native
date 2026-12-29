const fx = @import("effect");
const E = enum { expected };
const R = void;
const r1 = fx.dsl.streams.Range(u32).init(0, 2);
const s1 = fx.dsl.streams.range(u32, E, R, &r1);
fn bad(_: u32) u64 {
    return 1;
}
pub fn main() void {
    _ = fx.dsl.streams.map(&s1, u32, bad);
}
