const fx = @import("effect");
const p = fx.dsl.program;
const E = enum { expected };
const R = struct { input: u32 };
const Prog = p.compile(void, E, R, .{
    p.lease("slot", .{ .pool = "missing_pool", .on_capacity = E.expected }),
});
pub fn main() void {
    _ = Prog;
}
