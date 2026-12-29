//! Typed stream consumers (`Sink`) and inferred stateful pull folds (`fold`)
//! over budgeted `FramePool(.work)` / `FramePool(.cleanup)` frames with early
//! stop (`Control.stop`) and strict cleanup-failure preservation.

const std = @import("std");
const mem = @import("../memory/memory.zig");
const frame_mod = @import("../memory/frame.zig");
const state = @import("../runtime/state.zig");
const outcomes = @import("outcome.zig");
const effect_mod = @import("effect.zig");
const stream_mod = @import("stream.zig");
const async_run = @import("async_run.zig");

/// Control decision returned by a `fold` step to continue or stop early.
pub const Control = enum {
    proceed,
    stop,
};

/// Typed stream consumer that executes an effectful callback for each element.
pub fn Sink(comptime A: type, comptime E: type, comptime R: type) type {
    return struct {
        const Self = @This();

        pub const Item = A;
        pub const Error = E;
        pub const Environment = R;

        consume: *const fn (A, *const R) effect_mod.Effect(void, E, R),

        /// Construct a `Sink` running `consume(item, env)` for each stream item.
        pub fn init(comptime consume: fn (A, *const R) effect_mod.Effect(void, E, R)) Self {
            return .{ .consume = consume };
        }

        /// Consume `source` completely through this sink.
        pub fn run(comptime self: Self, source: *const stream_mod.Stream(A, E, R)) effect_mod.Effect(void, E, R) {
            return source.runForEach(self.consume);
        }
    };
}

fn unwrapStreamType(comptime T: type) type {
    return switch (@typeInfo(T)) {
        .pointer => |p| if (p.size == .one) p.child else @compileError("expected Stream or *const Stream, got " ++ @typeName(T)),
        else => T,
    };
}

fn requireStreamType(comptime S: type) void {
    comptime {
        if (@typeInfo(S) != .@"struct" or !@hasDecl(S, "Item") or !@hasDecl(S, "Error") or !@hasDecl(S, "Environment")) {
            @compileError("fold expected Stream(A, E, R), got " ++ @typeName(S));
        }
        if (S != stream_mod.Stream(S.Item, S.Error, S.Environment)) {
            @compileError("fold expected Stream(A, E, R), got " ++ @typeName(S));
        }
    }
}

fn validateFoldSpec(comptime spec: anytype) void {
    comptime {
        const T = @TypeOf(spec);
        if (@typeInfo(T) != .@"struct") {
            @compileError("sink.fold expects a struct literal .{ .initialize = ..., .step = ..., .finish = ... }");
        }
        if (!@hasField(T, "initialize")) @compileError("sink.fold requires .initialize");
        if (!@hasField(T, "step")) @compileError("sink.fold requires .step");
        if (!@hasField(T, "finish")) @compileError("sink.fold requires .finish");
    }
}

fn inferInitReturn(comptime init_fn: anytype, comptime R: type) type {
    const info = effect_mod.fnInfo(init_fn, "fold.initialize");
    return switch (info.param_types.len) {
        0 => effect_mod.resultType(init_fn, &.{}, "fold.initialize"),
        1 => effect_mod.resultType(init_fn, &.{*const R}, "fold.initialize"),
        else => @compileError("fold.initialize must accept () or (*const R)"),
    };
}

fn inferStateType(comptime Source: type, comptime spec: anytype) type {
    const Raw = inferInitReturn(spec.initialize, Source.Environment);
    if (comptime effect_mod.isEffect(Raw)) {
        effect_mod.requireEffect(Raw, Source.Error, Source.Environment, "fold.initialize");
        return Raw.Success;
    }
    return Raw;
}

fn inferFinishReturn(comptime finish_fn: anytype, comptime S: type, comptime R: type) type {
    const info = effect_mod.fnInfo(finish_fn, "fold.finish");
    return switch (info.param_types.len) {
        1 => effect_mod.resultType(finish_fn, &.{*S}, "fold.finish"),
        2 => effect_mod.resultType(finish_fn, &.{ *S, *const R }, "fold.finish"),
        else => @compileError("fold.finish must accept (*State) or (*State, *const R)"),
    };
}

fn inferOutputSuccess(comptime Source: type, comptime spec: anytype) type {
    const S = inferStateType(Source, spec);
    const Raw = inferFinishReturn(spec.finish, S, Source.Environment);
    if (comptime effect_mod.isEffect(Raw)) {
        effect_mod.requireEffect(Raw, Source.Error, Source.Environment, "fold.finish");
        return Raw.Success;
    }
    return Raw;
}

