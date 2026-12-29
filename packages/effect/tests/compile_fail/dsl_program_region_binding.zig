const fx = @import("effect");
const p = fx.dsl.program;
const E = enum { expected };
const R = void;
fn inside(_: anytype) u32 {
    return 1;
}
const Nested = p.compile(void, E, R, .{
    p.native("inside", .{ .run = inside }),
});
fn runNested(_: anytype) fx.Effect(u32, E, R) {
    const empty: void = {};
    return Nested.toEffect(&empty);
}
fn readInside(ctx: anytype) u32 {
    return ctx.inside + 1;
}
const Outer = p.compile(void, E, R, .{
    p.effect("nested", .{ .run = runNested }),
    p.native("answer", .{ .run = readInside }),
});
pub fn main() void {
    _ = Outer;
}
