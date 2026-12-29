const fx = @import("effect");
const p = fx.dsl.program;
const E = enum { expected };
const R = struct { input: u32 };
const Other = struct { other: bool };
fn acquire(_: anytype) fx.Effect(u32, E, R) {
    return fx.Effect(u32, E, R).succeed(1);
}
fn release(_: u32) fx.Effect(void, E, Other) {
    return fx.Effect(void, E, Other).succeed({});
}
fn read(ctx: anytype) u32 {
    return ctx.lease.value;
}
const Prog = p.compile(void, E, R, .{
    p.resource("lease", .{ .acquire = acquire, .release = release }),
    p.native("answer", .{ .run = read }),
});
pub fn main() void {
    _ = Prog;
}
