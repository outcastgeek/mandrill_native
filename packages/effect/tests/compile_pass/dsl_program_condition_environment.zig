const fx = @import("effect");
const p = fx.dsl.program;
const E = enum { expected };
const R = struct {
    pub const FakePool = struct {
        pub fn tryCheckout(_: *const @This()) error{Empty}!u32 {
            return 1;
        }
        pub fn release(_: *@This(), _: u32) void {}
    };
    pool: FakePool,
};
fn read(ctx: anytype) u32 {
    return ctx.slot;
}
const Prog = p.compile(void, E, R, .{
    p.lease("slot", .{ .pool = "pool", .on_capacity = E.expected }),
    p.native("answer", .{ .run = read }),
});
pub fn main() void {
    _ = Prog;
}
