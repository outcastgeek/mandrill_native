//! Scoped resource management (`ResourceValue`, `ResourceBinding`, `resource`,
//! `acquireRelease`, `acquireReleaseOwned`, `scopeAcquire`, `scoped`,
//! `scopedCaptured`) built on `core/scope.zig` with strict `FramePool(.cleanup)`
//! isolation.
//!
//! When `R` declares `frames: RunFrames` or `cleanup_frames: FramePool(.cleanup)`,
//! all bracket and finalizer frames are reserved EXCLUSIVELY from `FramePool(.cleanup)`
//! prior to acquisition so work-pool exhaustion can NEVER starve cleanup.

const std = @import("std");
const mem_frame = @import("../memory/frame.zig");
const io_types = @import("../io/types.zig");
const rt = @import("../runtime/state.zig");
const diagnostics = @import("../runtime/diagnostics.zig");
const outcomes = @import("outcome.zig");
const scope_mod = @import("scope.zig");
const core_effect = @import("effect.zig");

const Effect = core_effect.Effect;

/// Derive the compile-time `IoDomainId` for scopes operating in environment `R`.
/// Only the consuming application chooses the control domain via `R.io` (`IoTopology`).
pub fn scopeDomainFor(comptime R: type) io_types.IoDomainId {
    if (R != void and @typeInfo(R) == .@"struct" and @hasField(R, "io")) {
        const IoField = @FieldType(R, "io");
        if (@typeInfo(IoField) == .@"struct" and
            @hasDecl(IoField, "control_domain") and
            @TypeOf(IoField.control_domain) == io_types.IoDomainId)
        {
            return IoField.control_domain;
        }
    }
    @compileError("scopeDomainFor requires consumer environment R to declare `io: IoTopology` with `control_domain: IoDomainId`");
}

/// Canonical `Scope` type associated with error `E` and environment `R`.
pub fn ScopeFor(comptime E: type, comptime R: type) type {
    return scope_mod.Scope(E, scopeDomainFor(R));
}

/// Non-owning handle to a resource already owned by an enclosing bracket or `Scope`.
pub fn ResourceValue(comptime A: type) type {
    return struct {
        pub const AlreadyOwnedResource = A;
        value: A,
    };
}

/// Lazy acquisition paired with its typed cleanup release callback.
pub fn ResourceBinding(comptime A: type, comptime E: type, comptime R: type) type {
    return struct {
        pub const Resource = A;
        pub const Error = E;
        pub const Environment = R;

        acquire: Effect(A, E, R),
        release: *const fn (A, outcomes.PrimaryOutcome(E)) Effect(void, E, R),
    };
}

/// Pair an acquisition `Effect(A, E, R)` with a release callback to build a `ResourceBinding`.
/// Supports release signatures `fn (A) Effect(void, E, R)`,
/// `fn (A, PrimaryOutcome(E)) Effect(void, E, R)`, and
/// `fn (A, *const PrimaryOutcome(E)) Effect(void, E, R)`.
pub fn resource(
    comptime acquisition: anytype,
    comptime release_fn: anytype,
) ResourceBinding(@TypeOf(acquisition).Success, @TypeOf(acquisition).Error, @TypeOf(acquisition).Environment) {
    const Acquire = @TypeOf(acquisition);
    if (comptime !core_effect.isEffect(Acquire)) {
        @compileError("resource requires an Effect acquisition; got " ++ @typeName(Acquire));
    }
    const A = Acquire.Success;
    const E = Acquire.Error;
    const R = Acquire.Environment;
    const Unit = Effect(void, E, R);
    const Primary = outcomes.PrimaryOutcome(E);
    const info = comptime core_effect.fnInfo(release_fn, "resource.release");

    comptime {
        if (info.param_types.len == 1) {
            const Out = core_effect.unaryResult(release_fn, A, "resource.release");
            core_effect.requireEffect(Out, E, R, "resource.release");
            if (Out.Success != void) @compileError("resource.release must return Effect(void, E, R)");
        } else if (info.param_types.len == 2) {
            const P1 = if (info.param_types[1] == *const Primary) *const Primary else Primary;
            const Out = core_effect.resultType(release_fn, &.{ A, P1 }, "resource.release");
            core_effect.requireEffect(Out, E, R, "resource.release");
            if (Out.Success != void) @compileError("resource.release must return Effect(void, E, R)");
        } else {
            @compileError("resource.release expects 1 or 2 parameters");
        }
    }

    const Adapter = struct {
        fn call(val: A, primary: Primary) Unit {
            if (comptime info.param_types.len == 1) {
                return release_fn(val);
            }
            if (comptime info.param_types[1] == *const Primary) {
                return release_fn(val, &primary);
            }
            return release_fn(val, primary);
        }
    };

    return .{
        .acquire = acquisition,
        .release = Adapter.call,
    };
}

