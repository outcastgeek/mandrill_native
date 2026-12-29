const fx = @import("effect");
const p = fx.dsl.program;
const E = enum { expected };
const R = void;
fn extract(ctx: anytype) u32 {
    return ctx.inputs.*;
}
const Ok = p.compile(u32, E, R, .{
    p.native("answer", .{ .run = extract }),
});
pub fn main() void {
    _ = Ok;
}
