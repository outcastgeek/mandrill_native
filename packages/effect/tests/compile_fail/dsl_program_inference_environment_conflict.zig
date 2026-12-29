const fx = @import("effect");
const p = fx.dsl.program;
const E = enum { expected };
const R = struct { value: u32 };
const Other = struct { other: bool };
fn wrong(_: anytype) fx.Effect(u32, E, Other) {
    return fx.Effect(u32, E, Other).succeed(1);
}
const Prog = p.compile(void, E, R, .{
    p.effect("answer", .{ .run = wrong }),
});
pub fn main() void {
    _ = Prog;
}
