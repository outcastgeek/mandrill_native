const std = @import("std");
const fx = @import("effect");
const R = struct { memory: fx.memory.Memory, work_region: fx.memory.RegionId = fx.memory.RegionId.named("work"), cleanup_region: fx.memory.RegionId = fx.memory.RegionId.named("cleanup"), io: std.Io };
const Other = struct { memory: fx.memory.Memory, work_region: fx.memory.RegionId = fx.memory.RegionId.named("work"), cleanup_region: fx.memory.RegionId = fx.memory.RegionId.named("cleanup"), io: std.Io, other: bool };
const H = struct { memory: fx.memory.Memory, work_region: fx.memory.RegionId = fx.memory.RegionId.named("work"), cleanup_region: fx.memory.RegionId = fx.memory.RegionId.named("cleanup"), io: std.Io, value: u32 };
const S = struct {
    pub const effect_owned_payload = true;
    bytes: fx.OwnedSlice(u8),
    pub fn deinit(self: *@This()) void {
        self.bytes.deinit();
    }
};
fn acquire(_: anytype, _: *const R) fx.Effect(S, u8, R) {
    return fx.Effect(S, u8, R).die(fx.Defect.init(.explicit, "fixture"));
}
fn project(_: anytype, value: *const S, env: *const R) H {
    return .{ .memory = env.memory, .work_region = env.work_region, .cleanup_region = env.cleanup_region, .io = env.io, .value = @as(u32, @intCast(value.bytes.items.len)) };
}
fn use(config: anytype, _: *const H) fx.Effect(u32, u8, H) {
    return fx.Effect(u32, u8, H).succeed(config.answer);
}
fn release(_: anytype, _: *const S, _: *const fx.PrimaryOutcome(fx.RpcMiddlewareFailure(u8, u8)), _: *const R) fx.Effect(void, u8, R) {
    return fx.Effect(void, u8, R).succeed({});
}
pub fn main() void {
    const env: R = .{ .memory = undefined, .io = undefined };
    var described = fx.dsl.withRpcMiddleware(&env, .{
        .definition = fx.dsl.declareMetadata(.{ .acquire = acquire, .project = project, .use = use, .release = release }),
        .inputs = .{ .answer = @as(u32, 42) },
    });
    described.deinit();
}