/// Infer the resulting Effect type for `acquireRelease`.
pub fn AcquireReleaseResult(comptime Acquire: type, comptime use_fn: anytype) type {
    comptime {
        if (!core_effect.isEffect(Acquire)) {
            @compileError("acquireRelease requires an Effect acquisition; got " ++ @typeName(Acquire));
        }
        const Out = core_effect.continuationResult(use_fn, Acquire.Success, Acquire.Environment, "acquireRelease.use");
        core_effect.requireEffect(Out, Acquire.Error, Acquire.Environment, "acquireRelease.use");
        return Out;
    }
}

fn validateReleaseCallback(
    comptime A: type,
    comptime E: type,
    comptime R: type,
    comptime release_fn: anytype,
    comptime require_primary_outcome: bool,
    comptime operation: []const u8,
) void {
    comptime {
        const Primary = outcomes.PrimaryOutcome(E);
        const info = core_effect.fnInfo(release_fn, operation);
        const Out = switch (info.param_types.len) {
            1 => if (!require_primary_outcome)
                core_effect.unaryResult(release_fn, A, operation)
            else
                @compileError(operation ++ " finalizer must accept (A, PrimaryOutcome(E)) [, *const R]"),
            2 => blk: {
                const p1 = info.param_types[1] orelse @compileError(operation ++ " finalizer parameter type must be concrete");
                if (!require_primary_outcome and p1 == *const R) {
                    break :blk core_effect.resultType(release_fn, &.{ A, *const R }, operation);
                }
                if (p1 == *const Primary) {
                    break :blk core_effect.resultType(release_fn, &.{ A, *const Primary }, operation);
                }
                if (p1 == Primary) {
                    break :blk core_effect.resultType(release_fn, &.{ A, Primary }, operation);
                }
                @compileError(operation ++ " finalizer must accept (A, PrimaryOutcome(E)) [, *const R]");
            },
            3 => blk: {
                const p1 = info.param_types[1] orelse @compileError(operation ++ " finalizer parameter type must be concrete");
                if (p1 != Primary and p1 != *const Primary) {
                    @compileError(operation ++ " finalizer must accept (A, PrimaryOutcome(E)) [, *const R]");
                }
                break :blk core_effect.resultType(release_fn, &.{ A, p1, *const R }, operation);
            },
            else => @compileError(operation ++ " finalizer must accept (A, PrimaryOutcome(E)) [, *const R]"),
        };
        core_effect.requireEffect(Out, E, R, operation);
        if (Out.Success != void) {
            @compileError(operation ++ " must return Effect(void, E, R)");
        }
    }
}

fn invokeRelease(
    comptime A: type,
    comptime E: type,
    comptime R: type,
    comptime release_fn: anytype,
    val: A,
    primary: *const outcomes.PrimaryOutcome(E),
    env: *const R,
) Effect(void, E, R) {
    const Primary = outcomes.PrimaryOutcome(E);
    const info = comptime core_effect.fnInfo(release_fn, "release");
    return switch (comptime info.param_types.len) {
        1 => release_fn(val),
        2 => blk: {
            if (comptime info.param_types[1].? == *const R) {
                break :blk release_fn(val, env);
            }
            if (comptime info.param_types[1].? == *const Primary) {
                break :blk release_fn(val, primary);
            }
            break :blk release_fn(val, primary.*);
        },
        3 => blk: {
            if (comptime info.param_types[1].? == *const Primary) {
                break :blk release_fn(val, primary, env);
            }
            break :blk release_fn(val, primary.*, env);
        },
        else => unreachable,
    };
}

/// Cleanup frame storage strictly isolated to `FramePool(.cleanup)` when declared
/// on `R`, falling back only to `R.memory`'s cleanup/regional allocator.
/// NEVER allocates from `FramePool(.work)` or any ambient allocator.
pub fn CleanupCell(comptime T: type) type {
    return union(enum) {
        const Self = @This();

        pooled: mem_frame.PinnedCell(T),
        regional: struct {
            ptr: *T,
            allocator: std.mem.Allocator,
        },

        pub fn allocate(
            comptime R: type,
            env: *const R,
            active_services: rt.Services,
            initial: T,
        ) error{ CleanupOverflow, MissingRuntimeStorage }!Self {
            if (core_effect.cleanupFramePool(R, env)) |pool| {
                var reservation = pool.reserve(T) catch return error.CleanupOverflow;
                return .{ .pooled = reservation.initialize(initial) };
            }
            const alloc = core_effect.resolveCleanupAllocator(R, env, active_services) orelse
                return error.MissingRuntimeStorage;
            const allocated = alloc.create(T) catch return error.CleanupOverflow;
            allocated.* = initial;
            return .{ .regional = .{ .ptr = allocated, .allocator = alloc } };
        }

        pub fn ptr(self: Self) *T {
            return switch (self) {
                .pooled => |cell| cell.getPtr(),
                .regional => |reg| reg.ptr,
            };
        }

        pub fn deinit(self: *Self) void {
            switch (self.*) {
                .pooled => |*cell| cell.deinit(null),
                .regional => |reg| reg.allocator.destroy(reg.ptr),
            }
            self.* = undefined;
        }
    };
}

