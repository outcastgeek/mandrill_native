const fx = @import("effect");
const p = fx.dsl.program;
const E = enum { expected };
const R = void;
fn ok(_: anytype) fx.Exit(u32, E) {
    return .{ .success = 1 };
}
const Prog = p.compile(void, E, R, .{
    p.native("answer", .{ .run = ok }),
});
pub fn main() void {
    _ = Prog;
}
