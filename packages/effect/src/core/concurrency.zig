//! Structured concurrency primitives over `IoTopology` domains and `Scope`.
//!
//! All task dispatch routes strictly through `io_dispatch.onDomain(domain, ...)`
//! with zero ambient allocation. Every losing or sibling branch is cancelled
//! and drained before returning, retaining all loser cleanup failures.

const std = @import("std");
const io_types = @import("../io/types.zig");
const io_topology = @import("../io/topology.zig");
const io_dispatch = @import("../io/dispatch.zig");
const state = @import("../runtime/state.zig");
const outcomes = @import("outcome.zig");
const cancel = @import("cancellation.zig");
const scope_mod = @import("scope.zig");
const effect_mod = @import("effect.zig");
const async_run = @import("async_run.zig");

fn requireTopologyEnv(comptime R: type, comptime domain: io_types.IoDomainId, comptime op: []const u8) void {
    comptime {
        if (R == void or @typeInfo(R) != .@"struct" or !@hasField(R, "io")) {
            @compileError(op ++ " requires environment R with an IoTopology `io` field");
        }
        const IoField = @FieldType(R, "io");
        if (@typeInfo(IoField) != .@"struct" or !@hasDecl(IoField, "domainSpec") or !@hasDecl(IoField, "submit") or !@hasDecl(IoField, "io")) {
            @compileError(op ++ " requires R.io to be an IoTopology");
        }
        _ = IoField.domainSpec(domain);
    }
}

fn extractLoserCleanupFailures(
    comptime A: type,
    comptime E: type,
    loser_exit: *outcomes.Exit(A, E),
    storage: *outcomes.CleanupStorage(E),
) void {
    switch (loser_exit.*) {
        .finalization_failed => |*fin| {
            fin.primary.deinit();
            storage.append(fin.first);
            var cur = fin.rest;
            while (cur) |node| {
                const next = node.next;
                storage.append(node.failure);
                if (fin.allocator) |alloc| {
                    alloc.destroy(node);
                }
                cur = next;
            }
            storage.omitted += fin.omitted;
            fin.rest = null;
            fin.tail = null;
        },
        else => {
            loser_exit.deinit();
        },
    }
}

fn forwardCancelToToken(raw: *anyopaque) void {
    const token: *cancel.Cancellation = @ptrCast(@alignCast(raw));
    token.request();
}