/// Merge primary body exit with accumulated cleanup failures without dropping
/// either the primary outcome or any recorded finalizer failure.
fn mergeCleanupExit(
    comptime A: type,
    comptime E: type,
    body_exit: outcomes.Exit(A, E),
    cleanup_storage: *outcomes.CleanupStorage(E),
) outcomes.Exit(A, E) {
    if (cleanup_storage.isEmpty()) {
        return body_exit;
    }

    var body = body_exit;
    switch (body) {
        .success => |*val| {
            outcomes.discardPayload(val);
            return .{ .finalization_failed = cleanup_storage.intoFinalization(.succeeded) };
        },
        .fail => |err| {
            return .{ .finalization_failed = cleanup_storage.intoFinalization(.{ .failed = err }) };
        },
        .die => |defect| {
            return .{ .finalization_failed = cleanup_storage.intoFinalization(.{ .defected = defect }) };
        },
        .interrupted => {
            return .{ .finalization_failed = cleanup_storage.intoFinalization(.was_interrupted) };
        },
        .finalization_failed => |*existing| {
            var combined = outcomes.CleanupStorage(E).init(existing.allocator orelse cleanup_storage.allocator);
            const primary = existing.primary;
            combined.append(existing.first);
            var cur = existing.rest;
            while (cur) |node| {
                const next = node.next;
                combined.append(node.failure);
                if (existing.allocator) |alloc| {
                    alloc.destroy(node);
                }
                cur = next;
            }
            combined.omitted += existing.omitted;
            existing.rest = null;
            existing.tail = null;

            // Append outer cleanup failures after inner ones.
            if (cleanup_storage.first) |first_outer| {
                combined.append(first_outer);
                cleanup_storage.first = null;
            }
            var outer_cur = cleanup_storage.rest;
            while (outer_cur) |node| {
                const next = node.next;
                combined.append(node.failure);
                if (cleanup_storage.allocator) |alloc| {
                    alloc.destroy(node);
                }
                outer_cur = next;
            }
            combined.omitted += cleanup_storage.omitted;
            cleanup_storage.rest = null;
            cleanup_storage.tail = null;
            cleanup_storage.count = 0;
            cleanup_storage.omitted = 0;
            cleanup_storage.overflow_recorded = false;

            return .{ .finalization_failed = combined.intoFinalization(primary) };
        },
    }
}