fn invokeInitialize(
    comptime Source: type,
    comptime spec: anytype,
    env: *const Source.Environment,
    active: *state.State,
) outcomes.Exit(inferStateType(Source, spec), Source.Error) {
    const R = Source.Environment;
    const S = inferStateType(Source, spec);
    const Raw = inferInitReturn(spec.initialize, R);
    const arity = comptime effect_mod.fnInfo(spec.initialize, "fold.initialize").param_types.len;

    const raw_val = if (comptime arity == 0)
        spec.initialize()
    else
        spec.initialize(env);

    if (comptime effect_mod.isEffect(Raw)) {
        return async_run.executeEffect(Raw, raw_val, env, active);
    }
    return .{ .success = @as(S, raw_val) };
}

fn invokeStep(
    comptime Source: type,
    comptime spec: anytype,
    acc: *inferStateType(Source, spec),
    item: *const Source.Item,
    env: *const Source.Environment,
    active: *state.State,
) outcomes.Exit(Control, Source.Error) {
    const A = Source.Item;
    const E = Source.Error;
    const R = Source.Environment;
    const info = comptime effect_mod.fnInfo(spec.step, "fold.step");

    const pass_ptr = comptime blk: {
        if (info.param_types.len < 2) {
            @compileError("fold.step must accept (*State, Item [, *const R]) or (*State, *const Item [, *const R])");
        }
        const second = info.param_types[1];
        if (second != null and second.? == *const A) break :blk true;
        break :blk false;
    };

    const raw_val = if (comptime info.param_types.len == 2)
        (if (comptime pass_ptr) spec.step(acc, item) else spec.step(acc, item.*))
    else if (comptime info.param_types.len == 3)
        (if (comptime pass_ptr) spec.step(acc, item, env) else spec.step(acc, item.*, env))
    else
        @compileError("fold.step must accept 2 or 3 parameters");

    const Raw = @TypeOf(raw_val);
    if (comptime Raw == Control) {
        return .{ .success = raw_val };
    }
    if (comptime effect_mod.isEffect(Raw)) {
        comptime {
            effect_mod.requireEffect(Raw, E, R, "fold.step");
            if (Raw.Success != Control) {
                @compileError("fold.step effect must succeed with sink.Control");
            }
        }
        return async_run.executeEffect(Raw, raw_val, env, active);
    }
    @compileError("fold.step must return sink.Control or Effect(sink.Control, E, R)");
}

fn invokeFinish(
    comptime Source: type,
    comptime spec: anytype,
    acc: *inferStateType(Source, spec),
    env: *const Source.Environment,
    active: *state.State,
) outcomes.Exit(inferOutputSuccess(Source, spec), Source.Error) {
    const R = Source.Environment;
    const S = inferStateType(Source, spec);
    const B = inferOutputSuccess(Source, spec);
    const Raw = inferFinishReturn(spec.finish, S, R);
    const arity = comptime effect_mod.fnInfo(spec.finish, "fold.finish").param_types.len;

    const raw_val = if (comptime arity == 1)
        spec.finish(acc)
    else
        spec.finish(acc, env);

    if (comptime effect_mod.isEffect(Raw)) {
        return async_run.executeEffect(Raw, raw_val, env, active);
    }
    return .{ .success = @as(B, raw_val) };
}

fn invokeCleanup(
    comptime Source: type,
    comptime spec: anytype,
    acc: *inferStateType(Source, spec),
    env: *const Source.Environment,
    active: *state.State,
    cleanup_storage: *outcomes.CleanupStorage(Source.Error),
) void {
    const SpecT = @TypeOf(spec);
    if (!comptime @hasField(SpecT, "cleanup")) {
        outcomes.discardPayload(acc);
        return;
    }

    const E = Source.Error;
    const R = Source.Environment;
    const info = comptime effect_mod.fnInfo(spec.cleanup, "fold.cleanup");

    // Protect cleanup execution from cooperative interruption so finalizers complete.
    const prev_protection = active.protection;
    active.protection += 1;
    defer active.protection = prev_protection;

    const raw_val = switch (comptime info.param_types.len) {
        1 => spec.cleanup(acc),
        2 => spec.cleanup(acc, env),
        else => @compileError("fold.cleanup must accept (*State) or (*State, *const R)"),
    };

    const Raw = @TypeOf(raw_val);
    if (comptime Raw == void) {
        return;
    }
    if (comptime effect_mod.isEffect(Raw)) {
        comptime {
            effect_mod.requireEffect(Raw, E, R, "fold.cleanup");
            if (Raw.Success != void) {
                @compileError("fold.cleanup effect must succeed with void");
            }
        }
        var exit_val = async_run.executeEffect(Raw, raw_val, env, active);
        cleanup_storage.appendExit(void, &exit_val);
        return;
    }
    @compileError("fold.cleanup must return void or Effect(void, E, R)");
}

