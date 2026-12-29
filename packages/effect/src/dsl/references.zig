//! Inferred Ref operations use the canonical domain-tagged `primitives/refs.zig`
//! mutex, state, and `core/scope.zig` authorities backed strictly by `R.memory`.
const std = @import("std");
const effects = @import("../core/effect.zig");
const refs = @import("../primitives/refs.zig");
const scopes = @import("../core/scope.zig");
const core_resources = @import("../core/resources.zig");
const outcomes = @import("../core/outcome.zig");
const cancel = @import("../core/cancellation.zig");
const rt = @import("../runtime/state.zig");
const native_op = @import("../runtime/native_operation.zig");
const diagnostics = @import("../runtime/diagnostics.zig");
const inference = @import("inference.zig");
const roles = @import("roles.zig");
const ownership = @import("ownership.zig");
const dsl_resources = @import("resources.zig");

fn StateOf(comptime P: type) type {
    if (@typeInfo(P) != .pointer or @typeInfo(P).pointer.size != .one or @typeInfo(P).pointer.attrs.@"const") @compileError("Ref operation requires a mutable borrowed Ref pointer");
    const Core = @typeInfo(P).pointer.child;
    if (@typeInfo(Core) != .@"struct" or !@hasField(Core, "value") or !@hasDecl(Core, "io_domain")) @compileError("Ref operation requires the canonical domain-tagged Ref authority");
    const A = @FieldType(Core, "value");
    if (ownership.containsOwned(A)) @compileError("Ref state must contain borrowed handles or ordinary copyable values");
    if (Core != refs.Ref(A, Core.io_domain)) @compileError("Ref operation rejects forged Ref evidence");
    return A;
}

fn RefDomainOf(comptime P: type) @import("../io/types.zig").IoDomainId {
    return @typeInfo(P).pointer.child.io_domain;
}

fn ScopeError(comptime P: type) type {
    if (@typeInfo(P) != .pointer or @typeInfo(P).pointer.size != .one or @typeInfo(P).pointer.attrs.@"const") @compileError("Ref.make requires a mutable Scope owner");
    const Scope = @typeInfo(P).pointer.child;
    if (@typeInfo(Scope) != .@"struct" or !@hasDecl(Scope, "io_domain") or !@hasDecl(Scope, "Error")) @compileError("Ref.make requires the canonical core.scope.Scope authority");
    if (Scope != scopes.Scope(Scope.Error, Scope.io_domain)) @compileError("Ref.make rejects forged Scope evidence");
    return Scope.Error;
}

/// A native result/replacement record. Generated ownership covers result
/// members; the synchronized replacement remains copyable Ref state.
pub fn Change(comptime A: type, comptime B: type) type {
    if (ownership.containsOwned(A)) @compileError("Ref replacement must be copyable state");
    return struct {
        pub const effect_owned_payload = ownership.containsOwned(B);
        result: B,
        value: A,
        pub fn deinit(self: *@This()) void {
            ownership.discard(&self.result);
        }
        pub fn clone(self: *const @This()) error{OutOfMemory}!@This() {
            return .{ .result = try ownership.cloneValue(self.result), .value = self.value };
        }
    };
}
pub fn change(result: anytype, value: anytype) Change(@TypeOf(value), @TypeOf(result)) {
    return .{ .result = result, .value = value };
}

fn Result(comptime C: type, comptime A: type) type {
    if (inference.isEffect(C) or inference.isExit(C) or @typeInfo(C) != .@"struct" or !@hasField(C, "result") or !@hasField(C, "value")) @compileError("Ref transition requires a native result/value record; use modifyEffect for an Effect result");
    if (@typeInfo(C).@"struct".field_names.len != 2 or @FieldType(C, "value") != A) @compileError("Ref transition must return result and a replacement matching its state type");
    const B = @FieldType(C, "result");
    ownership.validate(B);
    const declares_owned = ownership.declaresOwned(C);
    if (declares_owned and C != Change(A, B)) @compileError("Ref transition owning records require the generated RefChange contract");
    return B;
}

