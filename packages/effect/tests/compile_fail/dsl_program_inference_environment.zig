const fx = @import("effect");
const p = fx.dsl.program;
const E = enum { expected };
const R = void;
fn bad(_: u32, _: u32) u32 {
    return 1;
}
const Prog = p.compile(void, E, R, .{
    p.native("answer", .{ .run = bad }),
});
pub fn main() void {
    _ = Prog;
}
