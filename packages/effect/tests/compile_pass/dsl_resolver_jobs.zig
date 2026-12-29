const std = @import("std");
const fx = @import("effect");
const Env = struct { memory: fx.memory.Memory, work_region: fx.memory.RegionId = fx.memory.RegionId.named("work"), cleanup_region: fx.memory.RegionId = fx.memory.RegionId.named("cleanup"), io: std.Io };
const Definition = struct {
    pub const Input = u32;
    pub const Success = u32;
    pub const DomainError = void;
};
const Resolver = fx.RequestResolver(Definition, Env, void);
const OtherDefinition = struct {
    pub const Input = u64;
    pub const Success = u32;
    pub const DomainError = void;
};
const Other = fx.RequestResolver(OtherDefinition, Env, void);
fn jobs(_: *const void, _: *const Env) []const Resolver.Job {
    return &.{};
}
fn resolve(_: *const void, _: []const Resolver.Job, _: *const Env) Resolver.BatchEffect {
    return Resolver.BatchEffect.fail(.{ .operation = .empty_batch });
}
pub fn main() void {
    const env: Env = .{ .memory = undefined, .io = undefined };
    var described = fx.dsl.resolveBatch(Resolver, &env, @as(void, {}), .{ .jobs = jobs, .resolve = resolve });
    described.deinit();
}
