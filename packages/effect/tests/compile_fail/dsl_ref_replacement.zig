const std = @import("std");
const fx = @import("effect");
const CTRL = fx.io.IoDomainId.named("control");
const Env = struct { io: std.Io };
fn change(value: u32) struct { result: u32, value: u64 } {
    return .{ .result = value, .value = value + 1 };
}
pub fn main() void {
    const env: Env = .{ .io = undefined };
    var reference = fx.Ref(u32, CTRL).init(env.io, 4);
    _ = fx.Dsl(void, Env).modifyRef(&reference, .{ .run = change });
}