fn executeFoldLoop(
    comptime Source: type,
    comptime spec: anytype,
    source_ptr: *const Source,
    env: *const Source.Environment,
    active: *state.State,
    acc: *inferStateType(Source, spec),
    cleanup_storage: *outcomes.CleanupStorage(Source.Error),
) outcomes.Exit(inferOutputSuccess(Source, spec), Source.Error) {
    const E = Source.Error;
    const B = inferOutputSuccess(Source, spec);

    const open_exit = source_ptr.openDirect(env, active);
    var reader = switch (open_exit) {
        .success => |r| r,
        else => return effect_mod.recastFailureExit(B, E, open_exit),
    };
    defer reader.deinit();

    const init_exit = invokeInitialize(Source, spec, env, active);
    switch (init_exit) {
        .success => |initial_state| {
            acc.* = initial_state;
        },
        else => return effect_mod.recastFailureExit(B, E, init_exit),
    }

    var primary_exit: outcomes.Exit(B, E) = .interrupted;
    var should_finish = true;

    pull_loop: while (true) {
        if (active.cancelled()) {
            primary_exit = .interrupted;
            should_finish = false;
            break :pull_loop;
        }

        var pull_exit = reader.pullDirect(env, active);
        switch (pull_exit) {
            .success => |*chunk| {
                defer chunk.deinit();
                if (chunk.isEnd()) {
                    break :pull_loop;
                }

                for (chunk.slice()) |*item| {
                    if (active.cancelled()) {
                        primary_exit = .interrupted;
                        should_finish = false;
                        break :pull_loop;
                    }
                    const step_exit = invokeStep(Source, spec, acc, item, env, active);
                    switch (step_exit) {
                        .success => |ctrl| {
                            if (ctrl == .stop) {
                                break :pull_loop;
                            }
                        },
                        else => {
                            primary_exit = effect_mod.recastFailureExit(B, E, step_exit);
                            should_finish = false;
                            break :pull_loop;
                        },
                    }
                }
            },
            else => {
                primary_exit = effect_mod.recastFailureExit(B, E, pull_exit);
                should_finish = false;
                break :pull_loop;
            },
        }
    }

    if (should_finish) {
        primary_exit = invokeFinish(Source, spec, acc, env, active);
    }

    // Run cleanup unconditionally (on normal end, early stop, failure, defect, or cancellation)
    // and preserve any cleanup failures on the returned Exit.
    invokeCleanup(Source, spec, acc, env, active, cleanup_storage);
    return async_run.mergeCleanupIntoExit(B, E, primary_exit, cleanup_storage);
}

/// Construct a comptime-inferred stateful pull fold from
/// `.{ .initialize = ..., .step = ..., .finish = ... [, .cleanup = ...] }`.
pub fn fold(comptime spec: anytype) Fold(spec) {
    comptime validateFoldSpec(spec);
    return .{};
}

