//! Canonical comptime-typed `dsl.program` with union-overlapped `OverlappedFrame`
//! storage and exact compile-time `mem.Demand`.
//!
//! Replaces legacy stringly-typed `dsl.program` v1 in place (zero shadow modules,
//! zero `-v2` suffixes). Each sequential step shares ONE `ActiveJob` slot and ONE
//! `ActiveExit` slot sized to `max(@sizeOf(...))` rather than `sum(@sizeOf(...))`.
//!
//! Root `A` and `E` channels enforce `outcomes.requireEscapable` plus compile-time
//! rejection of escaping `ResourceValue` and `BorrowedInput` handles.

const std = @import("std");
const mem_types = @import("../memory/types.zig");
const mem = @import("../memory/memory.zig");
const frame_mod = @import("../memory/frame.zig");
const rt = @import("../runtime/state.zig");
const trampoline = @import("../runtime/trampoline.zig");
const diagnostics = @import("../runtime/diagnostics.zig");
const outcomes = @import("../core/outcome.zig");
const effects = @import("../core/effect.zig");
const resources = @import("../core/resources.zig");
const async_run = @import("../core/async_run.zig");
const roles = @import("roles.zig");

/// Step kind discriminator for comptime-typed `dsl.program` descriptors.
pub const StepKind = enum {
    native,
    effect,
    lease,
    resource,
    try_step,
};

/// Exact marker wrapper denoting a borrowed input slot that must not escape the
/// root `Success` or `Error` channel of a `dsl.program`.
pub fn BorrowedInput(comptime T: type) type {
    return struct {
        pub const BorrowedInputType = T;
        value: T,
    };
}

fn StepDescriptor(
    comptime kind_arg: StepKind,
    comptime name_arg: []const u8,
    comptime spec_arg: anytype,
) type {
    return struct {
        pub const is_program_step_witness = true;
        pub const kind: StepKind = kind_arg;
        pub const step_name: []const u8 = name_arg;
        pub const SpecType: type = @TypeOf(spec_arg);
        pub const spec = spec_arg;
    };
}

fn validateStepName(comptime name: []const u8, comptime op: []const u8) void {
    comptime {
        if (name.len == 0) {
            @compileError(op ++ " requires a non-empty step name");
        }
        if (std.mem.eql(u8, name, "env") or std.mem.eql(u8, name, "inputs")) {
            @compileError(op ++ " step name '" ++ name ++ "' is reserved for the binding context");
        }
    }
}

/// Declare a synchronous native step (pure value, `Exit(A, E)`, or `Err!A` with `.on_error`).
/// Optional roles: `.on_error`, `.scratch_bytes`, `.cleanup_sites`.
pub fn native(
    comptime name: []const u8,
    comptime spec: anytype,
) StepDescriptor(.native, name, spec) {
    comptime {
        validateStepName(name, "dsl.program.native");
        roles.validate(@TypeOf(spec), "dsl.program.native", &.{"run"}, &.{ "on_error", "scratch_bytes", "cleanup_sites" });
    }
    return .{};
}

/// Declare an effectful step returning or supplying `Effect(A, E, R)`.
/// Optional roles: `.scratch_bytes`, `.cleanup_sites`.
pub fn effect(
    comptime name: []const u8,
    comptime spec: anytype,
) StepDescriptor(.effect, name, spec) {
    comptime {
        validateStepName(name, "dsl.program.effect");
        roles.validate(@TypeOf(spec), "dsl.program.effect", &.{"run"}, &.{ "scratch_bytes", "cleanup_sites" });
    }
    return .{};
}

/// Declare a budgeted pool-lease step checking out from `env.<pool>` and mapping
/// exhaustion strictly to `spec.on_capacity`.
/// Optional role: `.scratch_bytes`.
pub fn lease(
    comptime name: []const u8,
    comptime spec: anytype,
) StepDescriptor(.lease, name, spec) {
    comptime {
        validateStepName(name, "dsl.program.lease");
        roles.validate(@TypeOf(spec), "dsl.program.lease", &.{ "pool", "on_capacity" }, &.{"scratch_bytes"});
    }
    return .{};
}

/// Declare a scoped resource step with uninterruptible LIFO `.release`.
/// Downstream steps receive `ResourceValue(A)` on `ctx.<name>` so the handle
/// cannot escape the program root or early-return channels.
/// Optional role: `.scratch_bytes`.
pub fn resource(
    comptime name: []const u8,
    comptime spec: anytype,
) StepDescriptor(.resource, name, spec) {
    comptime {
        validateStepName(name, "dsl.program.resource");
        roles.validate(@TypeOf(spec), "dsl.program.resource", &.{ "acquire", "release" }, &.{"scratch_bytes"});
    }
    return .{};
}

