const std = @import("std");
const fx = @import("effect");
const CTRL = fx.io.IoDomainId.named("control");
const Env = struct { io: std.Io };
const Owner = struct {
    pub const effect_owned_payload = true;
    pub fn deinit(_: *@This()) void {}
};
var owner: Owner = .{};
pub fn main() void {
    const env: Env = .{ .io = undefined };
    var reference = fx.Ref(struct { owner: *Owner }, CTRL).init(env.io, .{ .owner = &owner });
    _ = fx.Dsl(void, Env).getRef(&reference);
}