/// Comptime-specialized stateful fold builder returned by `sink.fold(spec)`.
pub fn Fold(comptime spec: anytype) type {
    comptime validateFoldSpec(spec);

    return struct {
        const Self = @This();

        /// Return the lazy `Effect(B, E, R)` that folds `source` into its finished value.
        ///
        /// If `R` supplies `frames: mem.RunFrames` (or `work_frames` / `cleanup_frames`),
        /// the fold state and cleanup accumulator are placed in those budgeted frames.
        pub fn run(
            _: Self,
            source: anytype,
        ) effect_mod.Effect(
            inferOutputSuccess(unwrapStreamType(@TypeOf(source)), spec),
            unwrapStreamType(@TypeOf(source)).Error,
            unwrapStreamType(@TypeOf(source)).Environment,
        ) {
            const Source = comptime unwrapStreamType(@TypeOf(source));
            comptime requireStreamType(Source);

            const E = Source.Error;
            const R = Source.Environment;
            const S = comptime inferStateType(Source, spec);
            const B = comptime inferOutputSuccess(Source, spec);

            const source_ptr: *const Source = switch (@typeInfo(@TypeOf(source))) {
                .pointer => source,
                else => @compileError("Fold.run expects *const Stream(A, E, R) so the borrowed stream outlives lazy construction"),
            };

            return .{
                .value = .{ .borrowed = @ptrCast(source_ptr) },
                .ready = struct {
                    fn ready(
                        env: *const R,
                        stored: effect_mod.Effect(B, E, R).Value,
                        active: *state.State,
                    ) outcomes.Exit(B, E) {
                        const s_ptr: *const Source = @ptrCast(@alignCast(stored.borrowed));
                        const cleanup_alloc = effect_mod.resolveCleanupAllocator(R, env, active.services);

                        if (effect_mod.workFramePool(R, env)) |work_pool| {
                            var work_res = work_pool.reserve(S) catch {
                                return .{ .die = outcomes.Defect.out_of_memory("work FramePool exhausted in sink.fold") };
                            };
                            var work_cell: frame_mod.PinnedCell(S) = work_res.initialize(undefined);
                            defer work_cell.deinit(null);

                            if (effect_mod.cleanupFramePool(R, env)) |cleanup_pool| {
                                var cleanup_res = cleanup_pool.reserve(outcomes.CleanupStorage(E)) catch {
                                    return .{ .die = outcomes.Defect.out_of_memory("cleanup FramePool exhausted in sink.fold") };
                                };
                                var cleanup_cell = cleanup_res.initialize(outcomes.CleanupStorage(E).init(cleanup_alloc));
                                defer cleanup_cell.deinit(null);

                                return executeFoldLoop(Source, spec, s_ptr, env, active, work_cell.getPtr(), cleanup_cell.getPtr());
                            }

                            var local_cleanup = outcomes.CleanupStorage(E).init(cleanup_alloc);
                            return executeFoldLoop(Source, spec, s_ptr, env, active, work_cell.getPtr(), &local_cleanup);
                        }

                        var local_state: S = undefined;
                        var local_cleanup = outcomes.CleanupStorage(E).init(cleanup_alloc);
                        return executeFoldLoop(Source, spec, s_ptr, env, active, &local_state, &local_cleanup);
                    }
                }.ready,
            };
        }

        /// Execute this fold directly over caller-supplied role-separated `mem.RunFrames`
        /// (`FramePool(.work)` for fold state, `FramePool(.cleanup)` for cleanup storage),
        /// enforcing compile-time escapability on the root output channels.
        pub fn runFramed(
            _: Self,
            env: anytype,
            source: anytype,
            frames: mem.RunFrames,
        ) outcomes.Exit(
            inferOutputSuccess(unwrapStreamType(@TypeOf(source)), spec),
            unwrapStreamType(@TypeOf(source)).Error,
        ) {
            const Source = comptime unwrapStreamType(@TypeOf(source));
            comptime requireStreamType(Source);

            const E = Source.Error;
            const R = Source.Environment;
            const S = comptime inferStateType(Source, spec);
            const B = comptime inferOutputSuccess(Source, spec);

            comptime outcomes.requireEscapable(B, "sink.fold.runFramed Success");
            comptime outcomes.requireEscapable(E, "sink.fold.runFramed Error");

            const env_ptr = async_run.resolveEnvPtr(R, env);
            const svc = state.services(R, env_ptr);
            var active: state.State = .{ .services = svc };

            const source_ptr: *const Source = switch (@typeInfo(@TypeOf(source))) {
                .pointer => source,
                else => &source,
            };

            var work_res = frames.work.reserve(S) catch {
                return .{ .die = outcomes.Defect.out_of_memory("work FramePool exhausted in sink.fold.runFramed") };
            };
            var cleanup_res = frames.cleanup.reserve(outcomes.CleanupStorage(E)) catch {
                work_res.abandon();
                return .{ .die = outcomes.Defect.out_of_memory("cleanup FramePool exhausted in sink.fold.runFramed") };
            };

            var work_cell = work_res.initialize(undefined);
            defer work_cell.deinit(null);

            var cleanup_cell = cleanup_res.initialize(
                outcomes.CleanupStorage(E).init(effect_mod.resolveCleanupAllocator(R, env_ptr, svc)),
            );
            defer cleanup_cell.deinit(null);

            return executeFoldLoop(Source, spec, source_ptr, env_ptr, &active, work_cell.getPtr(), cleanup_cell.getPtr());
        }
    };
}
