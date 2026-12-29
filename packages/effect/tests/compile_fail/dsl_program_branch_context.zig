const fx = @import("effect");
const p = fx.dsl.program;
const E = enum { expected };
const Other = enum { other };
const R = void;
fn fallible(_: anytype) error{Boom}!u32 {
    return 1;
}
fn wrongErr(_: error{Boom}) Other {
    return .other;
}
const Prog = p.compile(void, E, R, .{
    p.tryStep("answer", .{ .run = fallible, .on_error = wrongErr }),
});
pub fn main() void {
    _ = Prog;
}