fn InitialState(comptime T: type, comptime E: type, comptime R: type, comptime supplied: anytype) type {
    roles.validate(roles.recordType(supplied), "Ref.make", &.{"initialize"}, &.{});
    const Initial = inference.result(roles.get("initialize", supplied), &.{ *const T, *const R }, "Ref.initialize");
    const effectful = inference.isEffect(Initial);
    const outcome = inference.isExit(Initial);
    const A = if (effectful or outcome) Initial.Success else Initial;
    if (@typeInfo(A) == .error_union) @compileError("Ref.initialize native errors need an explicit Effect mapper");
    if (effectful and (Initial.Error != E or Initial.Environment != R)) @compileError("Ref.initialize Effect must match scope E and current R");
    if (outcome and Initial.Error != E) @compileError("Ref.initialize Exit must match scope E");
    if (ownership.containsOwned(A)) @compileError("Ref state must contain borrowed handles or ordinary copyable values");
    return A;
}

pub fn make(
    env: anytype,
    scope: anytype,
    capture: anytype,
    comptime supplied: anytype,
) effects.Effect(
    *refs.Ref(
        InitialState(@TypeOf(capture), ScopeError(@TypeOf(scope)), @typeInfo(@TypeOf(env)).pointer.child, supplied),
        core_resources.scopeDomainFor(@typeInfo(@TypeOf(env)).pointer.child),
    ),
    ScopeError(@TypeOf(scope)),
    @typeInfo(@TypeOf(env)).pointer.child,
) {
    const T = @TypeOf(capture);
    const E = ScopeError(@TypeOf(scope));
    const R = @typeInfo(@TypeOf(env)).pointer.child;
    const domain = comptime core_resources.scopeDomainFor(R);
    const A = InitialState(T, E, R, supplied);
    const Core = refs.Ref(A, domain);
    const Acquire = effects.Effect(*Core, E, R);
    const Initial = inference.result(roles.get("initialize", supplied), &.{ *const T, *const R }, "Ref.initialize");
    const Adapter = struct {
        fn allocate(current: *const R, value: A, active_services: rt.Services) outcomes.Exit(*Core, E) {
            const alloc = effects.resolveWorkAllocator(R, current, active_services) orelse
                return .{ .die = outcomes.Defect.init(.invalid_configuration, diagnostics.missing_runtime_storage) };
            const io = active_services.io orelse rt.services(R, current).io orelse
                return .{ .die = outcomes.Defect.init(.provider_unavailable, diagnostics.provider_unavailable) };
            const core = alloc.create(Core) catch return .{ .die = outcomes.Defect.out_of_memory(diagnostics.allocation_failed) };
            core.* = Core.init(io, value);
            return .{ .success = core };
        }
        fn acquire(stored: *const T, current: *const R) Acquire {
            if (comptime inference.isEffect(Initial)) {
                var initialized = roles.get("initialize", supplied)(stored, current);
                return initialized.flatMapOwned(current, *Core, struct {
                    fn next(value: A, execution_env: *const R) Acquire {
                        return Acquire.fromOwned(execution_env, value, struct {
                            fn create(snapshot: *const A, selected: *const R) outcomes.Exit(*Core, E) {
                                return allocate(selected, snapshot.*, rt.services(R, selected));
                            }
                        }.create);
                    }
                }.next);
            } else return Acquire.fromBorrowed(T, stored, struct {
                fn create(inputs: *const T, selected: *const R) outcomes.Exit(*Core, E) {
                    const initialized = roles.get("initialize", supplied)(inputs, selected);
                    if (comptime inference.isExit(Initial)) {
                        if (initialized != .success) return effects.recastFailureExit(*Core, E, initialized);
                        return allocate(selected, initialized.success, rt.services(R, selected));
                    } else return allocate(selected, initialized, rt.services(R, selected));
                }
            }.create);
        }
        fn release(_: *const T, core: *Core, _: *const R) effects.Effect(void, E, R) {
            return effects.Effect(void, E, R).fromBorrowed(Core, core, struct {
                fn dispose(value: *const Core, selected: *const R) outcomes.Exit(void, E) {
                    const alloc = effects.resolveWorkAllocator(R, selected, rt.services(R, selected)) orelse
                        return .{ .die = outcomes.Defect.init(.invalid_configuration, diagnostics.missing_runtime_storage) };
                    alloc.destroy(@constCast(value));
                    return .{ .success = {} };
                }
            }.dispose);
        }
    };
    return dsl_resources.acquire(env, scope, capture, .{ .acquire = Adapter.acquire, .release = Adapter.release });
}

