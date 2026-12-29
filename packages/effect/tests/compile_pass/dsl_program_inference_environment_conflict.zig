const fx = @import("effect");
const p = fx.dsl.program;
const E = enum { expected };
const R = struct { value: u32 };
fn ok(_: anytype) fx.Effect(u32, E, R) {
    return fx.Effect(u32, E, R).succeed(1);
}
const Prog = p.compile(void, E, R, .{
    p.effect("answer", .{ .run = ok }),
});
pub fn main() void {
    _ = Prog;
}
