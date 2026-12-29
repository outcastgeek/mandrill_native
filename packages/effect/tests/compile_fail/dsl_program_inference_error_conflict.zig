const fx = @import("effect");
const p = fx.dsl.program;
const E = enum { expected };
const Other = enum { other };
const R = void;
fn first(_: anytype) fx.Effect(u32, E, R) {
    return fx.Effect(u32, E, R).succeed(1);
}
fn wrong(_: anytype) fx.Effect(u32, Other, R) {
    return fx.Effect(u32, Other, R).succeed(2);
}
const Prog = p.compile(void, E, R, .{
    p.effect("first", .{ .run = first }),
    p.effect("answer", .{ .run = wrong }),
});
pub fn main() void {
    _ = Prog;
}
