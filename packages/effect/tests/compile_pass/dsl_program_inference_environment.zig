const fx = @import("effect");
const p = fx.dsl.program;
const E = enum { expected };
const R = void;
fn ok(_: anytype) u32 {
    return 1;
}
const Prog = p.compile(void, E, R, .{
    p.native("answer", .{ .run = ok }),
});
pub fn main() void {
    _ = Prog;
}
