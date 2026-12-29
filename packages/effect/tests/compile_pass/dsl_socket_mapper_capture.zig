const std = @import("std");
const fx = @import("effect");
const Env = struct { memory: fx.memory.Memory, work_region: fx.memory.RegionId = fx.memory.RegionId.named("work"), cleanup_region: fx.memory.RegionId = fx.memory.RegionId.named("cleanup"), io: std.Io };
const E = enum { expected };
const limits: fx.WebSocket.Limits = .{ .maximum_message_bytes = 8, .receive_buffer_bytes = 4, .close_timeout = .fromSeconds(1) };
fn acquire(_: *const void, _: *const Env) fx.Effect(fx.WebSocket.NativeSocket, fx.WebSocket.Error, Env) {
    return fx.Effect(fx.WebSocket.NativeSocket, fx.WebSocket.Error, Env).interrupted();
}
fn body(_: *const void, _: *fx.WebSocket.Connection, _: *const Env) fx.Effect(void, E, Env) {
    return fx.Effect(void, E, Env).succeed({});
}
fn map(_: *const void, _: fx.WebSocket.Error, _: *const Env) E {
    return .expected;
}
pub fn main() void {
    const env: Env = .{ .memory = undefined, .io = undefined };
    var described = fx.dsl.withSocket(&env, @as(void, {}), .{ .limits = limits, .acquire = acquire, .body = body, .map_error = map });
    described.deinit();
}