/// Scoped child execution handle owned by a `Scope(E, domain)`.
///
/// The owning scope guarantees that the child task is cancelled and drained
/// during `Scope.drain()` if not already joined. Call `join`, `awaitExit`,
/// `interrupt`, or `request` to coordinate with the child computation.
pub fn Fiber(comptime A: type, comptime E: type) type {
    return struct {
        const Self = @This();

        pub const Success = A;
        pub const Error = E;
        pub const effect_output_owner_witness = true;
        pub const effect_owned_payload = true;

        /// Region-allocated shared control block between the `Fiber` handle
        /// and its owning `Scope` finalizer.
        pub const Control = struct {
            io: std.Io,
            mutex: std.Io.Mutex,
            done_event: std.Io.Event,
            cancellation: cancel.Cancellation,
            task: ?io_topology.TaskHandle,
            exit: ?outcomes.Exit(A, E),
            completed: bool,
            consumed: bool,
            alloc: std.mem.Allocator,
            refs: std.atomic.Value(usize),

            pub fn retain(self: *Control) void {
                _ = self.refs.fetchAdd(1, .monotonic);
            }

            pub fn release(self: *Control) void {
                if (self.refs.fetchSub(1, .acq_rel) != 1) return;
                if (self.task) |*t| {
                    self.cancellation.request();
                    t.await();
                    t.deinit();
                    self.task = null;
                }
                if (self.exit) |*ex| {
                    ex.deinit();
                    self.exit = null;
                }
                const alloc = self.alloc;
                alloc.destroy(self);
            }

            pub fn complete(self: *Control, result: outcomes.Exit(A, E)) void {
                self.mutex.lockUncancelable(self.io);
                self.exit = result;
                self.completed = true;
                self.mutex.unlock(self.io);
                self.done_event.set(self.io);
            }

            fn drainTask(self: *Control) void {
                self.done_event.waitUncancelable(self.io);
                self.mutex.lockUncancelable(self.io);
                const maybe_task = self.task;
                self.task = null;
                self.mutex.unlock(self.io);
                if (maybe_task) |t_val| {
                    var t = t_val;
                    t.await();
                    t.deinit();
                }
            }

            fn takeExit(self: *Control) outcomes.Exit(A, E) {
                self.drainTask();
                self.mutex.lockUncancelable(self.io);
                defer self.mutex.unlock(self.io);
                if (self.consumed) {
                    return .interrupted;
                }
                self.consumed = true;
                if (self.exit) |ex| {
                    self.exit = null;
                    return ex;
                }
                return .interrupted;
            }

            /// Scope finalizer hook: cancels and drains the child fiber,
            /// forwarding any unconsumed failure/cleanup failures into the scope.
            pub fn scopeFinalizer(raw: *anyopaque) outcomes.Exit(void, E) {
                const self: *Control = @ptrCast(@alignCast(raw));
                defer self.release();

                self.cancellation.request();
                self.drainTask();

                self.mutex.lockUncancelable(self.io);
                const already_consumed = self.consumed;
                const maybe_exit = if (!already_consumed) blk: {
                    self.consumed = true;
                    const ex = self.exit;
                    self.exit = null;
                    break :blk ex;
                } else null;
                self.mutex.unlock(self.io);

                if (maybe_exit) |ex_val| {
                    var ex = ex_val;
                    switch (ex) {
                        .success => |*v| {
                            outcomes.discardPayload(v);
                            return .{ .success = {} };
                        },
                        .fail => |e| return .{ .fail = e },
                        .die => |d| return .{ .die = d },
                        .interrupted => return .{ .success = {} },
                        .finalization_failed => |f| return .{ .finalization_failed = f },
                    }
                }
                return .{ .success = {} };
            }
        };

        control: ?*Control,

        /// Request cooperative cancellation of the child fiber. Idempotent.
        pub fn request(self: *const Self) void {
            const ctrl = self.control orelse return;
            ctrl.cancellation.request();
        }

        /// Wait for the child fiber to finish and take ownership of its terminal `Exit(A, E)`.
        pub fn awaitExit(self: *Self) outcomes.Exit(A, E) {
            const ctrl = self.control orelse return .interrupted;
            return ctrl.takeExit();
        }

        /// Request cancellation of the child fiber, drain it to completion,
        /// and return its terminal `Exit(A, E)`.
        pub fn interrupt(self: *Self) outcomes.Exit(A, E) {
            self.request();
            return self.awaitExit();
        }

        /// Return a lazy `Effect(A, E, R)` that awaits this fiber while
        /// propagating active parent cancellation to the child fiber.
        pub fn join(self: *Self, comptime R: type) effect_mod.Effect(A, E, R) {
            return .{
                .value = .{ .borrowed = @ptrCast(self) },
                .ready = struct {
                    fn ready(_: *const R, stored: effect_mod.Effect(A, E, R).Value, active: *state.State) outcomes.Exit(A, E) {
                        const fiber: *Self = @ptrCast(@alignCast(@constCast(stored.borrowed)));
                        const ctrl = fiber.control orelse return .interrupted;
                        var reg: cancel.Cancellation.Registration = undefined;
                        var registered = false;
                        if (effect_mod.activeCancellation(active)) |parent_tok| {
                            @constCast(parent_tok).register(&reg, @ptrCast(&ctrl.cancellation), forwardCancelToToken);
                            registered = true;
                        }
                        defer if (registered) reg.unregister();
                        return fiber.awaitExit();
                    }
                }.ready,
            };
        }

        /// Release this handle's reference to the fiber control block. Idempotent.
        pub fn deinit(self: *Self) void {
            const ctrl = self.control orelse return;
            self.control = null;
            ctrl.release();
        }
    };
}