/// Declare a fallible step returning `Err!A` and mapping errors via `.on_error`.
/// Optional roles: `.scratch_bytes`, `.cleanup_sites`.
pub fn tryStep(
    comptime name: []const u8,
    comptime spec: anytype,
) StepDescriptor(.try_step, name, spec) {
    comptime {
        validateStepName(name, "dsl.program.tryStep");
        roles.validate(@TypeOf(spec), "dsl.program.tryStep", &.{ "run", "on_error" }, &.{ "scratch_bytes", "cleanup_sites" });
    }
    return .{};
}

fn validateStepsTuple(comptime steps: anytype) void {
    comptime {
        const T = @TypeOf(steps);
        const info = @typeInfo(T);
        if (info != .@"struct" or !info.@"struct".is_tuple) {
            @compileError("dsl.program.describe requires a tuple of step descriptors");
        }
        const N = info.@"struct".field_names.len;
        if (N == 0) {
            @compileError("dsl.program.describe requires at least one step");
        }
        @setEvalBranchQuota(@max(1000, N * N * 16));
        for (0..N) |i| {
            const StepT = @TypeOf(steps[i]);
            if (@typeInfo(StepT) != .@"struct" or !@hasDecl(StepT, "is_program_step_witness") or !StepT.is_program_step_witness) {
                @compileError("dsl.program.describe element must be created by native/effect/lease/resource/tryStep");
            }
            for (0..i) |j| {
                const EarlierT = @TypeOf(steps[j]);
                if (std.mem.eql(u8, EarlierT.step_name, StepT.step_name)) {
                    @compileError("dsl.program contains duplicate step name '" ++ StepT.step_name ++ "'");
                }
            }
        }
    }
}

fn countCleanupSites(comptime steps: anytype) usize {
    comptime {
        @setEvalBranchQuota(@max(1000, steps.len * 16));
        var total: usize = 0;
        for (0..steps.len) |i| {
            const StepT = @TypeOf(steps[i]);
            switch (StepT.kind) {
                .resource, .lease => total += 1,
                .native, .effect, .try_step => {
                    if (@hasField(StepT.SpecType, "cleanup_sites")) {
                        total += StepT.spec.cleanup_sites;
                    }
                },
            }
        }
        return total;
    }
}

fn countFinalizerSlots(comptime steps: anytype) usize {
    comptime {
        @setEvalBranchQuota(@max(1000, steps.len * 16));
        var total: usize = 0;
        for (0..steps.len) |i| {
            const StepT = @TypeOf(steps[i]);
            switch (StepT.kind) {
                .resource, .lease => total += 1,
                else => {},
            }
        }
        return total;
    }
}

fn countDeclaredScratchBytes(comptime steps: anytype) usize {
    comptime {
        @setEvalBranchQuota(@max(1000, steps.len * 16));
        var total: usize = 0;
        for (0..steps.len) |i| {
            const StepT = @TypeOf(steps[i]);
            if (@hasField(StepT.SpecType, "scratch_bytes")) {
                total = std.math.add(usize, total, StepT.spec.scratch_bytes) catch
                    @compileError("dsl.program scratch_bytes overflows usize");
            }
        }
        return total;
    }
}

fn isResourceValue(comptime T: type) bool {
    if (@typeInfo(T) != .@"struct" or !@hasDecl(T, "AlreadyOwnedResource")) return false;
    const A = T.AlreadyOwnedResource;
    if (@TypeOf(A) != type) return false;
    return T == resources.ResourceValue(A);
}

fn isBorrowedInput(comptime T: type) bool {
    if (@typeInfo(T) != .@"struct" or !@hasDecl(T, "BorrowedInputType")) return false;
    const Inner = T.BorrowedInputType;
    if (@TypeOf(Inner) != type) return false;
    return T == BorrowedInput(Inner);
}

/// Reject `ResourceValue` and `BorrowedInput` handles anywhere inside a root
/// return or error channel type, recursively.
fn requireNoScopedEscape(comptime T: type, comptime channel: []const u8) void {
    comptime {
        if (isResourceValue(T)) {
            @compileError(
                "dsl.program " ++ channel ++ " cannot escape ResourceValue(" ++
                    @typeName(T.AlreadyOwnedResource) ++ "); extract or copy an owned value inside the scope",
            );
        }
        if (isBorrowedInput(T)) {
            @compileError(
                "dsl.program " ++ channel ++ " cannot escape BorrowedInput(" ++
                    @typeName(T.BorrowedInputType) ++ ")",
            );
        }
        switch (@typeInfo(T)) {
            .@"struct" => |info| {
                for (info.field_types, info.field_attrs) |F, attrs| {
                    if (!attrs.@"comptime") requireNoScopedEscape(F, channel);
                }
            },
            .@"union" => |info| {
                if (info.tag_type == null) return; // Caught by requireEscapable.
                for (info.field_types) |F| requireNoScopedEscape(F, channel);
            },
            .optional => |info| requireNoScopedEscape(info.child, channel),
            .array => |info| requireNoScopedEscape(info.child, channel),
            .error_union => |info| requireNoScopedEscape(info.payload, channel),
            else => {},
        }
    }
}

