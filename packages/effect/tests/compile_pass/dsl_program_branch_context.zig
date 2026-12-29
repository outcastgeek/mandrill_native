const fx = @import("effect");
const p = fx.dsl.program;
const E = enum { expected };
const R = void;
fn fallible(_: anytype) error{Boom}!u32 {
    return 1;
}
fn mapErr(_: error{Boom}) E {
    return .expected;
}
const Prog = p.compile(void, E, R, .{
    p.tryStep("answer", .{ .run = fallible, .on_error = mapErr }),
});
pub fn main() void {
    _ = Prog;
}
