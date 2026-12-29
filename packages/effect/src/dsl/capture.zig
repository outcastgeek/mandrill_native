//! Checked consume-once inputs. Handles borrow a live explicit owner; copying
//! a handle never frees or duplicates its control storage. Join work before
//! destroying that owner, as with the package's other provider capabilities.
const std = @import("std");
const effects = @import("../core/effect.zig");
const outcomes = @import("../core/outcome.zig");
const cancel = @import("../core/cancellation.zig");
const io_types = @import("../io/types.zig");
const io_dispatch = @import("../io/dispatch.zig");
const diagnostics = @import("../runtime/diagnostics.zig");
const inference = @import("inference.zig");
const ownership = @import("ownership.zig");

pub fn OneShot(comptime T: type) type {
    comptime ownership.validate(T);
    return struct {
        const Self = @This();
        allocator: std.mem.Allocator,
        available: std.atomic.Value(bool) = .init(true),
        value: T,
        pub const Handle = struct {
            owner: *Self,
            pub fn effect(self: Handle, comptime run: anytype) effects.Effect(RunSuccess(run), RunError(run), inference.environment(run, "one-shot")) {
                const E = RunError(run);
                const R = inference.environment(run, "one-shot");
                const Out = effects.Effect(RunSuccess(run), E, R);
                return Out.fromBorrowed(Self, self.owner, struct {
                    fn invoke(borrowed: *const Self, env: *const R) outcomes.Exit(Out.Success, E) {
                        const owner = @constCast(borrowed);
                        if (!owner.available.swap(false, .acq_rel)) return .{ .die = .{ .kind = .invalid_configuration, .message = "one-shot input has already been consumed" } };
                        const moved = owner.value;
                        owner.value = undefined;
                        return run(moved, env);
                    }
                }.invoke);
            }
            /// Consumption occurs inside admitted CPU work on `domain`. A rejected
            /// provider never invokes this callback and leaves the input available.
            pub fn onCpu(self: Handle, comptime domain: io_types.IoDomainId, comptime run: anytype) effects.Effect(RunSuccess(run), RunError(run), inference.environment(run, "one-shot")) {
                const E = RunError(run);
                const R = inference.environment(run, "one-shot");
                comptime {
                    ownership.requireConcurrent(T, "OneShot.onCpu");
                    if (R == void or @typeInfo(R) != .@"struct" or !@hasField(R, "io")) {
                        @compileError("OneShot.onCpu requires environment R with an IoTopology `io` field");
                    }
                    @FieldType(R, "io").requireCapability(domain, .cpu_parallel);
                }
                const Out = effects.Effect(RunSuccess(run), E, R);
                return Out.fromCancellableBorrowed(Self, self.owner, struct {
                    fn invoke(borrowed: *const Self, env: *const R, _: ?*const cancel.Cancellation) outcomes.Exit(Out.Success, E) {
                        const Ctx = struct {
                            owner: *Self,
                            env: *const R,
                            out: outcomes.Exit(Out.Success, E) = .interrupted,

                            fn work(raw: *anyopaque) void {
                                const ctx: *@This() = @ptrCast(@alignCast(raw));
                                if (!ctx.owner.available.swap(false, .acq_rel)) {
                                    ctx.out = .{ .die = .{ .kind = .invalid_configuration, .message = "one-shot input has already been consumed" } };
                                    return;
                                }
                                const moved = ctx.owner.value;
                                ctx.owner.value = undefined;
                                ctx.out = run(moved, ctx.env);
                            }
                        };
                        var ctx: Ctx = .{
                            .owner = @constCast(borrowed),
                            .env = env,
                        };
                        var task = io_dispatch.onCpu(domain, env.io, .{
                            .data = @ptrCast(&ctx),
                            .run = Ctx.work,
                        }) catch {
                            return .{ .die = outcomes.Defect.init(.provider_unavailable, diagnostics.provider_unavailable) };
                        };
                        task.await();
                        task.deinit();
                        return ctx.out;
                    }
                }.invoke);
            }
        };
        pub fn create(allocator: std.mem.Allocator, value: T) error{OutOfMemory}!*Self {
            const owner = allocator.create(Self) catch |err| {
                var abandoned = value;
                ownership.discard(&abandoned);
                return err;
            };
            owner.* = .{ .allocator = allocator, .value = value };
            return owner;
        }
        pub fn handle(self: *Self) Handle {
            return .{ .owner = self };
        }
        pub fn isAvailable(self: *const Self) bool {
            return self.available.load(.acquire);
        }
        pub fn deinit(self: *Self) void {
            if (self.available.swap(false, .acq_rel)) ownership.discard(&self.value);
            self.allocator.destroy(self);
        }
    };
}
fn RunSuccess(comptime run: anytype) type {
    const T = @typeInfo(@TypeOf(run)).@"fn".return_type orelse @compileError("one-shot callback requires a typed Exit result");
    if (!@hasDecl(T, "Success")) @compileError("one-shot callback requires a typed Exit result");
    return T.Success;
}

fn RunError(comptime run: anytype) type {
    return @typeInfo(@TypeOf(run)).@"fn".return_type.?.Error;
}
