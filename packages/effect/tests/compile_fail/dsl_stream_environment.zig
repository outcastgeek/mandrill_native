const fx = @import("effect");
const E = enum { expected };
const R = struct { value: u32 };
const Other = struct { other: bool };
const r1 = fx.dsl.streams.Range(u32).init(0, 2);
const s1 = fx.dsl.streams.range(u32, E, R, &r1);
fn bad(v: u32, _: *const Other) u32 {
    return v;
}
pub fn main() void {
    _ = fx.dsl.streams.map(&s1, u32, bad);
}