fn requireValidRootChannel(comptime T: type, comptime channel: []const u8) void {
    comptime {
        requireNoScopedEscape(T, channel);
        outcomes.requireEscapable(T, channel);
    }
}

fn callCtx(comptime callback: anytype, comptime Ctx: type, ctx: *const Ctx) blk: {
    const info = effects.fnInfo(callback, "dsl.program.step");
    if (info.param_types.len != 1) {
        @compileError("dsl.program step callback must accept exactly one context parameter (ctx or *const Ctx)");
    }
    const wants_ptr = info.param_types[0] != null and @typeInfo(info.param_types[0].?) == .pointer;
    break :blk if (wants_ptr)
        effects.unaryResult(callback, *const Ctx, "dsl.program.step")
    else
        effects.unaryResult(callback, Ctx, "dsl.program.step");
} {
    const info = comptime effects.fnInfo(callback, "dsl.program.step");
    const wants_ptr = comptime info.param_types[0] != null and @typeInfo(info.param_types[0].?) == .pointer;
    return if (comptime wants_ptr) callback(ctx) else callback(ctx.*);
}

fn ctxCallbackResult(comptime callback: anytype, comptime Ctx: type, comptime op: []const u8) type {
    const info = effects.fnInfo(callback, op);
    if (info.param_types.len != 1) {
        @compileError(op ++ " callback must accept exactly one context parameter (ctx or *const Ctx)");
    }
    const wants_ptr = info.param_types[0] == null or @typeInfo(info.param_types[0].?) == .pointer;
    return if (wants_ptr)
        effects.unaryResult(callback, *const Ctx, op)
    else
        effects.unaryResult(callback, Ctx, op);
}

fn validateStepRelease(
    comptime A: type,
    comptime E: type,
    comptime R: type,
    comptime release_fn: anytype,
) void {
    comptime {
        const Primary = outcomes.PrimaryOutcome(E);
        const info = effects.fnInfo(release_fn, "dsl.program.resource.release");
        const Out = switch (info.param_types.len) {
            1 => effects.unaryResult(release_fn, A, "dsl.program.resource.release"),
            2 => blk: {
                const p1 = info.param_types[1];
                if (p1 == *const R) break :blk effects.resultType(release_fn, &.{ A, *const R }, "dsl.program.resource.release");
                if (p1 == *const Primary) break :blk effects.resultType(release_fn, &.{ A, *const Primary }, "dsl.program.resource.release");
                break :blk effects.resultType(release_fn, &.{ A, Primary }, "dsl.program.resource.release");
            },
            3 => blk: {
                const p1 = if (info.param_types[1] == *const Primary) *const Primary else Primary;
                break :blk effects.resultType(release_fn, &.{ A, p1, *const R }, "dsl.program.resource.release");
            },
            else => @compileError("dsl.program.resource.release expects 1, 2, or 3 parameters"),
        };
        effects.requireEffect(Out, E, R, "dsl.program.resource.release");
        if (Out.Success != void) {
            @compileError("dsl.program.resource.release must return Effect(void, E, R)");
        }
    }
}

fn invokeStepRelease(
    comptime A: type,
    comptime E: type,
    comptime R: type,
    comptime release_fn: anytype,
    val: A,
    primary: *const outcomes.PrimaryOutcome(E),
    env: *const R,
) effects.Effect(void, E, R) {
    const Primary = outcomes.PrimaryOutcome(E);
    const info = comptime effects.fnInfo(release_fn, "dsl.program.resource.release");
    return switch (comptime info.param_types.len) {
        1 => release_fn(val),
        2 => blk: {
            if (comptime info.param_types[1] == *const R) break :blk release_fn(val, env);
            if (comptime info.param_types[1] == *const Primary) break :blk release_fn(val, primary);
            break :blk release_fn(val, primary.*);
        },
        3 => blk: {
            if (comptime info.param_types[1] == *const Primary) break :blk release_fn(val, primary, env);
            break :blk release_fn(val, primary.*, env);
        },
        else => unreachable,
    };
}

fn isExitType(comptime T: type) bool {
    return @typeInfo(T) == .@"union" and
        @hasDecl(T, "Success") and
        @hasDecl(T, "Error") and
        T == outcomes.Exit(T.Success, T.Error);
}

