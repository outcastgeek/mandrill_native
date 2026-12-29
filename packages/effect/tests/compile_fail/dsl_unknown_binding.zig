const fx = @import("effect");
const p = fx.dsl.program;
const E = enum { expected };
const R = void;
fn read(ctx: anytype) u32 {
    return ctx.missing;
}
const Prog = p.compile(void, E, R, .{
    p.native("a", .{ .run = read }),
});
pub fn main() void {
    _ = Prog;
}