/// Bracket acquisition, use, and guaranteed uninterruptible release.
/// Reserves its cleanup frame strictly from `FramePool(.cleanup)` (or regional
/// cleanup storage) BEFORE acquiring the resource so work exhaustion can never
/// prevent teardown.
pub fn acquireRelease(
    comptime acquire: anytype,
    comptime use_fn: anytype,
    comptime release_fn: anytype,
) AcquireReleaseResult(@TypeOf(acquire), use_fn) {
    const Acquire = @TypeOf(acquire);
    const A = Acquire.Success;
    const E = Acquire.Error;
    const R = Acquire.Environment;
    const Out = comptime AcquireReleaseResult(Acquire, use_fn);
    const B = Out.Success;
    const Unit = Effect(void, E, R);
    comptime validateReleaseCallback(A, E, R, release_fn, true, "acquireRelease.release");

    const Adapter = struct {
        const Frame = struct {
            cell: CleanupCell(@This()) = undefined,
            parent: *Out.Job,
            resource_val: A = undefined,
            acq_job: Acquire.Job = undefined,
            acq_exit: outcomes.Exit(A, E) = undefined,
            use_job: Out.Job = undefined,
            use_exit: outcomes.Exit(B, E) = undefined,
            rel_job: Unit.Job = undefined,
            rel_exit: outcomes.Exit(void, E) = undefined,
            primary: outcomes.PrimaryOutcome(E) = .succeeded,

            fn acquired(state: *rt.State, raw: ?*anyopaque) rt.Step {
                const frame: *@This() = @ptrCast(@alignCast(raw.?));
                state.protection -= 1;

                if (frame.acq_exit != .success) {
                    const parent = frame.parent;
                    const err_exit = core_effect.recastFailureExit(B, E, frame.acq_exit);
                    var cell = frame.cell;
                    cell.deinit();
                    return parent.finish(err_exit);
                }

                frame.resource_val = frame.acq_exit.success;
                if (state.cancelled()) {
                    frame.use_exit = .interrupted;
                    return bodyDone(state, raw);
                }
                const body_prog = core_effect.callContinuation(use_fn, frame.resource_val, frame.parent.env);
                frame.use_job = .{
                    .program = body_prog,
                    .owned = body_prog.ownership,
                    .inherited = state.services,
                    .env = frame.parent.env,
                    .sink = .{
                        .output = &frame.use_exit,
                        .next_step = .{ .data = @ptrCast(frame), .advance = bodyDone },
                    },
                };
                return frame.use_job.step();
            }

            fn bodyDone(state: *rt.State, raw: ?*anyopaque) rt.Step {
                const frame: *@This() = @ptrCast(@alignCast(raw.?));
                state.protection += 1;
                frame.primary = frame.use_exit.primaryOutcome();
                const rel_prog = invokeRelease(A, E, R, release_fn, frame.resource_val, &frame.primary, frame.parent.env);
                frame.rel_job = .{
                    .program = rel_prog,
                    .owned = rel_prog.ownership,
                    .inherited = state.services,
                    .env = frame.parent.env,
                    .sink = .{
                        .output = &frame.rel_exit,
                        .next_step = .{ .data = @ptrCast(frame), .advance = released },
                    },
                };
                return frame.rel_job.step();
            }

            fn released(state: *rt.State, raw: ?*anyopaque) rt.Step {
                const frame: *@This() = @ptrCast(@alignCast(raw.?));
                state.protection -= 1;
                const parent = frame.parent;
                const final_exit = blk: {
                    if (frame.rel_exit == .success) {
                        if (frame.use_exit == .success and state.cancelled()) {
                            var dropped = frame.use_exit;
                            dropped.deinit();
                            break :blk .interrupted;
                        }
                        break :blk frame.use_exit;
                    }
                    const cleanup_alloc = core_effect.resolveCleanupAllocator(R, parent.env, state.services);
                    var storage = outcomes.CleanupStorage(E).init(cleanup_alloc);
                    storage.appendExit(void, &frame.rel_exit);
                    break :blk mergeCleanupExit(B, E, frame.use_exit, &storage);
                };
                var cell = frame.cell;
                cell.deinit();
                return parent.finish(final_exit);
            }
        };

        fn start(state: *rt.State, parent: *Out.Job) rt.Step {
            if (comptime !core_effect.hasCleanupFramePool(R) and !core_effect.hasMemoryCapability(R)) {
                // Pure memory-free bracket (e.g. R == void): zero heap allocation.
                state.protection += 1;
                const acq_exit = acquire.runWithState(parent.env, state);
                state.protection -= 1;
                if (acq_exit != .success) {
                    return parent.finish(core_effect.recastFailureExit(B, E, acq_exit));
                }
                const res_val = acq_exit.success;
                var body_prog = core_effect.callContinuation(use_fn, res_val, parent.env);
                defer body_prog.deinit();
                const use_exit = body_prog.runWithState(parent.env, state);

                state.protection += 1;
                const primary = use_exit.primaryOutcome();
                var rel_prog = invokeRelease(A, E, R, release_fn, res_val, &primary, parent.env);
                defer rel_prog.deinit();
                var rel_exit = rel_prog.runWithState(parent.env, state);
                state.protection -= 1;

                if (rel_exit == .success) return parent.finish(use_exit);
                var storage = outcomes.CleanupStorage(E).init(null);
                storage.appendExit(void, &rel_exit);
                return parent.finish(mergeCleanupExit(B, E, use_exit, &storage));
            }

            // Reserve cleanup frame BEFORE acquisition so teardown is guaranteed capacity.
            const cell = CleanupCell(Frame).allocate(R, parent.env, state.services, .{
                .parent = parent,
            }) catch |err| {
                const defect = switch (err) {
                    error.CleanupOverflow => outcomes.Defect.cleanup_overflow(diagnostics.cleanup_overflow),
                    error.MissingRuntimeStorage => outcomes.Defect.init(.invalid_configuration, diagnostics.missing_runtime_storage),
                };
                return parent.finish(.{ .die = defect });
            };
            const frame = cell.ptr();
            frame.cell = cell;

            state.protection += 1;
            frame.acq_job = .{
                .program = acquire.borrow(),
                .inherited = state.services,
                .env = parent.env,
                .sink = .{
                    .output = &frame.acq_exit,
                    .next_step = .{ .data = @ptrCast(frame), .advance = Frame.acquired },
                },
            };
            return frame.acq_job.step();
        }
    };

    return .{ .start = Adapter.start };
}