pub fn get(comptime E: type, comptime R: type, reference: anytype) effects.Effect(StateOf(@TypeOf(reference)), E, R) {
    const A = StateOf(@TypeOf(reference));
    const Core = refs.Ref(A, RefDomainOf(@TypeOf(reference)));
    const Out = effects.Effect(A, E, R);
    return Out.fromBorrowed(Core, reference, struct {
        fn read(value: *const Core, _: *const R) outcomes.Exit(A, E) {
            return .{ .success = @constCast(value).get() };
        }
    }.read);
}

fn NativeChange(comptime A: type, comptime R: type, comptime supplied: anytype) type {
    roles.validate(roles.recordType(supplied), "Ref.modify", &.{"run"}, &.{});
    const C = inference.continuation(roles.get("run", supplied), A, R, "Ref.modify.run");
    _ = Result(C, A);
    return C;
}

pub fn modify(
    comptime E: type,
    comptime R: type,
    reference: anytype,
    comptime supplied: anytype,
) effects.Effect(ownership.Moved(Result(NativeChange(StateOf(@TypeOf(reference)), R, supplied), StateOf(@TypeOf(reference)))), E, R) {
    const A = StateOf(@TypeOf(reference));
    const Core = refs.Ref(A, RefDomainOf(@TypeOf(reference)));
    const C = NativeChange(A, R, supplied);
    const Out = effects.Effect(ownership.Moved(Result(C, A)), E, R);
    const ModifyOut = struct { result: Result(C, A), replacement: A };
    return Out.fromBorrowed(Core, reference, struct {
        fn update(env: *const R, value: A) ModifyOut {
            const next = inference.call(roles.get("run", supplied), value, env);
            return .{ .result = next.result, .replacement = next.value };
        }
        fn run(value: *const Core, current: *const R) outcomes.Exit(Out.Success, E) {
            return .{ .success = ownership.move(@constCast(value).modify(current, update)) };
        }
    }.run);
}

fn CapturedChange(comptime A: type, comptime T: type, comptime R: type, comptime supplied: anytype) type {
    roles.validate(roles.recordType(supplied), "Ref.modifyCaptured", &.{"run"}, &.{});
    const C = inference.result(roles.get("run", supplied), &.{ *const T, A, *const R }, "Ref.modifyCaptured.run");
    _ = Result(C, A);
    return C;
}

pub fn modifyCaptured(
    comptime E: type,
    env: anytype,
    reference: anytype,
    capture: anytype,
    comptime supplied: anytype,
) effects.Effect(
    ownership.Moved(Result(CapturedChange(StateOf(@TypeOf(reference)), @TypeOf(capture), @typeInfo(@TypeOf(env)).pointer.child, supplied), StateOf(@TypeOf(reference)))),
    E,
    @typeInfo(@TypeOf(env)).pointer.child,
) {
    const T = @TypeOf(capture);
    const A = StateOf(@TypeOf(reference));
    const R = @typeInfo(@TypeOf(env)).pointer.child;
    const C = CapturedChange(A, T, R, supplied);
    const Out = effects.Effect(ownership.Moved(Result(C, A)), E, R);
    const Stored = struct { reference: @TypeOf(reference), inputs: T };
    const ModifyOut = struct { result: Result(C, A), replacement: A };
    const Ctx = struct { inputs: *const T, env: *const R };
    return Out.fromOwned(env, Stored{ .reference = reference, .inputs = capture }, struct {
        fn update(ctx: Ctx, value: A) ModifyOut {
            const next = roles.get("run", supplied)(ctx.inputs, value, ctx.env);
            return .{ .result = next.result, .replacement = next.value };
        }
        fn run(stored: *const Stored, current: *const R) outcomes.Exit(Out.Success, E) {
            const ctx: Ctx = .{ .inputs = &stored.inputs, .env = current };
            return .{ .success = ownership.move(stored.reference.modify(ctx, update)) };
        }
    }.run);
}

