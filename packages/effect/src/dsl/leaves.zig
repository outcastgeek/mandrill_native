//! Ergonomic captured leaf constructors eliminating nested anonymous structs
//! around `fromOwned` / `onCpu` / `tryNative`.
//!
//! All captured state moves into a single `DescriptionNode` backed strictly by
//! `R.memory`'s work allocator. Rejects legacy `R.allocator` at compile time.

const std = @import("std");
const effects = @import("../core/effect.zig");
const outcomes = @import("../core/outcome.zig");
const cancel = @import("../core/cancellation.zig");
const io_types = @import("../io/types.zig");
const io_dispatch = @import("../io/dispatch.zig");
const rt = @import("../runtime/state.zig");
const diagnostics = @import("../runtime/diagnostics.zig");
const ownership = @import("ownership.zig");

fn inspectCapturedCallback(comptime callback: anytype, comptime op: []const u8) std.lang.Type.Fn {
    const info = effects.fnInfo(callback, op);
    if (info.param_types.len != 2 and info.param_types.len != 3) {
        @compileError(op ++ " callback must accept (*const Capture, *const R) or (*const Capture, *const R, ?*const Cancellation)");
    }
    return info;
}

/// Capture `capture` by value into `R.memory`'s work allocator and evaluate
/// `callback(&stored, env)` returning `Exit(A, E)`.
pub fn outcomeCaptured(
    comptime E: type,
    env: anytype,
    capture: anytype,
    comptime callback: anytype,
) effects.Effect(
    effects.resultType(
        callback,
        &.{ *const @TypeOf(capture), *const @typeInfo(@TypeOf(env)).pointer.child },
        "dsl.outcomeCaptured",
    ).Success,
    E,
    @typeInfo(@TypeOf(env)).pointer.child,
) {
    const R = @typeInfo(@TypeOf(env)).pointer.child;
    const Raw = @TypeOf(capture);
    const OutExit = comptime effects.resultType(callback, &.{ *const Raw, *const R }, "dsl.outcomeCaptured");
    comptime {
        if (@typeInfo(OutExit) != .@"union" or !@hasDecl(OutExit, "Success") or !@hasDecl(OutExit, "Error")) {
            @compileError("dsl.outcomeCaptured callback must return Exit(A, E)");
        }
        if (OutExit.Error != E) {
            @compileError("dsl.outcomeCaptured error type mismatch");
        }
    }
    const A = OutExit.Success;
    const Stored = ownership.Capture(Raw);
    return effects.Effect(A, E, R).fromOwned(env, Stored{ .value = capture }, struct {
        fn invoke(stored: *const Stored, current: *const R) outcomes.Exit(A, E) {
            return callback(&stored.value, current);
        }
    }.invoke);
}

/// Capture `capture` by value into `R.memory`'s work allocator, execute fallible
/// `callback(&stored, env) !A`, and map errors through `map_err`.
pub fn nativeCaptured(
    comptime E: type,
    env: anytype,
    capture: anytype,
    comptime callback: anytype,
    comptime map_err: anytype,
) effects.Effect(
    @typeInfo(effects.resultType(
        callback,
        &.{ *const @TypeOf(capture), *const @typeInfo(@TypeOf(env)).pointer.child },
        "dsl.nativeCaptured",
    )).error_union.payload,
    E,
    @typeInfo(@TypeOf(env)).pointer.child,
) {
    const R = @typeInfo(@TypeOf(env)).pointer.child;
    const Raw = @TypeOf(capture);
    const RawRet = comptime effects.resultType(callback, &.{ *const Raw, *const R }, "dsl.nativeCaptured");
    const eu = comptime switch (@typeInfo(RawRet)) {
        .error_union => |u| u,
        else => @compileError("dsl.nativeCaptured callback must return an error union"),
    };
    comptime {
        if (effects.unaryResult(map_err, eu.error_set, "dsl.nativeCaptured.map_err") != E) {
            @compileError("dsl.nativeCaptured map_err must return " ++ @typeName(E));
        }
    }
    const A = eu.payload;
    const Stored = ownership.Capture(Raw);
    return effects.Effect(A, E, R).fromOwned(env, Stored{ .value = capture }, struct {
        fn invoke(stored: *const Stored, current: *const R) outcomes.Exit(A, E) {
            const val = callback(&stored.value, current) catch |err| {
                if (@as(anyerror, err) == error.Canceled) return .interrupted;
                return .{ .fail = map_err(err) };
            };
            return .{ .success = val };
        }
    }.invoke);
}

