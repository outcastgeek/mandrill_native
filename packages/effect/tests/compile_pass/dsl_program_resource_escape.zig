const fx = @import("effect");
const p = fx.dsl.program;
const E = enum { expected };
const R = void;
fn acquire(_: anytype) fx.Effect(u32, E, R) {
    return fx.Effect(u32, E, R).succeed(1);
}
fn release(_: u32) fx.Effect(void, E, R) {
    return fx.Effect(void, E, R).succeed({});
}
fn extract(ctx: anytype) u32 {
    return ctx.lease.value;
}
const Ok = p.compile(void, E, R, .{
    p.resource("lease", .{ .acquire = acquire, .release = release }),
    p.native("answer", .{ .run = extract }),
});
pub fn main() void {
    _ = Ok;
}