/// Bracket a runtime-owned `*Effect(A, E, R)` acquisition with `use_fn` and
/// `release_fn`. Consumes `acquire.*`, stores it strictly in `R.memory`'s work
/// allocator, and isolates the cleanup frame in `FramePool(.cleanup)`.
pub fn acquireReleaseOwned(
    acquire: anytype,
    env: anytype,
    comptime use_fn: anytype,
    comptime release_fn: anytype,
) AcquireReleaseResult(@typeInfo(@TypeOf(acquire)).pointer.child, use_fn) {
    const Acquire = @typeInfo(@TypeOf(acquire)).pointer.child;
    const A = Acquire.Success;
    const E = Acquire.Error;
    const R = Acquire.Environment;
    const Out = comptime AcquireReleaseResult(Acquire, use_fn);
    const B = Out.Success;
    const Unit = Effect(void, E, R);
    comptime validateReleaseCallback(A, E, R, release_fn, true, "acquireReleaseOwned.release");
    comptime core_effect.requireWorkMemory(R, "resources.acquireReleaseOwned");

    const svcs = rt.services(R, env);
    const work_alloc = core_effect.resolveWorkAllocator(R, env, svcs) orelse {
        acquire.deinit();
        return Out.die(outcomes.Defect.init(.invalid_configuration, diagnostics.missing_runtime_storage));
    };

    const Node = struct {
        header: rt.DescriptionNode,
        acq_prog: Acquire,

        fn destroy(header: *rt.DescriptionNode) void {
            const node: *@This() = @alignCast(@fieldParentPtr("header", header));
            header.allocator.destroy(node);
        }

        fn resolve(run_env: *const R, stored: Out.Value) rt.Services {
            const node: *const @This() = @ptrCast(@alignCast(stored.borrowed));
            return node.acq_prog.resolveServices(run_env);
        }

        const Frame = struct {
            cell: CleanupCell(@This()) = undefined,
            parent: *Out.Job,
            resource_val: A = undefined,
            acq_job: Acquire.Job = undefined,
            acq_exit: outcomes.Exit(A, E) = undefined,
            use_job: Out.Job = undefined,
            use_exit: outcomes.Exit(B, E) = undefined,
            rel_job: Unit.Job = undefined,
            rel_exit: outcomes.Exit(void, E) = undefined,
            primary: outcomes.PrimaryOutcome(E) = .succeeded,

            fn acquired(state: *rt.State, raw: ?*anyopaque) rt.Step {
                const frame: *@This() = @ptrCast(@alignCast(raw.?));
                state.protection -= 1;

                if (frame.acq_exit != .success) {
                    const parent = frame.parent;
                    const err_exit = core_effect.recastFailureExit(B, E, frame.acq_exit);
                    var cell = frame.cell;
                    cell.deinit();
                    return parent.finish(err_exit);
                }

                frame.resource_val = frame.acq_exit.success;
                if (state.cancelled()) {
                    frame.use_exit = .interrupted;
                    return bodyDone(state, raw);
                }
                const body_prog = core_effect.callContinuation(use_fn, frame.resource_val, frame.parent.env);
                frame.use_job = .{
                    .program = body_prog,
                    .owned = body_prog.ownership,
                    .inherited = state.services,
                    .env = frame.parent.env,
                    .sink = .{
                        .output = &frame.use_exit,
                        .next_step = .{ .data = @ptrCast(frame), .advance = bodyDone },
                    },
                };
                return frame.use_job.step();
            }

            fn bodyDone(state: *rt.State, raw: ?*anyopaque) rt.Step {
                const frame: *@This() = @ptrCast(@alignCast(raw.?));
                state.protection += 1;
                frame.primary = frame.use_exit.primaryOutcome();
                const rel_prog = invokeRelease(A, E, R, release_fn, frame.resource_val, &frame.primary, frame.parent.env);
                frame.rel_job = .{
                    .program = rel_prog,
                    .owned = rel_prog.ownership,
                    .inherited = state.services,
                    .env = frame.parent.env,
                    .sink = .{
                        .output = &frame.rel_exit,
                        .next_step = .{ .data = @ptrCast(frame), .advance = released },
                    },
                };
                return frame.rel_job.step();
            }

            fn released(state: *rt.State, raw: ?*anyopaque) rt.Step {
                const frame: *@This() = @ptrCast(@alignCast(raw.?));
                state.protection -= 1;
                const parent = frame.parent;
                const final_exit = blk: {
                    if (frame.rel_exit == .success) {
                        if (frame.use_exit == .success and state.cancelled()) {
                            var dropped = frame.use_exit;
                            dropped.deinit();
                            break :blk .interrupted;
                        }
                        break :blk frame.use_exit;
                    }
                    const cleanup_alloc = core_effect.resolveCleanupAllocator(R, parent.env, state.services);
                    var storage = outcomes.CleanupStorage(E).init(cleanup_alloc);
                    storage.appendExit(void, &frame.rel_exit);
                    break :blk mergeCleanupExit(B, E, frame.use_exit, &storage);
                };
                var cell = frame.cell;
                cell.deinit();
                return parent.finish(final_exit);
            }
        };

        fn start(state: *rt.State, parent: *Out.Job) rt.Step {
            const node: *const @This() = @ptrCast(@alignCast(parent.program.value.borrowed));
            const cell = CleanupCell(Frame).allocate(R, parent.env, state.services, .{
                .parent = parent,
            }) catch |err| {
                const defect = switch (err) {
                    error.CleanupOverflow => outcomes.Defect.cleanup_overflow(diagnostics.cleanup_overflow),
                    error.MissingRuntimeStorage => outcomes.Defect.init(.invalid_configuration, diagnostics.missing_runtime_storage),
                };
                return parent.finish(.{ .die = defect });
            };
            const frame = cell.ptr();
            frame.cell = cell;

            state.protection += 1;
            frame.acq_job = .{
                .program = node.acq_prog.borrow(),
                .inherited = state.services,
                .env = parent.env,
                .sink = .{
                    .output = &frame.acq_exit,
                    .next_step = .{ .data = @ptrCast(frame), .advance = Frame.acquired },
                },
            };
            return frame.acq_job.step();
        }
    };

    const node = work_alloc.create(Node) catch {
        acquire.deinit();
        return Out.die(outcomes.Defect.out_of_memory(diagnostics.allocation_failed));
    };
    node.* = .{
        .header = .{
            .concurrent_safe = acquire.concurrentSafe(),
            .previous = acquire.ownership,
            .allocator = work_alloc,
            .destroy = Node.destroy,
            .origin = .effect,
        },
        .acq_prog = acquire.borrow(),
    };
    acquire.* = undefined;
    return .{
        .value = .{ .borrowed = @ptrCast(node) },
        .start = Node.start,
        .ownership = &node.header,
    };
}

