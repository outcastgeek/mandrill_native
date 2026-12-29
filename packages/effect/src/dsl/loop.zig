//! Iterative effect loops built directly on `core/effect.zig`'s trampoline.
//!
//! Every combinator (`whileEffect`, `forEach`, `repeatUntil`, `foldWhile`)
//! executes strictly iteratively via `runWithState` / `trampoline.drive` with
//! O(1) call-stack depth, zero recursion stack growth, and zero ambient allocations.

const std = @import("std");
const state = @import("../runtime/state.zig");
const outcomes = @import("../core/outcome.zig");
const effect_mod = @import("../core/effect.zig");
const sink_mod = @import("../core/sink.zig");

/// Loop control decision reused from `core/sink.zig` (`.proceed` / `.stop`).
pub const Control = sink_mod.Control;

fn inferCondMode(
    comptime E: type,
    comptime R: type,
    comptime cond: anytype,
) enum { pure_zero, pure_env, effect_zero, effect_env, effect_value } {
    if (effect_mod.isEffect(@TypeOf(cond))) {
        const C = @TypeOf(cond);
        effect_mod.requireEffect(C, E, R, "dsl.loop.whileEffect.cond");
        if (C.Success != bool) @compileError("dsl.loop.whileEffect cond effect must succeed with bool");
        return .effect_value;
    }
    const info = effect_mod.fnInfo(cond, "dsl.loop.whileEffect.cond");
    if (info.param_types.len == 0) {
        const Out = effect_mod.resultType(cond, &.{}, "dsl.loop.whileEffect.cond");
        if (effect_mod.isEffect(Out)) {
            effect_mod.requireEffect(Out, E, R, "dsl.loop.whileEffect.cond");
            if (Out.Success != bool) @compileError("dsl.loop.whileEffect cond effect must succeed with bool");
            return .effect_zero;
        }
        if (Out != bool) @compileError("dsl.loop.whileEffect cond must return bool or Effect(bool, E, R)");
        return .pure_zero;
    }
    if (info.param_types.len == 1) {
        const Out = effect_mod.unaryResult(cond, *const R, "dsl.loop.whileEffect.cond");
        if (effect_mod.isEffect(Out)) {
            effect_mod.requireEffect(Out, E, R, "dsl.loop.whileEffect.cond");
            if (Out.Success != bool) @compileError("dsl.loop.whileEffect cond effect must succeed with bool");
            return .effect_env;
        }
        if (Out != bool) @compileError("dsl.loop.whileEffect cond must return bool or Effect(bool, E, R)");
        return .pure_env;
    }
    @compileError("dsl.loop.whileEffect cond must be Effect(bool, E, R) or accept () / (*const R)");
}

fn inferBodySpec(comptime body: anytype, comptime op: []const u8) struct {
    EffectType: type,
    mode: enum { effect_value, fn_zero, fn_env },
} {
    const T = @TypeOf(body);
    if (effect_mod.isEffect(T)) {
        return .{ .EffectType = T, .mode = .effect_value };
    }
    const info = effect_mod.fnInfo(body, op);
    if (info.param_types.len == 0) {
        const Out = effect_mod.resultType(body, &.{}, op);
        if (!effect_mod.isEffect(Out)) @compileError(op ++ " body must return Effect(A, E, R)");
        return .{ .EffectType = Out, .mode = .fn_zero };
    }
    if (info.param_types.len == 1) {
        const param = info.param_types[0] orelse @compileError(op ++ " body taking 1 parameter must annotate *const R");
        const p_info = @typeInfo(param);
        if (p_info != .pointer or p_info.pointer.size != .one) {
            @compileError(op ++ " body parameter must be *const R");
        }
        const R = p_info.pointer.child;
        const Out = effect_mod.unaryResult(body, *const R, op);
        if (!effect_mod.isEffect(Out)) @compileError(op ++ " body must return Effect(A, E, R)");
        return .{ .EffectType = Out, .mode = .fn_env };
    }
    @compileError(op ++ " body must be Effect(A, E, R) or accept () / (*const R)");
}