/// Fork `program` onto `domain` inside `env.io`'s `IoTopology`, registering
/// its teardown finalizer on `scope` before returning the scoped `Fiber`.
pub fn fork(
    comptime domain: io_types.IoDomainId,
    comptime program: anytype,
    scope: *scope_mod.Scope(@TypeOf(program).Error, domain),
) effect_mod.Effect(Fiber(@TypeOf(program).Success, @TypeOf(program).Error), @TypeOf(program).Error, @TypeOf(program).Environment) {
    const Program = @TypeOf(program);
    const A = Program.Success;
    const E = Program.Error;
    const R = Program.Environment;
    const Fib = Fiber(A, E);

    comptime requireTopologyEnv(R, domain, "concurrency.fork");

    const ForkRunner = struct {
        ctrl: *Fib.Control,
        env: *const R,
        inherited: state.Services,
        domain_io: std.Io,

        fn run(raw: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            const ctrl = self.ctrl;
            const alloc = ctrl.alloc;

            var child_services = self.inherited;
            child_services.io = self.domain_io;
            var active: state.State = .{
                .services = child_services,
                .branch_cancellation = &ctrl.cancellation,
                .fiber = true,
            };

            const res = async_run.executeEffect(Program, program, self.env, &active);
            ctrl.complete(res);
            alloc.destroy(self);
            ctrl.release();
        }
    };

    return .{
        .value = .{ .borrowed = @ptrCast(scope) },
        .ready = struct {
            fn ready(
                env: *const R,
                stored: effect_mod.Effect(Fib, E, R).Value,
                active: *state.State,
            ) outcomes.Exit(Fib, E) {
                const target_scope: *scope_mod.Scope(E, domain) = @ptrCast(@alignCast(@constCast(stored.borrowed)));
                const alloc = effect_mod.resolveWorkAllocator(R, env, active.services) orelse {
                    return .{ .die = outcomes.Defect.out_of_memory("concurrency.fork requires a work region allocator") };
                };

                const domain_io = env.io.io(domain);
                const ctrl = alloc.create(Fib.Control) catch {
                    return .{ .die = outcomes.Defect.out_of_memory("failed to allocate Fiber control block") };
                };
                ctrl.* = .{
                    .io = domain_io,
                    .mutex = .init,
                    .done_event = .unset,
                    .cancellation = cancel.Cancellation.init(),
                    .task = null,
                    .exit = null,
                    .completed = false,
                    .consumed = false,
                    .alloc = alloc,
                    // 1 ref for returned Fiber handle, 1 ref for Scope finalizer, 1 ref for worker task
                    .refs = .init(3),
                };

                const runner = alloc.create(ForkRunner) catch {
                    alloc.destroy(ctrl);
                    return .{ .die = outcomes.Defect.out_of_memory("failed to allocate ForkRunner") };
                };
                runner.* = .{
                    .ctrl = ctrl,
                    .env = env,
                    .inherited = active.services,
                    .domain_io = domain_io,
                };

                // Register with scope first so we never leak an untracked child if scope is closing/full.
                target_scope.register(.{
                    .data = @ptrCast(ctrl),
                    .run = Fib.Control.scopeFinalizer,
                }) catch {
                    alloc.destroy(runner);
                    alloc.destroy(ctrl);
                    return .{ .die = outcomes.Defect.init(.invalid_configuration, "concurrency.fork could not register child fiber in Scope") };
                };

                const job: io_types.TaskJob = .{
                    .data = @ptrCast(runner),
                    .run = ForkRunner.run,
                };
                const task = io_dispatch.onDomain(domain, env.io, job) catch {
                    alloc.destroy(runner);
                    // Mark immediately completed with defect so scope finalizer drains cleanly.
                    ctrl.complete(.{ .die = outcomes.Defect.init(.provider_unavailable, "IoTopology domain rejected fork submission") });
                    // Drop worker ref + handle ref; scope still holds its ref.
                    ctrl.release();
                    ctrl.release();
                    return .{ .die = outcomes.Defect.init(.provider_unavailable, "IoTopology domain rejected fork submission") };
                };

                ctrl.mutex.lockUncancelable(domain_io);
                ctrl.task = task;
                ctrl.mutex.unlock(domain_io);

                return .{ .success = .{ .control = ctrl } };
            }
        }.ready,
    };
}

