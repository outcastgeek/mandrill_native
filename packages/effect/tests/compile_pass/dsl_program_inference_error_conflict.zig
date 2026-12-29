const fx = @import("effect");
const p = fx.dsl.program;
const E = enum { expected };
const R = void;
fn first(_: anytype) fx.Effect(u32, E, R) {
    return fx.Effect(u32, E, R).succeed(1);
}
fn second(_: anytype) fx.Effect(u32, E, R) {
    return fx.Effect(u32, E, R).succeed(2);
}
const Prog = p.compile(void, E, R, .{
    p.effect("first", .{ .run = first }),
    p.effect("answer", .{ .run = second }),
});
pub fn main() void {
    _ = Prog;
}