/// Capture `capture` by value into `R.memory`'s work allocator and execute
/// `callback` on `domain`, verified at comptime for `capabilities.cpu_parallel`.
pub fn cpuCaptured(
    comptime domain: io_types.IoDomainId,
    comptime E: type,
    env: anytype,
    capture: anytype,
    comptime callback: anytype,
) effects.Effect(
    blk: {
        const info = inspectCapturedCallback(callback, "dsl.cpuCaptured");
        const R = @typeInfo(@TypeOf(env)).pointer.child;
        const Raw = @TypeOf(capture);
        const OutExit = if (info.param_types.len == 3)
            effects.resultType(callback, &.{ *const Raw, *const R, ?*const cancel.Cancellation }, "dsl.cpuCaptured")
        else
            effects.resultType(callback, &.{ *const Raw, *const R }, "dsl.cpuCaptured");
        break :blk OutExit.Success;
    },
    E,
    @typeInfo(@TypeOf(env)).pointer.child,
) {
    const R = @typeInfo(@TypeOf(env)).pointer.child;
    const Raw = @TypeOf(capture);
    const info = comptime inspectCapturedCallback(callback, "dsl.cpuCaptured");
    const OutExit = comptime if (info.param_types.len == 3)
        effects.resultType(callback, &.{ *const Raw, *const R, ?*const cancel.Cancellation }, "dsl.cpuCaptured")
    else
        effects.resultType(callback, &.{ *const Raw, *const R }, "dsl.cpuCaptured");
    const A = OutExit.Success;

    comptime {
        if (OutExit.Error != E) @compileError("dsl.cpuCaptured error type mismatch");
        if (R == void or @typeInfo(R) != .@"struct" or !@hasField(R, "io")) {
            @compileError("dsl.cpuCaptured requires environment R with an IoTopology `io` field");
        }
        @FieldType(R, "io").requireCapability(domain, .cpu_parallel);
        ownership.requireConcurrent(Raw, "dsl.cpuCaptured");
    }

    const Stored = ownership.Capture(Raw);
    return effects.Effect(A, E, R).fromOwnedCancellable(env, Stored{ .value = capture }, struct {
        fn invoke(
            stored: *const Stored,
            current: *const R,
            tok: ?*const cancel.Cancellation,
        ) outcomes.Exit(A, E) {
            const Ctx = struct {
                stored: *const Stored,
                env: *const R,
                tok: ?*const cancel.Cancellation,
                out: outcomes.Exit(A, E) = .interrupted,

                fn run(raw: *anyopaque) void {
                    const self: *@This() = @ptrCast(@alignCast(raw));
                    self.out = if (comptime info.param_types.len == 3)
                        callback(&self.stored.value, self.env, self.tok)
                    else
                        callback(&self.stored.value, self.env);
                }
            };
            var ctx: Ctx = .{
                .stored = stored,
                .env = current,
                .tok = tok,
            };
            var task = io_dispatch.onCpu(domain, current.io, .{
                .data = @ptrCast(&ctx),
                .run = Ctx.run,
            }) catch {
                return .{ .die = outcomes.Defect.init(.provider_unavailable, diagnostics.provider_unavailable) };
            };
            task.await();
            task.deinit();
            return ctx.out;
        }
    }.invoke);
}