/// Race `left` and `right` concurrently on `domain`.
///
/// The first branch to finish wins, immediately cancels the losing branch,
/// drains the loser to completion BEFORE publishing the winner, and retains
/// any cleanup failures reported by the loser.
pub fn race(
    comptime domain: io_types.IoDomainId,
    comptime left: anytype,
    comptime right: anytype,
) effect_mod.Effect(@TypeOf(left).Success, @TypeOf(left).Error, @TypeOf(left).Environment) {
    const Left = @TypeOf(left);
    const Right = @TypeOf(right);
    const A = Left.Success;
    const E = Left.Error;
    const R = Left.Environment;

    comptime {
        if (Right.Success != A or Right.Error != E or Right.Environment != R) {
            @compileError("concurrency.race requires left and right effects to have identical (A, E, R)");
        }
        requireTopologyEnv(R, domain, "concurrency.race");
    }

    const RaceContext = struct {
        env: *const R,
        inherited: state.Services,
        domain_io: std.Io,
        winner: std.atomic.Value(u8),
        left_cancel: cancel.Cancellation,
        right_cancel: cancel.Cancellation,
        left_exit: outcomes.Exit(A, E),
        right_exit: outcomes.Exit(A, E),

        fn runLeft(raw: *anyopaque) void {
            const ctx: *@This() = @ptrCast(@alignCast(raw));
            var svc = ctx.inherited;
            svc.io = ctx.domain_io;
            var active: state.State = .{
                .services = svc,
                .branch_cancellation = &ctx.left_cancel,
                .fiber = true,
            };
            ctx.left_exit = async_run.executeEffect(Left, left, ctx.env, &active);
            if (ctx.winner.cmpxchgStrong(0, 1, .acq_rel, .acquire) == null) {
                ctx.right_cancel.request();
            }
        }

        fn runRight(raw: *anyopaque) void {
            const ctx: *@This() = @ptrCast(@alignCast(raw));
            var svc = ctx.inherited;
            svc.io = ctx.domain_io;
            var active: state.State = .{
                .services = svc,
                .branch_cancellation = &ctx.right_cancel,
                .fiber = true,
            };
            ctx.right_exit = async_run.executeEffect(Right, right, ctx.env, &active);
            if (ctx.winner.cmpxchgStrong(0, 2, .acq_rel, .acquire) == null) {
                ctx.left_cancel.request();
            }
        }
    };

    return .{
        .value = .none,
        .ready = struct {
            fn ready(
                env: *const R,
                _: effect_mod.Effect(A, E, R).Value,
                active: *state.State,
            ) outcomes.Exit(A, E) {
                const domain_io = env.io.io(domain);
                var ctx: RaceContext = .{
                    .env = env,
                    .inherited = active.services,
                    .domain_io = domain_io,
                    .winner = .init(0),
                    .left_cancel = cancel.Cancellation.init(),
                    .right_cancel = cancel.Cancellation.init(),
                    .left_exit = .interrupted,
                    .right_exit = .interrupted,
                };

                var left_reg: cancel.Cancellation.Registration = undefined;
                var right_reg: cancel.Cancellation.Registration = undefined;
                var linked = false;
                if (effect_mod.activeCancellation(active)) |parent_tok| {
                    const tok = @constCast(parent_tok);
                    tok.register(&left_reg, @ptrCast(&ctx.left_cancel), forwardCancelToToken);
                    tok.register(&right_reg, @ptrCast(&ctx.right_cancel), forwardCancelToToken);
                    linked = true;
                }
                defer if (linked) {
                    left_reg.unregister();
                    right_reg.unregister();
                };

                var right_task = io_dispatch.onDomain(domain, env.io, .{
                    .data = @ptrCast(&ctx),
                    .run = RaceContext.runRight,
                }) catch {
                    return .{ .die = outcomes.Defect.init(.provider_unavailable, "IoTopology domain rejected race branch submission") };
                };

                var left_task = io_dispatch.onDomain(domain, env.io, .{
                    .data = @ptrCast(&ctx),
                    .run = RaceContext.runLeft,
                }) catch {
                    ctx.right_cancel.request();
                    right_task.await();
                    right_task.deinit();
                    var cleanup = outcomes.CleanupStorage(E).init(effect_mod.resolveCleanupAllocator(R, env, active.services));
                    extractLoserCleanupFailures(A, E, &ctx.right_exit, &cleanup);
                    return async_run.mergeCleanupIntoExit(
                        A,
                        E,
                        .{ .die = outcomes.Defect.init(.provider_unavailable, "IoTopology domain rejected race branch submission") },
                        &cleanup,
                    );
                };

                // Drain BOTH branches strictly before publishing the winner.
                left_task.await();
                left_task.deinit();
                right_task.await();
                right_task.deinit();

                var cleanup = outcomes.CleanupStorage(E).init(effect_mod.resolveCleanupAllocator(R, env, active.services));
                const chosen = ctx.winner.load(.acquire);
                if (chosen == 2) {
                    extractLoserCleanupFailures(A, E, &ctx.left_exit, &cleanup);
                    return async_run.mergeCleanupIntoExit(A, E, ctx.right_exit, &cleanup);
                }
                extractLoserCleanupFailures(A, E, &ctx.right_exit, &cleanup);
                return async_run.mergeCleanupIntoExit(A, E, ctx.left_exit, &cleanup);
            }
        }.ready,
    };
}