fn stepAcquiredTypeWithCtx(
    comptime E: type,
    comptime R: type,
    comptime StepT: type,
    comptime Ctx: type,
) type {
    comptime {
        return switch (StepT.kind) {
            .native => blk: {
                const Raw = ctxCallbackResult(StepT.spec.run, Ctx, "dsl.program.native");
                if (isExitType(Raw)) {
                    if (Raw.Error != E) @compileError("dsl.program.native Exit error type mismatch");
                    break :blk Raw.Success;
                }
                if (@typeInfo(Raw) == .error_union) {
                    if (!@hasField(StepT.SpecType, "on_error")) {
                        @compileError("dsl.program.native returning an error union requires .on_error");
                    }
                    const eu = @typeInfo(Raw).error_union;
                    const err_handler = StepT.spec.on_error;
                    const ErrH = @TypeOf(err_handler);
                    if (ErrH == E or @typeInfo(ErrH) == .enum_literal) {
                        _ = @as(E, err_handler);
                    } else if (effects.unaryResult(err_handler, eu.error_set, "dsl.program.native.on_error") != E) {
                        @compileError("dsl.program.native .on_error must return " ++ @typeName(E));
                    }
                    break :blk eu.payload;
                }
                break :blk Raw;
            },
            .try_step => blk: {
                const Raw = ctxCallbackResult(StepT.spec.run, Ctx, "dsl.program.tryStep");
                const eu = switch (@typeInfo(Raw)) {
                    .error_union => |u| u,
                    else => @compileError("dsl.program.tryStep callback must return an error union"),
                };
                const err_handler = StepT.spec.on_error;
                const ErrH = @TypeOf(err_handler);
                if (ErrH == E or @typeInfo(ErrH) == .enum_literal) {
                    _ = @as(E, err_handler);
                } else if (effects.unaryResult(err_handler, eu.error_set, "dsl.program.tryStep.on_error") != E) {
                    @compileError("dsl.program.tryStep .on_error must return " ++ @typeName(E));
                }
                break :blk eu.payload;
            },
            .effect => blk: {
                if (effects.isEffect(@TypeOf(StepT.spec.run))) {
                    const Eff = @TypeOf(StepT.spec.run);
                    effects.requireEffect(Eff, E, R, "dsl.program.effect");
                    break :blk Eff.Success;
                }
                const Eff = ctxCallbackResult(StepT.spec.run, Ctx, "dsl.program.effect");
                effects.requireEffect(Eff, E, R, "dsl.program.effect");
                break :blk Eff.Success;
            },
            .lease => blk: {
                if (R == void or @typeInfo(R) != .@"struct" or !@hasField(R, StepT.spec.pool)) {
                    @compileError("dsl.program.lease: environment " ++ @typeName(R) ++ " has no pool field '" ++ StepT.spec.pool ++ "'");
                }
                const PoolT = @FieldType(R, StepT.spec.pool);
                const checkout_ret = @TypeOf(@as(PoolT, undefined).tryCheckout());
                if (@typeInfo(checkout_ret) != .error_union) {
                    @compileError("dsl.program.lease: pool field '" ++ StepT.spec.pool ++ "' tryCheckout() must return an error union");
                }
                _ = @as(E, StepT.spec.on_capacity);
                break :blk @typeInfo(checkout_ret).error_union.payload;
            },
            .resource => blk: {
                const AcqEff = if (effects.isEffect(@TypeOf(StepT.spec.acquire)))
                    @TypeOf(StepT.spec.acquire)
                else
                    ctxCallbackResult(StepT.spec.acquire, Ctx, "dsl.program.resource.acquire");
                effects.requireEffect(AcqEff, E, R, "dsl.program.resource.acquire");
                validateStepRelease(AcqEff.Success, E, R, StepT.spec.release);
                break :blk AcqEff.Success;
            },
        };
    }
}

fn StepTypeTable(
    comptime Input: type,
    comptime E: type,
    comptime R: type,
    comptime steps: anytype,
) type {
    comptime {
        const N = steps.len;
        var acquired_arr: [N]type = undefined;
        var slot_arr: [N]type = undefined;
        var ctx_arr: [N]type = undefined;
        var names: [2 + N][]const u8 = undefined;
        var ctx_types: [2 + N]type = undefined;
        names[0] = "env";
        ctx_types[0] = *const R;
        names[1] = "inputs";
        ctx_types[1] = *const Input;
        for (0..N) |i| {
            const name_slice = names[0 .. 2 + i].*;
            const type_slice = ctx_types[0 .. 2 + i].*;
            const Ctx = @Struct(.auto, null, &name_slice, &type_slice, &@splat(.{}));
            ctx_arr[i] = Ctx;
            const StepT = @TypeOf(steps[i]);
            const Acq = stepAcquiredTypeWithCtx(E, R, StepT, Ctx);
            acquired_arr[i] = Acq;
            const Slot = if (StepT.kind == .resource) resources.ResourceValue(Acq) else Acq;
            slot_arr[i] = Slot;
            names[2 + i] = StepT.step_name;
            ctx_types[2 + i] = Slot;
        }
        const final_acquired = acquired_arr;
        const final_slots = slot_arr;
        const final_ctxs = ctx_arr;
        const full_names = names;
        const full_types = ctx_types;
        const FullCtx = @Struct(.auto, null, &full_names, &full_types, &@splat(.{}));
        return struct {
            pub const acquired: [N]type = final_acquired;
            pub const slots: [N]type = final_slots;
            pub const contexts: [N]type = final_ctxs;
            pub const FullContext: type = FullCtx;
        };
    }
}

