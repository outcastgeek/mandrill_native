//! Root execution boundaries (`run`, `runAsync`, `runFramed`) and `AsyncRun`.
//!
//! Every root execution boundary enforces `outcomes.requireEscapable` on both
//! `Success` and `Error` channels at compile time so raw pointers, raw slices,
//! and `RunArena`-borrowed views can never escape a run.
//!
//! When a `RunArenaPool` is attached, its checked-out `InternalLease` is bound
//! to the run's `Scope` and reset in O(1) strictly AFTER `Scope.drain` completes.

const std = @import("std");
const mem = @import("../memory/memory.zig");
const frame_mod = @import("../memory/frame.zig");
const run_arena = @import("../memory/run_arena.zig");
const io_types = @import("../io/types.zig");
const io_topology = @import("../io/topology.zig");
const io_dispatch = @import("../io/dispatch.zig");
const state = @import("../runtime/state.zig");
const outcomes = @import("outcome.zig");
const cancel = @import("cancellation.zig");
const effect_mod = @import("effect.zig");

/// Normalize `env` passed as `R`, `*R`, `*const R`, or `{}` (when `R == void`)
/// into a `*const R` pointer.
pub fn resolveEnvPtr(comptime R: type, env: anytype) *const R {
    const EnvArg = @TypeOf(env);
    if (R == void) {
        const unit: *const void = &{};
        return unit;
    }
    if (EnvArg == *const R or EnvArg == *R) {
        return env;
    }
    @compileError("expected *const " ++ @typeName(R) ++ " or *" ++ @typeName(R) ++ " environment pointer, got " ++ @typeName(EnvArg));
}

fn isTopologyType(comptime T: type) bool {
    if (@typeInfo(T) != .@"struct") return false;
    return @hasDecl(T, "domainSpec") and @hasDecl(T, "submit") and @hasDecl(T, "io");
}

fn optionalRunArenaPool(comptime R: type, env: *const R) ?mem.RunArenaPool {
    if (R == void or @typeInfo(R) != .@"struct") return null;
    if (!@hasField(R, "run_arenas")) return null;
    const FieldT = @FieldType(R, "run_arenas");
    if (FieldT == mem.RunArenaPool) return env.run_arenas;
    if (FieldT == ?mem.RunArenaPool) return env.run_arenas;
    return null;
}

/// Merge accumulated cleanup failures into a primary `Exit(A, E)` without
/// losing either the primary outcome or any recorded finalizer failures.
pub inline fn mergeCleanupIntoExit(
    comptime A: type,
    comptime E: type,
    primary_exit: outcomes.Exit(A, E),
    cleanup: *outcomes.CleanupStorage(E),
) outcomes.Exit(A, E) {
    if (cleanup.isEmpty()) return primary_exit;

    var exit_copy = primary_exit;
    switch (exit_copy) {
        .success => |*v| {
            outcomes.discardPayload(v);
            return .{ .finalization_failed = cleanup.intoFinalization(.succeeded) };
        },
        .fail => |e| {
            return .{ .finalization_failed = cleanup.intoFinalization(.{ .failed = e }) };
        },
        .die => |d| {
            return .{ .finalization_failed = cleanup.intoFinalization(.{ .defected = d }) };
        },
        .interrupted => {
            return .{ .finalization_failed = cleanup.intoFinalization(.was_interrupted) };
        },
        .finalization_failed => |*fin| {
            var merged = outcomes.CleanupStorage(E).init(cleanup.allocator orelse fin.allocator);
            merged.append(fin.first);
            var node = fin.rest;
            while (node) |n| {
                const next = n.next;
                merged.append(n.failure);
                if (fin.allocator) |alloc| {
                    alloc.destroy(n);
                }
                node = next;
            }
            merged.omitted += fin.omitted;
            fin.rest = null;
            fin.tail = null;

            if (cleanup.first) |first_extra| {
                merged.append(first_extra);
                cleanup.first = null;
            }
            var extra = cleanup.rest;
            while (extra) |n| {
                const next = n.next;
                merged.append(n.failure);
                if (cleanup.allocator) |alloc| {
                    alloc.destroy(n);
                }
                extra = next;
            }
            merged.omitted += cleanup.omitted;
            cleanup.rest = null;
            cleanup.tail = null;
            cleanup.count = 0;
            cleanup.omitted = 0;
            cleanup.overflow_recorded = false;

            return .{ .finalization_failed = merged.intoFinalization(fin.primary) };
        },
    }
}

/// Drive an `Effect` value through its immediate prefix or non-recursive
/// `trampoline.drive` loop against an active `state.State`.
pub inline fn executeEffect(
    comptime Program: type,
    program: Program,
    env: *const Program.Environment,
    active: *state.State,
) outcomes.Exit(Program.Success, Program.Error) {
    if (comptime @hasField(Program, "entry")) {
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
    }
    return program.runWithState(env, active);
}

