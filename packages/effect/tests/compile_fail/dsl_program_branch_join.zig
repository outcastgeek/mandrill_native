const fx = @import("effect");
const p = fx.dsl.program;
const E = enum { expected };
const Other = enum { other };
const R = void;
fn bad(_: anytype) fx.Exit(u32, Other) {
    return .{ .success = 1 };
}
const Prog = p.compile(void, E, R, .{
    p.native("answer", .{ .run = bad }),
});
pub fn main() void {
    _ = Prog;
}