/// Execute `program` on `domain` bounded by `duration`.
///
/// If the deadline elapses before `program` finishes, `program` is cancelled
/// and drained completely before returning `on_timeout()` (retaining any
/// cleanup failures from `program`).
pub fn timeout(
    comptime domain: io_types.IoDomainId,
    duration: std.Io.Duration,
    comptime on_timeout: anytype,
    comptime program: anytype,
) effect_mod.Effect(@TypeOf(program).Success, @TypeOf(program).Error, @TypeOf(program).Environment) {
    const Program = @TypeOf(program);
    const A = Program.Success;
    const E = Program.Error;
    const R = Program.Environment;

    comptime {
        requireTopologyEnv(R, domain, "concurrency.timeout");
        if (effect_mod.resultType(on_timeout, &.{}, "concurrency.timeout.on_timeout") != E) {
            @compileError("concurrency.timeout on_timeout must return " ++ @typeName(E));
        }
    }

    const TimeoutContext = struct {
        env: *const R,
        inherited: state.Services,
        domain_io: std.Io,
        duration: std.Io.Duration,
        winner: std.atomic.Value(u8), // 1 = program, 2 = timer
        work_cancel: cancel.Cancellation,
        timer_cancel: cancel.Cancellation,
        work_exit: outcomes.Exit(A, E),

        fn runWork(raw: *anyopaque) void {
            const ctx: *@This() = @ptrCast(@alignCast(raw));
            var svc = ctx.inherited;
            svc.io = ctx.domain_io;
            var active: state.State = .{
                .services = svc,
                .branch_cancellation = &ctx.work_cancel,
                .fiber = true,
            };
            ctx.work_exit = async_run.executeEffect(Program, program, ctx.env, &active);
            if (ctx.winner.cmpxchgStrong(0, 1, .acq_rel, .acquire) == null) {
                ctx.timer_cancel.request();
            }
        }

        fn runTimer(raw: *anyopaque) void {
            const ctx: *@This() = @ptrCast(@alignCast(raw));
            ctx.domain_io.sleep(ctx.duration, .awake) catch {};
            if (ctx.timer_cancel.isRequested()) return;
            if (ctx.winner.cmpxchgStrong(0, 2, .acq_rel, .acquire) == null) {
                ctx.work_cancel.request();
            }
        }
    };

    return .{
        .value = .{ .duration = duration },
        .ready = struct {
            fn ready(
                env: *const R,
                stored: effect_mod.Effect(A, E, R).Value,
                active: *state.State,
            ) outcomes.Exit(A, E) {
                if (stored.duration.nanoseconds < 0) {
                    return .{ .die = outcomes.Defect.init(.invalid_configuration, "concurrency.timeout duration must be non-negative") };
                }
                if (stored.duration.nanoseconds == 0) {
                    if (active.cancelled()) return .interrupted;
                    return .{ .fail = on_timeout() };
                }
                const domain_io = env.io.io(domain);
                var ctx: TimeoutContext = .{
                    .env = env,
                    .inherited = active.services,
                    .domain_io = domain_io,
                    .duration = stored.duration,
                    .winner = .init(0),
                    .work_cancel = cancel.Cancellation.init(),
                    .timer_cancel = cancel.Cancellation.init(),
                    .work_exit = .interrupted,
                };

                var work_reg: cancel.Cancellation.Registration = undefined;
                var timer_reg: cancel.Cancellation.Registration = undefined;
                var linked = false;
                if (effect_mod.activeCancellation(active)) |parent_tok| {
                    const tok = @constCast(parent_tok);
                    tok.register(&work_reg, @ptrCast(&ctx.work_cancel), forwardCancelToToken);
                    tok.register(&timer_reg, @ptrCast(&ctx.timer_cancel), forwardCancelToToken);
                    linked = true;
                }
                defer if (linked) {
                    work_reg.unregister();
                    timer_reg.unregister();
                };

                var work_task = io_dispatch.onDomain(domain, env.io, .{
                    .data = @ptrCast(&ctx),
                    .run = TimeoutContext.runWork,
                }) catch {
                    return .{ .die = outcomes.Defect.init(.provider_unavailable, "IoTopology domain rejected timeout work submission") };
                };

                var timer_task = io_dispatch.onDomain(domain, env.io, .{
                    .data = @ptrCast(&ctx),
                    .run = TimeoutContext.runTimer,
                }) catch {
                    ctx.work_cancel.request();
                    work_task.await();
                    work_task.deinit();
                    var cleanup = outcomes.CleanupStorage(E).init(effect_mod.resolveCleanupAllocator(R, env, active.services));
                    extractLoserCleanupFailures(A, E, &ctx.work_exit, &cleanup);
                    return async_run.mergeCleanupIntoExit(
                        A,
                        E,
                        .{ .die = outcomes.Defect.init(.provider_unavailable, "IoTopology domain rejected timeout timer submission") },
                        &cleanup,
                    );
                };

                // Wait for work to finish or be cancelled by timer, then cancel/drain timer.
                work_task.await();
                work_task.deinit();
                ctx.timer_cancel.request();
                timer_task.cancel();
                timer_task.deinit();

                if (ctx.winner.load(.acquire) == 2) {
                    var cleanup = outcomes.CleanupStorage(E).init(effect_mod.resolveCleanupAllocator(R, env, active.services));
                    extractLoserCleanupFailures(A, E, &ctx.work_exit, &cleanup);
                    return async_run.mergeCleanupIntoExit(A, E, .{ .fail = on_timeout() }, &cleanup);
                }

                return ctx.work_exit;
            }
        }.ready,
    };
}

