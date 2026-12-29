const fx = @import("effect");
const p = fx.dsl.program;
const E = enum { expected };
const R = void;
fn readFuture(ctx: anytype) u32 {
    return ctx.future + 1;
}
fn future(_: anytype) u32 {
    return 1;
}
const Prog = p.compile(void, E, R, .{
    p.native("answer", .{ .run = readFuture }),
    p.native("future", .{ .run = future }),
});
pub fn main() void {
    _ = Prog;
}