/// Construct an `Effect(A, E, R)` from a typed `Ready` function with `.none` value.
pub fn makeEffect(
    comptime A: type,
    comptime E: type,
    comptime R: type,
    comptime ready_fn: fn (*const R, effect_mod.Effect(A, E, R).Value, *state.State) outcomes.Exit(A, E),
) effect_mod.Effect(A, E, R) {
    return .{
        .value = .none,
        .ready = ready_fn,
    };
}

/// Construct an `Effect(A, E, R)` borrowing `ctx` without heap allocation.
pub fn makeBorrowedEffect(
    comptime A: type,
    comptime E: type,
    comptime R: type,
    ctx: *const anyopaque,
    comptime ready_fn: fn (*const R, effect_mod.Effect(A, E, R).Value, *state.State) outcomes.Exit(A, E),
) effect_mod.Effect(A, E, R) {
    return .{
        .value = .{ .borrowed = ctx },
        .ready = ready_fn,
    };
}

/// Owned handle to an asynchronous effect execution started via `runAsync`.
///
/// Represents either an `.immediate` completed `Exit(A, E)` or a `.pending`
/// domain-dispatched task whose storage lives strictly inside the environment's
/// work region. Call `join()` to obtain the terminal `Exit(A, E)` or `deinit()`
/// to cancel, drain, and release all resources.
pub fn AsyncRun(comptime A: type, comptime E: type, comptime R: type) type {
    return struct {
        const Self = @This();

        pub const Success = A;
        pub const Error = E;
        pub const Environment = R;
        pub const effect_output_owner_witness = true;
        pub const effect_owned_payload = true;

        /// Region- or frame-allocated execution state for a dispatched asynchronous run.
        pub const PendingState = struct {
            cell: effect_mod.WorkCell(PendingState) = undefined,
            env: *const R,
            program: effect_mod.Effect(A, E, R),
            cancellation: cancel.Cancellation,
            task: ?io_topology.TaskHandle,
            result: outcomes.Exit(A, E),
            completed: std.atomic.Value(bool),
            joined: bool,
            arena_pool: ?mem.RunArenaPool,
            run_io: std.Io,
            retained_ownership: ?*state.DescriptionNode = null,
        };

        const Representation = union(enum) {
            immediate: outcomes.Exit(A, E),
            pending: *PendingState,
            consumed,
        };

        repr: Representation,

        /// Construct an already-completed `AsyncRun` carrying `exit_val`.
        pub fn immediate(exit_val: outcomes.Exit(A, E)) Self {
            return .{ .repr = .{ .immediate = exit_val } };
        }

        /// Construct a pending `AsyncRun` owning `state_ptr`.
        pub fn pending(state_ptr: *PendingState) Self {
            return .{ .repr = .{ .pending = state_ptr } };
        }

        /// Request cooperative cancellation of a pending run. Idempotent.
        pub fn request(self: *Self) void {
            switch (self.repr) {
                .pending => |p| p.cancellation.request(),
                .immediate, .consumed => {},
            }
        }

        /// Await completion of the run, release its task handle and regional
        /// control block, and return ownership of the terminal `Exit(A, E)`.
        pub fn join(self: *Self) outcomes.Exit(A, E) {
            switch (self.repr) {
                .immediate => |exit_val| {
                    self.repr = .consumed;
                    return exit_val;
                },
                .pending => |p| {
                    self.repr = .consumed;
                    if (p.task) |*task| {
                        task.await();
                        task.deinit();
                        p.task = null;
                    }
                    p.joined = true;
                    const out = p.result;
                    state.DescriptionNode.deinit(p.retained_ownership);
                    p.retained_ownership = null;
                    var cell = p.cell;
                    cell.deinit();
                    return out;
                },
                .consumed => return .interrupted,
            }
        }

        /// Cancel if still pending, drain completion, discard any unjoined
        /// outcome payload, and release regional storage. Idempotent.
        pub fn deinit(self: *Self) void {
            switch (self.repr) {
                .immediate => |*exit_val| {
                    exit_val.deinit();
                    self.repr = .consumed;
                },
                .pending => |p| {
                    self.repr = .consumed;
                    p.cancellation.request();
                    if (p.task) |*task| {
                        task.await();
                        task.deinit();
                        p.task = null;
                    }
                    p.joined = true;
                    p.result.deinit();
                    state.DescriptionNode.deinit(p.retained_ownership);
                    p.retained_ownership = null;
                    var cell = p.cell;
                    cell.deinit();
                },
                .consumed => {},
            }
        }
    };
}