/// Repeatedly evaluate `body` while `cond` yields `true`.
///
/// `cond` may be a pure function (`fn () bool` / `fn (*const R) bool`), an
/// effect factory returning `Effect(bool, E, R)`, or a reusable `Effect(bool, E, R)`.
/// `body` may be a reusable `Effect(void, E, R)` or a factory `fn ()` / `fn (*const R)`.
/// Executes strictly iteratively on the trampoline with zero stack growth.
pub fn whileEffect(
    comptime cond: anytype,
    comptime body: anytype,
) effect_mod.Effect(
    void,
    inferBodySpec(body, "dsl.loop.whileEffect.body").EffectType.Error,
    inferBodySpec(body, "dsl.loop.whileEffect.body").EffectType.Environment,
) {
    const body_spec = comptime inferBodySpec(body, "dsl.loop.whileEffect.body");
    const BodyEff = body_spec.EffectType;
    const E = BodyEff.Error;
    const R = BodyEff.Environment;
    comptime {
        if (BodyEff.Success != void) {
            @compileError("dsl.loop.whileEffect body must succeed with void");
        }
    }
    const cond_mode = comptime inferCondMode(E, R, cond);
    const Out = effect_mod.Effect(void, E, R);

    return .{
        .ready = struct {
            fn evalCond(env: *const R, active: *state.State) outcomes.Exit(bool, E) {
                return switch (comptime cond_mode) {
                    .pure_zero => .{ .success = cond() },
                    .pure_env => .{ .success = cond(env) },
                    .effect_value => cond.borrow().runWithState(env, active),
                    .effect_zero => blk: {
                        var prog = cond();
                        defer prog.deinit();
                        break :blk prog.runWithState(env, active);
                    },
                    .effect_env => blk: {
                        var prog = cond(env);
                        defer prog.deinit();
                        break :blk prog.runWithState(env, active);
                    },
                };
            }

            fn ready(env: *const R, _: Out.Value, active: *state.State) outcomes.Exit(void, E) {
                while (true) {
                    if (active.cancelled()) return .interrupted;

                    const cond_exit = evalCond(env, active);
                    switch (cond_exit) {
                        .success => |keep_going| {
                            if (!keep_going) return .{ .success = {} };
                        },
                        else => return effect_mod.recastFailureExit(void, E, cond_exit),
                    }

                    if (active.cancelled()) return .interrupted;

                    const step_exit = switch (comptime body_spec.mode) {
                        .effect_value => body.borrow().runWithState(env, active),
                        .fn_zero => blk: {
                            var prog = body();
                            defer prog.deinit();
                            break :blk prog.runWithState(env, active);
                        },
                        .fn_env => blk: {
                            var prog = body(env);
                            defer prog.deinit();
                            break :blk prog.runWithState(env, active);
                        },
                    };
                    switch (step_exit) {
                        .success => {},
                        else => return step_exit,
                    }
                }
            }
        }.ready,
    };
}

/// Sequentially execute `f(item)` or `f(item, env)` for every element in `items`
/// on the iterative trampoline, discarding each success payload with zero heap
/// allocation and zero recursion stack growth.
pub fn forEach(
    comptime E: type,
    comptime R: type,
    comptime Item: type,
    items: []const Item,
    comptime f: anytype,
) effect_mod.Effect(void, E, R) {
    const ElemEff = comptime effect_mod.continuationResult(f, Item, R, "dsl.loop.forEach");
    comptime effect_mod.requireEffect(ElemEff, E, R, "dsl.loop.forEach");
    const Out = effect_mod.Effect(void, E, R);

    return .{
        .value = .{
            .sequence = .{
                .items = @ptrCast(items.ptr),
                .len = items.len,
            },
        },
        .ready = struct {
            fn ready(env: *const R, stored: Out.Value, active: *state.State) outcomes.Exit(void, E) {
                const seq = stored.sequence;
                if (seq.len == 0) return .{ .success = {} };
                const slice_ptr: [*]const Item = @ptrCast(@alignCast(seq.items));
                const input_items = slice_ptr[0..seq.len];
                for (input_items) |item| {
                    if (active.cancelled()) return .interrupted;
                    var prog = effect_mod.callContinuation(f, item, env);
                    defer prog.deinit();
                    var step_exit = prog.runWithState(env, active);
                    switch (step_exit) {
                        .success => |*val| outcomes.discardPayload(val),
                        else => return effect_mod.recastFailureExit(void, E, step_exit),
                    }
                }
                return .{ .success = {} };
            }
        }.ready,
    };
}

fn inferPredicateMode(
    comptime A: type,
    comptime R: type,
    comptime predicate: anytype,
) struct { pass_ptr: bool, has_env: bool } {
    const info = effect_mod.fnInfo(predicate, "dsl.loop.repeatUntil.predicate");
    if (info.param_types.len != 1 and info.param_types.len != 2) {
        @compileError("dsl.loop.repeatUntil predicate must accept (A [, *const R]) or (*const A [, *const R])");
    }
    const pass_ptr = info.param_types[0] != null and info.param_types[0].? == *const A;
    const Input = if (pass_ptr) *const A else A;
    const has_env = info.param_types.len == 2;
    const Out = if (has_env)
        effect_mod.resultType(predicate, &.{ Input, *const R }, "dsl.loop.repeatUntil.predicate")
    else
        effect_mod.unaryResult(predicate, Input, "dsl.loop.repeatUntil.predicate");
    if (Out != bool) {
        @compileError("dsl.loop.repeatUntil predicate must return bool");
    }
    return .{ .pass_ptr = pass_ptr, .has_env = has_env };
}