/// Union-overlapped sequential step frame: holds strictly ONE `ActiveJob` slot
/// and ONE `ActiveExit` slot sized to `max` across all steps (NOT `sum`).
pub fn OverlappedFrame(
    comptime Input: type,
    comptime E: type,
    comptime R: type,
    comptime steps: anytype,
) type {
    comptime validateStepsTuple(steps);
    const Table = StepTypeTable(Input, E, R, steps);
    return OverlappedFrameWithTable(Table, E, R, steps);
}

fn OverlappedFrameWithTable(
    comptime Table: type,
    comptime E: type,
    comptime R: type,
    comptime steps: anytype,
) type {
    const N = steps.len;
    const Slots = Table.FullContext;

    const ActiveJob = comptime blk: {
        var max_size: usize = 0;
        var max_align: usize = 1;
        for (0..N) |i| {
            const StepA = Table.acquired[i];
            const J = effects.Effect(StepA, E, R).Job;
            max_size = @max(max_size, @sizeOf(J));
            max_align = @max(max_align, @alignOf(J));
            if (@TypeOf(steps[i]).kind == .resource) {
                const RelJ = effects.Effect(void, E, R).Job;
                max_size = @max(max_size, @sizeOf(RelJ));
                max_align = @max(max_align, @alignOf(RelJ));
            }
        }
        break :blk struct {
            bytes: [max_size]u8 align(max_align) = undefined,

            pub fn asJob(self: *@This(), comptime Payload: type) *effects.Effect(Payload, E, R).Job {
                return @ptrCast(@alignCast(&self.bytes));
            }
        };
    };

    const ActiveExit = comptime blk: {
        var max_size: usize = 0;
        var max_align: usize = 1;
        for (0..N) |i| {
            const StepA = Table.acquired[i];
            const X = outcomes.Exit(StepA, E);
            max_size = @max(max_size, @sizeOf(X));
            max_align = @max(max_align, @alignOf(X));
            if (@TypeOf(steps[i]).kind == .resource) {
                const RelX = outcomes.Exit(void, E);
                max_size = @max(max_size, @sizeOf(RelX));
                max_align = @max(max_align, @alignOf(RelX));
            }
        }
        break :blk struct {
            bytes: [max_size]u8 align(max_align) = undefined,

            pub fn asExit(self: *@This(), comptime Payload: type) *outcomes.Exit(Payload, E) {
                return @ptrCast(@alignCast(&self.bytes));
            }
        };
    };

    return struct {
        active_job: ActiveJob = .{},
        active_exit: ActiveExit = .{},
        slots: Slots = undefined,
        initialized: [N]bool = @splat(false),

        pub const step_count: usize = N;
        pub const demand: mem_types.Demand = .{
            .frame_bytes = @sizeOf(@This()),
            .frame_align = @alignOf(@This()),
            .cleanup_sites = countCleanupSites(steps),
            .finalizer_slots = countFinalizerSlots(steps),
            .scratch_bytes_per_run = countDeclaredScratchBytes(steps),
        };
    };
}

fn mapStepError(comptime E: type, comptime err_handler: anytype, err: anytype) E {
    const ErrH = @TypeOf(err_handler);
    if (comptime ErrH == E or @typeInfo(ErrH) == .enum_literal) {
        return @as(E, err_handler);
    }
    return err_handler(err);
}