inline fn executeWithRunArena(
    comptime Program: type,
    env_ptr: *const Program.Environment,
    program: Program,
    active: *state.State,
    arena_pool_opt: ?mem.RunArenaPool,
    _: ?std.Io,
) outcomes.Exit(Program.Success, Program.Error) {
    const A = Program.Success;
    const E = Program.Error;

    var arena_lease: ?run_arena.InternalAccess.InternalLease = null;
    if (arena_pool_opt) |pool| {
        arena_lease = run_arena.InternalAccess.checkout(pool) catch {
            return .{ .die = outcomes.Defect.out_of_memory("RunArenaPool exhausted before run") };
        };
        active.scratch = arena_lease.?.view();
    } else if (comptime @hasField(Program, "entry")) {
        if (active.isPristine() and !active.cancelled()) {
            if (program.entry) |entry_fn| {
                const can_cancel = comptime (Program.Environment != void and @typeInfo(Program.Environment) == .@"struct" and
                    (@hasField(Program.Environment, "cancellation") or @hasField(Program.Environment, "io")));
                if (program.delivery == .terminal or active.committed_delivery or (!can_cancel and active.branch_cancellation == null and active.origin_cancellation == null)) {
                    return entry_fn(env_ptr, program.value);
                }
                var evaluated = entry_fn(env_ptr, program.value);
                if (active.cancelled()) {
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
    }

    var cleanup_storage = outcomes.CleanupStorage(E).init(
        effect_mod.resolveCleanupAllocator(Program.Environment, env_ptr, active.services),
    );

    const primary = executeEffect(Program, program, env_ptr, active);
    active.scratch = null;
    const final_exit = mergeCleanupIntoExit(A, E, primary, &cleanup_storage);
    // Reset the attached RunArena strictly AFTER execution and cleanup complete.
    if (arena_lease) |*lease| {
        lease.resetAfterDrain();
    }
    return final_exit;
}

/// Execute `program` synchronously against `env`, enforcing compile-time
/// escapability on both `Success` and `Error` channels.
///
/// If `env` supplies a `run_arenas: mem.RunArenaPool`, a scratch arena is
/// checked out for the run and reset strictly AFTER `Scope.drain`.
pub inline fn run(
    env: anytype,
    program: anytype,
) outcomes.Exit(@TypeOf(program).Success, @TypeOf(program).Error) {
    const Program = @TypeOf(program);
    comptime outcomes.requireEscapable(Program.Success, "Effect.run Success");
    comptime outcomes.requireEscapable(Program.Error, "Effect.run Error");

    const R = Program.Environment;
    const env_ptr = resolveEnvPtr(R, env);
    const svc = state.services(R, env_ptr);

    var active: state.State = .{
        .services = svc,
    };

    const arena_pool = optionalRunArenaPool(R, env_ptr);
    return executeWithRunArena(Program, env_ptr, program, &active, arena_pool, svc.io);
}

/// Dispatch `program` asynchronously strictly onto `domain` in `env.io`'s
/// `IoTopology`, enforcing compile-time escapability on `Success` and `Error`.
pub fn runAsync(
    comptime domain: io_types.IoDomainId,
    env: anytype,
    program: anytype,
) AsyncRun(@TypeOf(program).Success, @TypeOf(program).Error, @TypeOf(program).Environment) {
    const Program = @TypeOf(program);
    const A = Program.Success;
    const E = Program.Error;
    const R = Program.Environment;

    comptime outcomes.requireEscapable(A, "Effect.runAsync Success");
    comptime outcomes.requireEscapable(E, "Effect.runAsync Error");

    if (R == void or @typeInfo(R) != .@"struct" or !@hasField(R, "io")) {
        @compileError("Effect.runAsync requires an environment R with an IoTopology `io` field");
    }
    const IoField = @FieldType(R, "io");
    if (!comptime isTopologyType(IoField)) {
        @compileError("Effect.runAsync requires R.io to be an IoTopology supporting domainSpec/submit/io");
    }
    _ = comptime IoField.domainSpec(domain);

    const env_ptr = resolveEnvPtr(R, env);
    const svc = state.services(R, env_ptr);

    const retained_ownership = program.ownership;
    if (retained_ownership) |owner| owner.retain();

    const Pending = AsyncRun(A, E, R).PendingState;
    const domain_io = env_ptr.io.io(domain);
    var cell = effect_mod.WorkCell(Pending).allocate(R, env_ptr, svc, .{
        .env = env_ptr,
        .program = program.borrow(),
        .cancellation = cancel.Cancellation.init(),
        .task = null,
        .result = .interrupted,
        .completed = .init(false),
        .joined = false,
        .arena_pool = optionalRunArenaPool(R, env_ptr),
        .run_io = domain_io,
        .retained_ownership = retained_ownership,
    }) catch {
        state.DescriptionNode.deinit(retained_ownership);
        return AsyncRun(A, E, R).immediate(.{
            .die = outcomes.Defect.out_of_memory("Effect.runAsync requires work FramePool or memory/work_region in R"),
        });
    };
    const pending_ptr = cell.ptr();
    pending_ptr.cell = cell;

    const Runner = struct {
        fn execute(raw: *anyopaque) void {
            const p: *Pending = @ptrCast(@alignCast(raw));
            var task_svc = state.services(R, p.env);
            task_svc.io = p.run_io;

            var active: state.State = .{
                .services = task_svc,
                .branch_cancellation = &p.cancellation,
                .fiber = true,
            };

            p.result = executeWithRunArena(
                Program,
                p.env,
                p.program,
                &active,
                p.arena_pool,
                p.run_io,
            );
            p.completed.store(true, .release);
        }
    };

    const job: io_types.TaskJob = .{
        .data = @ptrCast(pending_ptr),
        .run = Runner.execute,
    };

    const task_handle = io_dispatch.onDomain(domain, env_ptr.io, job) catch {
        state.DescriptionNode.deinit(pending_ptr.retained_ownership);
        pending_ptr.retained_ownership = null;
        var release_cell = pending_ptr.cell;
        release_cell.deinit();
        return AsyncRun(A, E, R).immediate(.{
            .die = outcomes.Defect.init(.provider_unavailable, "IoTopology domain rejected runAsync submission"),
        });
    };

    pending_ptr.task = task_handle;
    return AsyncRun(A, E, R).pending(pending_ptr);
}

/// Execute `program` using role-separated, non-aliasing `FramePool(.work)` and
/// `FramePool(.cleanup)` pools (`mem.RunFrames`) plus an optional `RunArenaPool`.
///
/// Enforces compile-time escapability on `Success` and `Error` channels and
/// resets any checked-out `RunArena` strictly AFTER cleanup drain completes.
pub fn runFramed(
    env: anytype,
    program: anytype,
    frames: mem.RunFrames,
    arenas: ?mem.RunArenaPool,
) outcomes.Exit(@TypeOf(program).Success, @TypeOf(program).Error) {
    const Program = @TypeOf(program);
    const A = Program.Success;
    const E = Program.Error;
    const R = Program.Environment;

    comptime outcomes.requireEscapable(A, "Effect.runFramed Success");
    comptime outcomes.requireEscapable(E, "Effect.runFramed Error");

    const env_ptr = resolveEnvPtr(R, env);
    const svc = state.services(R, env_ptr);

    const WorkFrame = struct {
        active: state.State,
        program: Program,
        result: outcomes.Exit(A, E),
    };

    const CleanupFrame = struct {
        storage: outcomes.CleanupStorage(E),
    };

    var work_res = frames.work.reserve(WorkFrame) catch {
        return .{ .die = outcomes.Defect.out_of_memory("work FramePool exhausted in runFramed") };
    };
    var cleanup_res = frames.cleanup.reserve(CleanupFrame) catch {
        work_res.abandon();
        return .{ .die = outcomes.Defect.out_of_memory("cleanup FramePool exhausted in runFramed") };
    };

    var arena_lease: ?run_arena.InternalAccess.InternalLease = null;
    if (arenas) |pool| {
        arena_lease = run_arena.InternalAccess.checkout(pool) catch {
            cleanup_res.abandon();
            work_res.abandon();
            return .{ .die = outcomes.Defect.out_of_memory("RunArenaPool exhausted in runFramed") };
        };
    }

    var work_cell: frame_mod.PinnedCell(WorkFrame) = work_res.initialize(.{
        .active = .{
            .services = svc,
            .scratch = if (arena_lease) |lease| lease.view() else null,
        },
        .program = program,
        .result = .interrupted,
    });
    defer work_cell.deinit(null);

    var cleanup_cell: frame_mod.PinnedCell(CleanupFrame) = cleanup_res.initialize(.{
        .storage = outcomes.CleanupStorage(E).init(effect_mod.resolveCleanupAllocator(R, env_ptr, svc)),
    });
    defer cleanup_cell.deinit(null);

    const wf = work_cell.getPtr();
    const cf = cleanup_cell.getPtr();

    wf.result = executeEffect(Program, wf.program, env_ptr, &wf.active);
    wf.active.scratch = null;
    const final_exit = mergeCleanupIntoExit(A, E, wf.result, &cf.storage);
    // Reset the attached RunArena strictly AFTER execution and cleanup complete.
    if (arena_lease) |*lease| {
        lease.resetAfterDrain();
    }
    return final_exit;
}