fn validateScopePointer(comptime ScopePtr: type, comptime E: type, comptime operation: []const u8) type {
    comptime {
        const ptr_info = switch (@typeInfo(ScopePtr)) {
            .pointer => |p| p,
            else => @compileError(operation ++ " requires *Scope(E, domain); got " ++ @typeName(ScopePtr)),
        };
        if (ptr_info.size != .one or ptr_info.attrs.@"const") {
            @compileError(operation ++ " requires mutable *Scope(E, domain)");
        }
        const S = ptr_info.child;
        if (@typeInfo(S) != .@"struct" or !@hasDecl(S, "io_domain") or !@hasDecl(S, "Error")) {
            @compileError(operation ++ " requires *core.scope.Scope(E, domain); got " ++ @typeName(ScopePtr));
        }
        if (S != scope_mod.Scope(E, S.io_domain)) {
            @compileError(operation ++ " scope error type mismatch; expected Scope(" ++ @typeName(E) ++ ", ...)");
        }
        return S;
    }
}

/// Acquire a resource uninterruptibly and register its release finalizer on
/// `scope_ptr` using an isolated `CleanupCell` (backed by `FramePool(.cleanup)`
/// when declared on `R`). If registration fails (e.g. scope already closing),
/// immediately releases the resource uninterruptibly so nothing leaks.
pub fn scopeAcquire(
    comptime acquire: anytype,
    scope_ptr: anytype,
    comptime release_fn: anytype,
) @TypeOf(acquire) {
    const Acquire = @TypeOf(acquire);
    const A = Acquire.Success;
    const E = Acquire.Error;
    const R = Acquire.Environment;
    const ScopeT = comptime validateScopePointer(@TypeOf(scope_ptr), E, "scopeAcquire");
    comptime validateReleaseCallback(A, E, R, release_fn, false, "scopeAcquire.release");

    const FinalizerNode = struct {
        cell: CleanupCell(@This()) = undefined,
        value: A,
        env: *const R,
        services: rt.Services,

        fn run(raw: *anyopaque) outcomes.Exit(void, E) {
            const self: *@This() = @ptrCast(@alignCast(raw));
            const val = self.value;
            const env = self.env;
            const svcs = self.services;
            var cell = self.cell;

            var rel_state: rt.State = .{
                .services = svcs,
                .protection = 1,
            };
            const primary: outcomes.PrimaryOutcome(E) = .succeeded;
            var rel_prog = invokeRelease(A, E, R, release_fn, val, &primary, env);
            defer rel_prog.deinit();
            const exit_val = rel_prog.runWithState(env, &rel_state);

            cell.deinit();
            return exit_val;
        }
    };

    return .{
        .value = .{ .borrowed = @ptrCast(scope_ptr) },
        .ready = struct {
            fn ready(env: *const R, stored: Acquire.Value, state: *rt.State) outcomes.Exit(A, E) {
                const sc: *ScopeT = @ptrCast(@alignCast(@constCast(stored.borrowed)));

                // Reserve the cleanup finalizer cell BEFORE acquisition so release is guaranteed capacity.
                var cell = CleanupCell(FinalizerNode).allocate(R, env, state.services, .{
                    .value = undefined,
                    .env = env,
                    .services = state.services,
                }) catch |err| {
                    return .{
                        .die = switch (err) {
                            error.CleanupOverflow => outcomes.Defect.cleanup_overflow(diagnostics.cleanup_overflow),
                            error.MissingRuntimeStorage => outcomes.Defect.init(.invalid_configuration, diagnostics.missing_runtime_storage),
                        },
                    };
                };

                state.protection += 1;
                const acq_exit = acquire.runWithState(env, state);
                if (acq_exit != .success) {
                    state.protection -= 1;
                    cell.deinit();
                    return acq_exit;
                }

                const resource_val = acq_exit.success;
                const fin_node = cell.ptr();
                fin_node.cell = cell;
                fin_node.value = resource_val;

                sc.register(.{
                    .data = @ptrCast(fin_node),
                    .run = FinalizerNode.run,
                }) catch |reg_err| {
                    // Registration failed: release immediately while still protected so nothing leaks!
                    cell.deinit();
                    const primary: outcomes.PrimaryOutcome(E) = switch (reg_err) {
                        error.ScopeClosing, error.ScopeClosed => .was_interrupted,
                        error.CapacityExceeded, error.OutOfMemory => .{
                            .defected = outcomes.Defect.cleanup_overflow(diagnostics.cleanup_overflow),
                        },
                    };
                    var rel_prog = invokeRelease(A, E, R, release_fn, resource_val, &primary, env);
                    defer rel_prog.deinit();
                    var rel_exit = rel_prog.runWithState(env, state);
                    state.protection -= 1;

                    const base_exit: outcomes.Exit(A, E) = switch (reg_err) {
                        error.ScopeClosing, error.ScopeClosed => .interrupted,
                        error.CapacityExceeded, error.OutOfMemory => .{
                            .die = outcomes.Defect.cleanup_overflow(diagnostics.cleanup_overflow),
                        },
                    };
                    if (rel_exit == .success) return base_exit;

                    const cleanup_alloc = core_effect.resolveCleanupAllocator(R, env, state.services);
                    var storage = outcomes.CleanupStorage(E).init(cleanup_alloc);
                    storage.appendExit(void, &rel_exit);
                    return mergeCleanupExit(A, E, base_exit, &storage);
                };

                state.protection -= 1;
                return .{ .success = resource_val };
            }
        }.ready,
    };
}