/// Bound, comptime-verified program over `(Input, E, R)` with overlapped frame
/// storage, exact `demand: mem.Demand`, and root escapability checks.
pub fn CompiledProgram(
    comptime Input: type,
    comptime E: type,
    comptime R: type,
    comptime steps: anytype,
) type {
    comptime validateStepsTuple(steps);
    const N = steps.len;
    const Table = StepTypeTable(Input, E, R, steps);
    const RootSuccess = Table.slots[N - 1];

    comptime {
        requireValidRootChannel(RootSuccess, "dsl.program Success");
        requireValidRootChannel(E, "dsl.program Error");
    }

    const FrameType = OverlappedFrameWithTable(Table, E, R, steps);

    return struct {
        pub const InputType = Input;
        pub const Success = RootSuccess;
        pub const Error = E;
        pub const Environment = R;
        pub const Frame = FrameType;
        pub const step_count: usize = N;
        pub const demand: mem_types.Demand = FrameType.demand;

        fn driveInFrame(
            comptime Payload: type,
            frame: *FrameType,
            program: effects.Effect(Payload, E, R),
            env: *const R,
            active: *rt.State,
        ) outcomes.Exit(Payload, E) {
            if (active.isPristine() and !active.cancelled()) {
                if (program.entry) |entry_fn| {
                    var evaluated = entry_fn(env, program.value);
                    if (program.delivery != .terminal and !active.committed_delivery and active.cancelled()) {
                        switch (evaluated) {
                            .success => {
                                evaluated.deinit();
                                return .interrupted;
                            },
                            .fail => {
                                if (!(active.fiber and active.protected_failure)) {
                                    evaluated.deinit();
                                    return .interrupted;
                                }
                            },
                            else => {},
                        }
                    }
                    return evaluated;
                }
            }
            const job = frame.active_job.asJob(Payload);
            const out_ptr = frame.active_exit.asExit(Payload);
            job.* = .{
                .program = program.borrow(),
                .inherited = active.services,
                .env = env,
                .sink = .{
                    .output = out_ptr,
                    .next_step = rt.Step.done,
                },
            };
            trampoline.drive(job.step(), active);
            return out_ptr.*;
        }

        fn buildContext(
            comptime index: usize,
            frame: *const FrameType,
            env: *const R,
            inputs: *const Input,
        ) Table.contexts[index] {
            var ctx: Table.contexts[index] = undefined;
            ctx.env = env;
            ctx.inputs = inputs;
            inline for (0..index) |j| {
                const name = comptime @TypeOf(steps[j]).step_name;
                @field(ctx, name) = @field(frame.slots, name);
            }
            return ctx;
        }

        fn invokeStepCallback(
            comptime callback: anytype,
            comptime index: usize,
            frame: *const FrameType,
            env: *const R,
            inputs: *const Input,
        ) ctxCallbackResult(callback, Table.contexts[index], "dsl.program.step") {
            const Ctx = Table.contexts[index];
            const info = comptime effects.fnInfo(callback, "dsl.program.step");
            if (comptime info.param_types[0] == null) {
                return callback(&frame.slots);
            }
            const ctx = buildContext(index, frame, env, inputs);
            return callCtx(callback, Ctx, &ctx);
        }

        fn executeWithFrame(
            frame: *FrameType,
            cleanup_storage: *outcomes.CleanupStorage(E),
            env: *const R,
            inputs: *const Input,
            active: *rt.State,
        ) outcomes.Exit(RootSuccess, E) {
            frame.slots.env = env;
            frame.slots.inputs = inputs;
            var primary_exit: outcomes.Exit(RootSuccess, E) = .interrupted;

            step_block: {
                inline for (0..N) |i| {
                    if (active.cancelled()) {
                        primary_exit = .interrupted;
                        break :step_block;
                    }

                    const StepT = @TypeOf(steps[i]);
                    const name = comptime StepT.step_name;
                    const Acquired = Table.acquired[i];

                    const exit_ptr = frame.active_exit.asExit(Acquired);
                    exit_ptr.* = switch (comptime StepT.kind) {
                        .native => blk: {
                            const raw = invokeStepCallback(StepT.spec.run, i, frame, env, inputs);
                            const Raw = @TypeOf(raw);
                            if (comptime isExitType(Raw)) break :blk raw;
                            if (comptime @typeInfo(Raw) == .error_union) {
                                const val = raw catch |err| break :blk .{ .fail = mapStepError(E, StepT.spec.on_error, err) };
                                break :blk .{ .success = val };
                            }
                            break :blk .{ .success = raw };
                        },
                        .try_step => blk: {
                            const val = invokeStepCallback(StepT.spec.run, i, frame, env, inputs) catch |err| {
                                break :blk .{ .fail = mapStepError(E, StepT.spec.on_error, err) };
                            };
                            break :blk .{ .success = val };
                        },
                        .effect => blk: {
                            var prog = if (comptime effects.isEffect(@TypeOf(StepT.spec.run)))
                                StepT.spec.run.borrow()
                            else
                                invokeStepCallback(StepT.spec.run, i, frame, env, inputs);
                            defer if (comptime !effects.isEffect(@TypeOf(StepT.spec.run))) prog.deinit();
                            break :blk driveInFrame(Acquired, frame, prog, env, active);
                        },
                        .lease => blk: {
                            const checked = @field(env.*, StepT.spec.pool).tryCheckout() catch {
                                break :blk .{ .fail = @as(E, StepT.spec.on_capacity) };
                            };
                            break :blk .{ .success = checked };
                        },
                        .resource => blk: {
                            const prev_protection = active.protection;
                            active.protection += 1;
                            defer active.protection = prev_protection;

                            var prog = if (comptime effects.isEffect(@TypeOf(StepT.spec.acquire)))
                                StepT.spec.acquire.borrow()
                            else
                                invokeStepCallback(StepT.spec.acquire, i, frame, env, inputs);
                            defer if (comptime !effects.isEffect(@TypeOf(StepT.spec.acquire))) prog.deinit();
                            break :blk driveInFrame(Acquired, frame, prog, env, active);
                        },
                    };

                    switch (exit_ptr.*) {
                        .success => |val| {
                            if (comptime StepT.kind == .resource) {
                                @field(frame.slots, name) = .{ .value = val };
                            } else {
                                @field(frame.slots, name) = val;
                            }
                            frame.initialized[i] = true;
                        },
                        else => {
                            primary_exit = effects.recastFailureExit(RootSuccess, E, exit_ptr.*);
                            break :step_block;
                        },
                    }
                }

                // Transfer the final step value into the root Exit so cleanup will not drop it.
                const last_name = comptime @TypeOf(steps[N - 1]).step_name;
                primary_exit = .{ .success = @field(frame.slots, last_name) };
                frame.initialized[N - 1] = false;
            }

            // Strict LIFO teardown under uninterruptible protection.
            const primary_summary = primary_exit.primaryOutcome();
            const prev_protection = active.protection;
            active.protection += 1;
            defer active.protection = prev_protection;

            inline for (0..N) |rev| {
                const idx = N - 1 - rev;
                if (frame.initialized[idx]) {
                    const StepT = @TypeOf(steps[idx]);
                    const name = comptime StepT.step_name;
                    if (comptime StepT.kind == .resource) {
                        const Acquired = Table.acquired[idx];
                        var rel_prog = invokeStepRelease(
                            Acquired,
                            E,
                            R,
                            StepT.spec.release,
                            @field(frame.slots, name).value,
                            &primary_summary,
                            env,
                        );
                        defer rel_prog.deinit();
                        var rel_exit = driveInFrame(void, frame, rel_prog, env, active);
                        cleanup_storage.appendExit(void, &rel_exit);
                    } else {
                        outcomes.discardPayload(&@field(frame.slots, name));
                    }
                    frame.initialized[idx] = false;
                }
            }

            if (comptime demand.finalizer_slots == 0 and demand.cleanup_sites == 0) {
                return primary_exit;
            }
            return async_run.mergeCleanupIntoExit(RootSuccess, E, primary_exit, cleanup_storage);
        }

        /// Lower this compiled program to `core/effect.zig`'s exact `Effect(Success, E, R)`.
        /// Uses `FramePool(.work)` when supplied on `R`; otherwise places the overlapped
        /// frame on the stack with zero heap allocation.
        pub fn toEffect(inputs: *const Input) effects.Effect(RootSuccess, E, R) {
            return .{
                .value = .{ .borrowed = @ptrCast(inputs) },
                .ready = struct {
                    fn ready(
                        env: *const R,
                        stored: effects.Effect(RootSuccess, E, R).Value,
                        active: *rt.State,
                    ) outcomes.Exit(RootSuccess, E) {
                        const input_ptr: *const Input = @ptrCast(@alignCast(stored.borrowed));
                        const cleanup_alloc = effects.resolveCleanupAllocator(R, env, active.services);
                        var cleanup_storage = outcomes.CleanupStorage(E).init(cleanup_alloc);

                        if (effects.workFramePool(R, env)) |work_pool| {
                            var work_res = work_pool.reserve(FrameType) catch {
                                return .{ .die = outcomes.Defect.out_of_memory(diagnostics.allocation_failed) };
                            };
                            var work_cell: frame_mod.PinnedCell(FrameType) = work_res.initialize(.{});
                            defer work_cell.deinit(null);
                            return executeWithFrame(work_cell.getPtr(), &cleanup_storage, env, input_ptr, active);
                        }

                        var frame: FrameType = .{};
                        return executeWithFrame(&frame, &cleanup_storage, env, input_ptr, active);
                    }
                }.ready,
            };
        }

        /// Execute this program synchronously against `env` and `inputs`, enforcing
        /// compile-time escapability on root `Success` and `Error` channels.
        pub inline fn run(env: anytype, inputs: *const Input) outcomes.Exit(RootSuccess, E) {
            comptime {
                outcomes.requireEscapable(RootSuccess, "dsl.program.run Success");
                outcomes.requireEscapable(E, "dsl.program.run Error");
            }
            const env_ptr = async_run.resolveEnvPtr(R, env);
            const svc = rt.services(R, env_ptr);
            var active: rt.State = .{ .services = svc };
            if (comptime demand.finalizer_slots == 0 and demand.cleanup_sites == 0 and !effects.hasWorkFramePool(R)) {
                var unused_cleanup = outcomes.CleanupStorage(E).init(null);
                var frame: FrameType = .{};
                return executeWithFrame(&frame, &unused_cleanup, env_ptr, inputs, &active);
            }
            const cleanup_alloc = effects.resolveCleanupAllocator(R, env_ptr, svc);
            var cleanup_storage = outcomes.CleanupStorage(E).init(cleanup_alloc);
            if (effects.workFramePool(R, env_ptr)) |work_pool| {
                var work_res = work_pool.reserve(FrameType) catch {
                    return .{ .die = outcomes.Defect.out_of_memory(diagnostics.allocation_failed) };
                };
                var work_cell: frame_mod.PinnedCell(FrameType) = work_res.initialize(.{});
                defer work_cell.deinit(null);
                return executeWithFrame(work_cell.getPtr(), &cleanup_storage, env_ptr, inputs, &active);
            }
            var frame: FrameType = .{};
            return executeWithFrame(&frame, &cleanup_storage, env_ptr, inputs, &active);
        }

        /// Execute this program over caller-supplied role-separated `mem.RunFrames`,
        /// reserving `Frame` strictly from `FramePool(.work)` and `CleanupStorage(E)`
        /// strictly from `FramePool(.cleanup)`.
        pub fn runFramed(
            env: anytype,
            inputs: *const Input,
            frames: mem.RunFrames,
        ) outcomes.Exit(RootSuccess, E) {
            const env_ptr = async_run.resolveEnvPtr(R, env);
            const svc = rt.services(R, env_ptr);
            var active: rt.State = .{ .services = svc };

            var work_res = frames.work.reserve(FrameType) catch {
                return .{ .die = outcomes.Defect.out_of_memory("work FramePool exhausted in dsl.program.runFramed") };
            };
            var cleanup_res = frames.cleanup.reserve(outcomes.CleanupStorage(E)) catch {
                work_res.abandon();
                return .{ .die = outcomes.Defect.out_of_memory("cleanup FramePool exhausted in dsl.program.runFramed") };
            };

            var work_cell: frame_mod.PinnedCell(FrameType) = work_res.initialize(.{});
            defer work_cell.deinit(null);

            var cleanup_cell = cleanup_res.initialize(
                outcomes.CleanupStorage(E).init(effects.resolveCleanupAllocator(R, env_ptr, svc)),
            );
            defer cleanup_cell.deinit(null);

            return executeWithFrame(work_cell.getPtr(), cleanup_cell.getPtr(), env_ptr, inputs, &active);
        }
    };
}

