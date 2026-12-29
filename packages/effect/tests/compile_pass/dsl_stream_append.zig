const fx = @import("effect");
const E = enum { expected };
const R = void;
const r1 = fx.dsl.streams.Range(u32).init(0, 2);
const s1 = fx.dsl.streams.range(u32, E, R, &r1);
pub fn main() void {
    const Ok = struct {
        fn run(_: *const fx.Stream(u32, E, R)) void {}
    };
    Ok.run(&s1);
}