fn EffectChange(comptime A: type, comptime T: type, comptime R: type, comptime supplied: anytype) type {
    roles.validate(roles.recordType(supplied), "Ref.modifyEffect", &.{"run"}, &.{});
    const P = inference.result(roles.get("run", supplied), &.{ *const T, A, *const R }, "Ref.modifyEffect.run");
    inference.requireEffect(P, "Ref.modifyEffect.run");
    if (P.Environment != R) @compileError("Ref.modifyEffect environment mismatch; use an explicit projection");
    const B = Result(P.Success, A);
    if (ownership.containsOwned(B) and P.Success != Change(A, B)) @compileError("Ref.modifyEffect owning transition results require canonical RefChange(A,B) before composition");
    return P;
}

pub fn modifyEffect(
    env: anytype,
    reference: anytype,
    capture: anytype,
    comptime supplied: anytype,
) effects.Effect(
    ownership.Moved(Result(EffectChange(StateOf(@TypeOf(reference)), @TypeOf(capture), @typeInfo(@TypeOf(env)).pointer.child, supplied).Success, StateOf(@TypeOf(reference)))),
    EffectChange(StateOf(@TypeOf(reference)), @TypeOf(capture), @typeInfo(@TypeOf(env)).pointer.child, supplied).Error,
    @typeInfo(@TypeOf(env)).pointer.child,
) {
    const T = @TypeOf(capture);
    const A = StateOf(@TypeOf(reference));
    const R = @typeInfo(@TypeOf(env)).pointer.child;
    const Core = refs.Ref(A, RefDomainOf(@TypeOf(reference)));
    const Body = EffectChange(A, T, R, supplied);
    const C = Body.Success;
    const E = Body.Error;
    const Out = effects.Effect(ownership.Moved(Result(C, A)), E, R);
    const Stored = struct { reference: *Core, inputs: T };

    return Out.fromOwnedCancellable(env, Stored{ .reference = reference, .inputs = capture }, struct {
        fn lockWorker(core: *Core, tok: ?*const cancel.Cancellation) outcomes.Exit(void, E) {
            if (tok) |cancellation| if (cancellation.isRequested()) return .interrupted;
            core.mutex.lock(core.io) catch return .interrupted;
            return .{ .success = {} };
        }
        fn run(stored: *const Stored, current: *const R, branch_tok: ?*const cancel.Cancellation) outcomes.Exit(Out.Success, E) {
            var state: rt.State = .{ .services = rt.services(R, current), .branch_cancellation = branch_tok };
            const tok = effects.activeCancellation(&state);
            var op = native_op.NativeOperation(void, E).start(stored.reference.io, lockWorker, .{ stored.reference, tok });
            defer op.deinit();
            if (tok) |active_tok| op.attachCancellation(active_tok);
            const acquired = op.await();
            if (acquired != .success) return effects.recastFailureExit(Out.Success, E, acquired);
            defer stored.reference.mutex.unlock(stored.reference.io);

            if (state.cancelled()) return .interrupted;
            var program = roles.get("run", supplied)(&stored.inputs, stored.reference.value, current);
            defer program.deinit();
            const result = program.runWithState(current, &state);
            if (result != .success) return effects.recastFailureExit(Out.Success, E, result);
            var next = result.success;
            if (state.cancelled()) {
                ownership.discard(&next.result);
                return .interrupted;
            }
            stored.reference.value = next.value;
            return .{ .success = ownership.move(next.result) };
        }
    }.run);
}