/// Repeatedly execute `body` until `predicate(value)` returns `true`, returning
/// the matching value `A`. Non-matching owned payloads are discarded immediately.
///
/// Runs strictly iteratively on the trampoline with zero stack growth and zero
/// heap allocation.
pub fn repeatUntil(
    comptime body: anytype,
    comptime predicate: anytype,
) inferBodySpec(body, "dsl.loop.repeatUntil.body").EffectType {
    const body_spec = comptime inferBodySpec(body, "dsl.loop.repeatUntil.body");
    const BodyEff = body_spec.EffectType;
    const A = BodyEff.Success;
    const E = BodyEff.Error;
    const R = BodyEff.Environment;
    const pred_mode = comptime inferPredicateMode(A, R, predicate);

    return .{
        .ready = struct {
            fn matches(val_ptr: *const A, env: *const R) bool {
                return if (comptime pred_mode.has_env)
                    (if (comptime pred_mode.pass_ptr) predicate(val_ptr, env) else predicate(val_ptr.*, env))
                else
                    (if (comptime pred_mode.pass_ptr) predicate(val_ptr) else predicate(val_ptr.*));
            }

            fn ready(env: *const R, _: BodyEff.Value, active: *state.State) outcomes.Exit(A, E) {
                while (true) {
                    if (active.cancelled()) return .interrupted;

                    var attempt = switch (comptime body_spec.mode) {
                        .effect_value => body.borrow().runWithState(env, active),
                        .fn_zero => blk: {
                            var prog = body();
                            defer prog.deinit();
                            break :blk prog.runWithState(env, active);
                        },
                        .fn_env => blk: {
                            var prog = body(env);
                            defer prog.deinit();
                            break :blk prog.runWithState(env, active);
                        },
                    };

                    switch (attempt) {
                        .success => |*val| {
                            if (matches(val, env)) {
                                return attempt;
                            }
                            outcomes.discardPayload(val);
                        },
                        else => return attempt,
                    }
                }
            }
        }.ready,
    };
}

fn inferFoldStepMode(
    comptime S: type,
    comptime E: type,
    comptime R: type,
    comptime step: anytype,
) struct { has_env: bool, effectful: bool } {
    const info = effect_mod.fnInfo(step, "dsl.loop.foldWhile.step");
    if (info.param_types.len != 1 and info.param_types.len != 2) {
        @compileError("dsl.loop.foldWhile step must accept (*State) or (*State, *const R)");
    }
    const has_env = info.param_types.len == 2;
    const Out = if (has_env)
        effect_mod.resultType(step, &.{ *S, *const R }, "dsl.loop.foldWhile.step")
    else
        effect_mod.unaryResult(step, *S, "dsl.loop.foldWhile.step");

    if (Out == Control) {
        return .{ .has_env = has_env, .effectful = false };
    }
    if (effect_mod.isEffect(Out)) {
        effect_mod.requireEffect(Out, E, R, "dsl.loop.foldWhile.step");
        if (Out.Success != Control) {
            @compileError("dsl.loop.foldWhile step effect must succeed with loop.Control");
        }
        return .{ .has_env = has_env, .effectful = true };
    }
    @compileError("dsl.loop.foldWhile step must return loop.Control or Effect(loop.Control, E, R)");
}

/// Stateful iterative loop seeded from `initial.*`.
///
/// Repeatedly invokes `step(&acc [, env])` until it returns `Control.stop`,
/// then returns the final `acc`. Executes strictly iteratively on the trampoline
/// with zero recursion stack growth and cleans up `acc` on failure or cancellation.
pub fn foldWhile(
    comptime S: type,
    comptime E: type,
    comptime R: type,
    initial: *const S,
    comptime step: anytype,
) effect_mod.Effect(S, E, R) {
    const mode = comptime inferFoldStepMode(S, E, R, step);
    const Out = effect_mod.Effect(S, E, R);

    return .{
        .value = .{ .borrowed = @ptrCast(initial) },
        .ready = struct {
            fn ready(env: *const R, stored: Out.Value, active: *state.State) outcomes.Exit(S, E) {
                const seed: *const S = @ptrCast(@alignCast(stored.borrowed));
                var acc = outcomes.clonePayload(seed.*) catch {
                    return .{ .die = outcomes.Defect.out_of_memory("dsl.loop.foldWhile failed to clone initial state") };
                };

                while (true) {
                    if (active.cancelled()) {
                        outcomes.discardPayload(&acc);
                        return .interrupted;
                    }

                    const raw = if (comptime mode.has_env) step(&acc, env) else step(&acc);
                    const ctrl_exit: outcomes.Exit(Control, E) = if (comptime mode.effectful) blk: {
                        var prog = raw;
                        defer prog.deinit();
                        break :blk prog.runWithState(env, active);
                    } else .{ .success = raw };

                    switch (ctrl_exit) {
                        .success => |ctrl| {
                            if (ctrl == .stop) return .{ .success = acc };
                        },
                        else => {
                            outcomes.discardPayload(&acc);
                            return effect_mod.recastFailureExit(S, E, ctrl_exit);
                        },
                    }
                }
            }
        }.ready,
    };
}
