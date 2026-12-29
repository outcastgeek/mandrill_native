const fx = @import("effect");
const p = fx.dsl.program;
const E = enum { expected };
const R = void;
fn first(_: anytype) u32 {
    return 1;
}
fn read(ctx: anytype) u32 {
    return ctx.first + 1;
}
const Prog = p.compile(void, E, R, .{
    p.native("first", .{ .run = first }),
    p.native("answer", .{ .run = read }),
});
pub fn main() void {
    _ = Prog;
}
