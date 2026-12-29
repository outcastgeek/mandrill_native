const std = @import("std");
const fx = @import("effect");
const WORK = fx.memory.RegionId.named("work");
const CLEANUP = fx.memory.RegionId.named("cleanup");
const CTRL = fx.io.IoDomainId.named("control");
const Env = struct { memory: fx.memory.Memory, work_region: fx.memory.RegionId = WORK, cleanup_region: fx.memory.RegionId = CLEANUP, io: std.Io };
const Owner = struct {
    pub const effect_owned_payload = true;
    pub fn deinit(_: *@This()) void {}
};
const Changed = struct { result: struct { owner: Owner }, value: u32 };
fn create(_: *const Env) fx.Exit(Changed, void) {
    return .{ .success = .{ .result = .{ .owner = .{} }, .value = 4 } };
}
fn run(_: *const void, _: u32, _: *const Env) fx.Effect(Changed, void, Env) {
    return fx.Effect(Changed, void, Env).fromOutcome(create);
}
pub fn main() void {
    const env: Env = .{ .memory = undefined, .io = undefined };
    var reference = fx.Ref(u32, CTRL).init(env.io, 3);
    _ = fx.dsl.modifyRefEffect(&env, &reference, @as(void, {}), .{ .run = run });
}
