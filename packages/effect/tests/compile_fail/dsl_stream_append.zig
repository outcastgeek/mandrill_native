const fx = @import("effect");
const E = enum { expected };
const R = void;
const r1 = fx.dsl.streams.Range(u32).init(0, 2);
const r2 = fx.dsl.streams.Range(u64).init(0, 2);
const s1 = fx.dsl.streams.range(u32, E, R, &r1);
const s2 = fx.dsl.streams.range(u64, E, R, &r2);
pub fn main() void {
    const Bad = struct {
        fn run(_: *const fx.Stream(u32, E, R)) void {}
    };
    Bad.run(&s2);
    _ = s1;
}