/// Unbound validated step specification returned by `describe(steps)`.
/// Bind to concrete `(Input, E, R)` via `.bind(Input, E, R)`.
pub fn ProgramSpec(comptime steps: anytype) type {
    comptime validateStepsTuple(steps);
    return struct {
        pub const step_count: usize = steps.len;
        pub const cleanup_sites: usize = countCleanupSites(steps);
        pub const finalizer_slots: usize = countFinalizerSlots(steps);
        pub const scratch_bytes_per_run: usize = countDeclaredScratchBytes(steps);

        /// Bind this step specification to concrete `(Input, E, R)` types,
        /// synthesizing the union-overlapped `OverlappedFrame` and exact `Demand`.
        pub fn bind(
            comptime Input: type,
            comptime E: type,
            comptime R: type,
        ) type {
            return CompiledProgram(Input, E, R, steps);
        }

        /// Compute the exact `OverlappedFrame` type for `(Input, E, R)`.
        pub fn FrameFor(
            comptime Input: type,
            comptime E: type,
            comptime R: type,
        ) type {
            return OverlappedFrame(Input, E, R, steps);
        }

        /// Compute the exact comptime `mem.Demand` for `(Input, E, R)`.
        pub fn demandFor(
            comptime Input: type,
            comptime E: type,
            comptime R: type,
        ) mem_types.Demand {
            return OverlappedFrame(Input, E, R, steps).demand;
        }

        /// Lower this program directly to `Effect(Success, E, R)`.
        pub fn toEffect(
            comptime Input: type,
            comptime E: type,
            comptime R: type,
            inputs: *const Input,
        ) effects.Effect(CompiledProgram(Input, E, R, steps).Success, E, R) {
            return CompiledProgram(Input, E, R, steps).toEffect(inputs);
        }

        /// Execute this program synchronously against `env` and `inputs`.
        pub fn run(
            comptime Input: type,
            comptime E: type,
            comptime R: type,
            env: anytype,
            inputs: *const Input,
        ) outcomes.Exit(CompiledProgram(Input, E, R, steps).Success, E) {
            return CompiledProgram(Input, E, R, steps).run(env, inputs);
        }
    };
}

/// Validate a tuple of typed step descriptors and return a `ProgramSpec`.
pub fn describe(comptime steps: anytype) type {
    return ProgramSpec(steps);
}

/// Validate and immediately bind a tuple of step descriptors to `(Input, E, R)`,
/// returning the `CompiledProgram` with `.demand`, `.Frame`, `.toEffect`, and `.run`.
pub fn compile(
    comptime Input: type,
    comptime E: type,
    comptime R: type,
    comptime steps: anytype,
) type {
    return CompiledProgram(Input, E, R, steps);
}