fn SliceElemType(comptime SliceT: type) type {
    return switch (@typeInfo(SliceT)) {
        .pointer => |p| if (p.size == .slice) p.child else @compileError("expected slice of Effects"),
        else => @compileError("expected slice of Effects"),
    };
}

/// Execute `programs` concurrently on `domain` with an explicit positive
/// admission bound (`concurrency > 0`), preserving input order in the returned
/// `OwnedSlice(A)`.
///
/// On the first terminal failure, stops admitting new work, cancels and drains
/// all admitted tasks, discards succeeded items, and retains cleanup failures.
pub fn allConcurrent(
    comptime domain: io_types.IoDomainId,
    concurrency: usize,
    programs: anytype,
) effect_mod.Effect(
    outcomes.OwnedSlice(SliceElemType(@TypeOf(programs)).Success),
    SliceElemType(@TypeOf(programs)).Error,
    SliceElemType(@TypeOf(programs)).Environment,
) {
    const Program = SliceElemType(@TypeOf(programs));
    const R = Program.Environment;

    comptime requireTopologyEnv(R, domain, "concurrency.allConcurrent");

    return forEachConcurrent(domain, Program, concurrency, programs, struct {
        fn identity(prog: Program) Program {
            return prog;
        }
    }.identity);
}

/// Map `items` through `job_fn` concurrently on `domain` with an explicit
/// positive admission bound (`concurrency > 0`), preserving output order.
///
/// On the first terminal failure, requests cancellation on all admitted tasks,
/// stops admitting new items, drains all admitted work, and retains all cleanup
/// failures from drained tasks.
pub fn forEachConcurrent(
    comptime domain: io_types.IoDomainId,
    comptime Item: type,
    concurrency: usize,
    items: []const Item,
    comptime job_fn: anytype,
) effect_mod.Effect(
    outcomes.OwnedSlice(effect_mod.unaryResult(job_fn, Item, "concurrency.forEachConcurrent").Success),
    effect_mod.unaryResult(job_fn, Item, "concurrency.forEachConcurrent").Error,
    effect_mod.unaryResult(job_fn, Item, "concurrency.forEachConcurrent").Environment,
) {
    const Program = comptime effect_mod.unaryResult(job_fn, Item, "concurrency.forEachConcurrent");
    const A = Program.Success;
    const E = Program.Error;
    const R = Program.Environment;
    const Out = outcomes.OwnedSlice(A);

    comptime requireTopologyEnv(R, domain, "concurrency.forEachConcurrent");

    const Slot = struct {
        index: usize = 0,
        active: bool = false,
        task: ?io_topology.TaskHandle = null,
        exit: outcomes.Exit(A, E) = .interrupted,
        ctx: *anyopaque = undefined,
    };

    const GroupContext = struct {
        env: *const R,
        inherited: state.Services,
        domain_io: std.Io,
        items: []const Item,
        next_index: std.atomic.Value(usize),
        failed: std.atomic.Value(bool),
        group_cancel: cancel.Cancellation,
        results: []A,
        filled: []bool,
        mutex: std.Io.Mutex,
        first_failure: ?outcomes.Exit(A, E),
        cleanup: outcomes.CleanupStorage(E),

        fn recordExit(self: *@This(), idx: usize, exit_val: outcomes.Exit(A, E)) void {
            var ex = exit_val;
            self.mutex.lockUncancelable(self.domain_io);
            defer self.mutex.unlock(self.domain_io);

            switch (ex) {
                .success => |v| {
                    if (self.failed.load(.acquire)) {
                        var drop_v = v;
                        outcomes.discardPayload(&drop_v);
                    } else {
                        self.results[idx] = v;
                        self.filled[idx] = true;
                    }
                },
                else => {
                    if (!self.failed.swap(true, .acq_rel)) {
                        self.first_failure = ex;
                        self.group_cancel.request();
                    } else {
                        extractLoserCleanupFailures(A, E, &ex, &self.cleanup);
                    }
                },
            }
        }

        fn workerRun(raw: *anyopaque) void {
            const slot: *Slot = @ptrCast(@alignCast(raw));
            const ctx: *@This() = @ptrCast(@alignCast(slot.ctx));

            while (true) {
                if (ctx.failed.load(.acquire) or ctx.group_cancel.isRequested()) return;
                const idx = ctx.next_index.fetchAdd(1, .acq_rel);
                if (idx >= ctx.items.len) return;

                var svc = ctx.inherited;
                svc.io = ctx.domain_io;
                var active_state: state.State = .{
                    .services = svc,
                    .branch_cancellation = &ctx.group_cancel,
                    .fiber = true,
                };

                const prog = job_fn(ctx.items[idx]);
                const res = async_run.executeEffect(Program, prog, ctx.env, &active_state);
                ctx.recordExit(idx, res);
            }
        }
    };

    const ptr_val: *const anyopaque = if (items.len > 0) @ptrCast(items.ptr) else @ptrFromInt(@alignOf(Item));

    return .{
        .value = .{
            .sequence = .{
                .items = ptr_val,
                .len = items.len,
                .concurrency = concurrency,
            },
        },
        .ready = struct {
            fn ready(
                env: *const R,
                stored: effect_mod.Effect(Out, E, R).Value,
                active: *state.State,
            ) outcomes.Exit(Out, E) {
                const seq = stored.sequence;
                const bound = seq.concurrency orelse 0;
                if (bound == 0) {
                    return .{ .die = outcomes.Defect.init(.invalid_configuration, "concurrency bound must be > 0") };
                }

                const alloc = effect_mod.resolveWorkAllocator(R, env, active.services) orelse {
                    return .{ .die = outcomes.Defect.out_of_memory("forEachConcurrent requires a work region allocator") };
                };

                if (seq.len == 0) {
                    return .{ .success = Out.empty(alloc) };
                }

                const slice_ptr: [*]const Item = @ptrCast(@alignCast(seq.items));
                const slice = slice_ptr[0..seq.len];
                const worker_count = @min(bound, seq.len);

                const results = alloc.alloc(A, seq.len) catch {
                    return .{ .die = outcomes.Defect.out_of_memory("failed to allocate ordered output buffer") };
                };
                const filled = alloc.alloc(bool, seq.len) catch {
                    alloc.free(results);
                    return .{ .die = outcomes.Defect.out_of_memory("failed to allocate completion bitmap") };
                };
                @memset(filled, false);

                const slots = alloc.alloc(Slot, worker_count) catch {
                    alloc.free(filled);
                    alloc.free(results);
                    return .{ .die = outcomes.Defect.out_of_memory("failed to allocate worker slot table") };
                };
                defer alloc.free(slots);
                defer alloc.free(filled);

                const domain_io = env.io.io(domain);
                var ctx: GroupContext = .{
                    .env = env,
                    .inherited = active.services,
                    .domain_io = domain_io,
                    .items = slice,
                    .next_index = .init(0),
                    .failed = .init(false),
                    .group_cancel = cancel.Cancellation.init(),
                    .results = results,
                    .filled = filled,
                    .mutex = .init,
                    .first_failure = null,
                    .cleanup = outcomes.CleanupStorage(E).init(effect_mod.resolveCleanupAllocator(R, env, active.services)),
                };

                var branch_reg: cancel.Cancellation.Registration = undefined;
                var origin_reg: cancel.Cancellation.Registration = undefined;
                var env_reg: cancel.Cancellation.Registration = undefined;
                var linked_branch = false;
                var linked_origin = false;
                var linked_env = false;
                if (active.protection == 0) {
                    if (active.branch_cancellation) |tok| {
                        @constCast(tok).register(&branch_reg, @ptrCast(&ctx.group_cancel), forwardCancelToToken);
                        linked_branch = true;
                    }
                    if (active.origin_cancellation) |tok| {
                        if (tok != active.branch_cancellation) {
                            @constCast(tok).register(&origin_reg, @ptrCast(&ctx.group_cancel), forwardCancelToToken);
                            linked_origin = true;
                        }
                    }
                    if (!active.ignore_environment_cancellation) {
                        if (active.services.cancellation) |tok| {
                            if (tok != active.branch_cancellation and tok != active.origin_cancellation) {
                                @constCast(tok).register(&env_reg, @ptrCast(&ctx.group_cancel), forwardCancelToToken);
                                linked_env = true;
                            }
                        }
                    }
                }
                defer {
                    if (linked_env) env_reg.unregister();
                    if (linked_origin) origin_reg.unregister();
                    if (linked_branch) branch_reg.unregister();
                }

                var admitted: usize = 0;
                var submit_failed = false;
                while (admitted < worker_count) : (admitted += 1) {
                    slots[admitted] = .{
                        .index = admitted,
                        .active = true,
                        .task = null,
                        .ctx = @ptrCast(&ctx),
                    };
                    const task = io_dispatch.onDomain(domain, env.io, .{
                        .data = @ptrCast(&slots[admitted]),
                        .run = GroupContext.workerRun,
                    }) catch {
                        submit_failed = true;
                        ctx.failed.store(true, .release);
                        ctx.group_cancel.request();
                        break;
                    };
                    slots[admitted].task = task;
                }

                // Drain every admitted worker before touching results or returning.
                var i: usize = 0;
                while (i < admitted) : (i += 1) {
                    if (slots[i].task) |*t| {
                        t.await();
                        t.deinit();
                        slots[i].task = null;
                    }
                }

                if (submit_failed or ctx.failed.load(.acquire)) {
                    for (filled, 0..) |is_set, idx| {
                        if (is_set) {
                            outcomes.discardPayload(&results[idx]);
                        }
                    }
                    alloc.free(results);

                    const primary: outcomes.Exit(Out, E) = if (ctx.first_failure) |fail_exit|
                        effect_mod.recastFailureExit(Out, E, fail_exit)
                    else if (submit_failed)
                        .{ .die = outcomes.Defect.init(.provider_unavailable, "IoTopology domain rejected worker admission") }
                    else
                        .interrupted;

                    return async_run.mergeCleanupIntoExit(Out, E, primary, &ctx.cleanup);
                }

                // Check for external cancellation after draining.
                if (ctx.group_cancel.isRequested()) {
                    for (filled, 0..) |is_set, idx| {
                        if (is_set) {
                            outcomes.discardPayload(&results[idx]);
                        }
                    }
                    alloc.free(results);
                    return async_run.mergeCleanupIntoExit(Out, E, .interrupted, &ctx.cleanup);
                }

                return .{ .success = Out.init(alloc, results) };
            }
        }.ready,
    };
}