/// Open a `ScopeFor(E, R)`, run `body(&scope)` or `body(&scope, env)`, and drain
/// all registered finalizers in strict LIFO order under uninterruptible protection
/// before returning. Cleanup failures are preserved on `.finalization_failed`.
pub fn scoped(
    comptime A: type,
    comptime E: type,
    comptime R: type,
    comptime body: anytype,
) Effect(A, E, R) {
    const ScopeT = ScopeFor(E, R);
    const Out = Effect(A, E, R);
    comptime {
        const Res = core_effect.continuationResult(body, *ScopeT, R, "Effect.scoped");
        core_effect.requireEffect(Res, E, R, "Effect.scoped");
        if (Res.Success != A) {
            @compileError("Effect.scoped body success type mismatch");
        }
    }

    return .{
        .ready = struct {
            fn ready(env: *const R, _: Out.Value, state: *rt.State) outcomes.Exit(A, E) {
                const ScopePoolT = scope_mod.ScopePool(E, scopeDomainFor(R));
                const cleanup_alloc = core_effect.resolveCleanupAllocator(R, env, state.services);
                if (comptime R != void and @typeInfo(R) == .@"struct" and @hasField(R, "scopes") and @FieldType(R, "scopes") == ScopePoolT) {
                    var lease = env.scopes.tryCheckout() catch {
                        return .{ .die = outcomes.Defect.cleanup_overflow(diagnostics.cleanup_overflow) };
                    };
                    defer lease.release();

                    var body_prog = core_effect.callContinuation(body, lease.scope(), env);
                    defer body_prog.deinit();
                    const body_exit = body_prog.runWithState(env, state);

                    state.protection += 1;
                    var cleanup_storage = outcomes.CleanupStorage(E).init(cleanup_alloc);
                    lease.scope().drain(&cleanup_storage);
                    state.protection -= 1;

                    return mergeCleanupExit(A, E, body_exit, &cleanup_storage);
                }

                const io = state.services.io orelse return .{
                    .die = outcomes.Defect.init(.provider_unavailable, diagnostics.provider_unavailable),
                };
                const alloc = cleanup_alloc orelse return .{
                    .die = outcomes.Defect.init(.invalid_configuration, diagnostics.missing_runtime_storage),
                };

                var scope_inst = ScopeT.init(alloc, io);
                defer scope_inst.deinit();

                var body_prog = core_effect.callContinuation(body, &scope_inst, env);
                defer body_prog.deinit();
                const body_exit = body_prog.runWithState(env, state);

                state.protection += 1;
                var cleanup_storage = outcomes.CleanupStorage(E).init(alloc);
                scope_inst.drain(&cleanup_storage);
                state.protection -= 1;

                return mergeCleanupExit(A, E, body_exit, &cleanup_storage);
            }
        }.ready,
    };
}

