const fx = @import("effect");
const E = enum { expected };
const R = void;
const r1 = fx.dsl.streams.Range(u32).init(0, 2);
const s1 = fx.dsl.streams.range(u32, E, R, &r1);
fn ok(v: u32) u32 {
    return v + 1;
}
pub fn main() void {
    _ = fx.dsl.streams.map(&s1, u32, ok);
}