/// Open a `ScopeFor(E, R)` while retaining a moved runtime `capture` inside a
/// `DescriptionNode` backed strictly by `R.memory`'s work allocator.
/// `body` receives `(*const Capture, *ScopeFor(E, R))` or `(*const Capture, *ScopeFor(E, R), *const R)`.
pub fn scopedCaptured(
    comptime A: type,
    comptime E: type,
    comptime R: type,
    env: *const R,
    capture: anytype,
    comptime body: anytype,
) Effect(A, E, R) {
    const ScopeT = ScopeFor(E, R);
    const Capture = @TypeOf(capture);
    const Out = Effect(A, E, R);
    const info = comptime core_effect.fnInfo(body, "resources.scopedCaptured");
    comptime {
        core_effect.requireWorkMemory(R, "resources.scopedCaptured");
        core_effect.requireCleanupMemory(R, "resources.scopedCaptured");
        const Res = if (info.param_types.len == 3)
            core_effect.resultType(body, &.{ *const Capture, *ScopeT, *const R }, "resources.scopedCaptured")
        else
            core_effect.resultType(body, &.{ *const Capture, *ScopeT }, "resources.scopedCaptured");
        core_effect.requireEffect(Res, E, R, "resources.scopedCaptured");
        if (Res.Success != A) {
            @compileError("resources.scopedCaptured body success type mismatch");
        }
    }

    const svcs = rt.services(R, env);
    const work_alloc = core_effect.resolveWorkAllocator(R, env, svcs) orelse {
        var abandoned = capture;
        outcomes.discardPayload(&abandoned);
        return Out.die(outcomes.Defect.init(.invalid_configuration, diagnostics.missing_runtime_storage));
    };

    const Node = struct {
        header: rt.DescriptionNode,
        payload: Capture,

        fn destroy(header: *rt.DescriptionNode) void {
            const node: *@This() = @alignCast(@fieldParentPtr("header", header));
            outcomes.discardPayload(&node.payload);
            header.allocator.destroy(node);
        }

        fn ready(run_env: *const R, stored: Out.Value, state: *rt.State) outcomes.Exit(A, E) {
            const node: *const @This() = @ptrCast(@alignCast(stored.borrowed));
            const io = state.services.io orelse return .{
                .die = outcomes.Defect.init(.provider_unavailable, diagnostics.provider_unavailable),
            };
            const cleanup_alloc = core_effect.resolveCleanupAllocator(R, run_env, state.services) orelse return .{
                .die = outcomes.Defect.init(.invalid_configuration, diagnostics.missing_runtime_storage),
            };

            var scope_inst = ScopeT.init(cleanup_alloc, io);
            defer scope_inst.deinit();

            var body_prog = if (comptime info.param_types.len == 3)
                body(&node.payload, &scope_inst, run_env)
            else
                body(&node.payload, &scope_inst);
            defer body_prog.deinit();
            const body_exit = body_prog.runWithState(run_env, state);

            state.protection += 1;
            var cleanup_storage = outcomes.CleanupStorage(E).init(cleanup_alloc);
            scope_inst.drain(&cleanup_storage);
            state.protection -= 1;

            return mergeCleanupExit(A, E, body_exit, &cleanup_storage);
        }
    };

    const node = work_alloc.create(Node) catch {
        var abandoned = capture;
        outcomes.discardPayload(&abandoned);
        return Out.die(outcomes.Defect.out_of_memory(diagnostics.allocation_failed));
    };
    node.* = .{
        .header = .{
            .previous = null,
            .allocator = work_alloc,
            .destroy = Node.destroy,
            .origin = .effect,
        },
        .payload = capture,
    };
    return .{
        .value = .{ .borrowed = @ptrCast(node) },
        .ready = Node.ready,
        .ownership = &node.header,
    };
}
