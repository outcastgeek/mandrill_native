//! Resource syntax delegates acquisition, registration and close to the
//! canonical `core/resources.zig` bracket and `core/scope.zig` authorities.
const std = @import("std");
const effects = @import("../core/effect.zig");
const outcomes = @import("../core/outcome.zig");
const scopes = @import("../core/scope.zig");
const core_resources = @import("../core/resources.zig");
const rt = @import("../runtime/state.zig");
const diagnostics = @import("../runtime/diagnostics.zig");
const capture_owner = @import("../runtime/capture_owner.zig");
const inference = @import("inference.zig");
const roles = @import("roles.zig");
const ownership = @import("ownership.zig");

fn acquisitionType(comptime supplied: anytype) type {
    roles.validate(roles.recordType(supplied), "resourceBinding", &.{"acquire"}, &.{ "release", "adapter" });
    const Acquire = @TypeOf(roles.get("acquire", supplied));
    inference.requireEffect(Acquire, "resourceBinding.acquire");
    const Release = inference.result(releaseRole(supplied), &.{ Acquire.Success, outcomes.PrimaryOutcome(Acquire.Error) }, "resourceBinding.release");
    if (Release != effects.Effect(void, Acquire.Error, Acquire.Environment)) @compileError("resourceBinding.release requires exact Effect(void,E,R)");
    return Acquire;
}

fn releaseRole(comptime supplied: anytype) releaseRoleType(supplied) {
    const T = roles.recordType(supplied);
    const has_release = roles.has(T, "release");
    const has_adapter = roles.has(T, "adapter");
    if (has_release == has_adapter) @compileError("resourceBinding requires exactly one release role or explicit type adapter");
    if (has_release) return roles.get("release", supplied);
    const Adapter = roles.get("adapter", supplied);
    if (@TypeOf(Adapter) != type or @typeInfo(Adapter) != .@"struct" or !@hasDecl(Adapter, "release")) @compileError("resourceBinding.adapter requires a type with public release evidence");
    return Adapter.release;
}
fn releaseRoleType(comptime supplied: anytype) type {
    const T = roles.recordType(supplied);
    if (roles.has(T, "release") == roles.has(T, "adapter")) @compileError("resourceBinding requires exactly one release role or explicit type adapter");
    if (roles.has(T, "release")) return @TypeOf(roles.get("release", supplied));
    const Adapter = roles.get("adapter", supplied);
    if (@TypeOf(Adapter) != type or @typeInfo(Adapter) != .@"struct" or !@hasDecl(Adapter, "release")) @compileError("resourceBinding.adapter requires a type with public release evidence");
    return @TypeOf(Adapter.release);
}

/// An inert binding definition; acquisition starts only when using executes.
pub fn binding(comptime supplied: anytype) core_resources.ResourceBinding(acquisitionType(supplied).Success, acquisitionType(supplied).Error, acquisitionType(supplied).Environment) {
    const Acquire = acquisitionType(supplied);
    return core_resources.resource(roles.get("acquire", supplied), struct {
        fn release(value: Acquire.Success, primary: outcomes.PrimaryOutcome(Acquire.Error)) effects.Effect(void, Acquire.Error, Acquire.Environment) {
            return releaseRole(supplied)(value, primary);
        }
    }.release);
}

fn usingType(comptime B: type, comptime supplied: anytype) type {
    roles.validate(roles.recordType(supplied), "using", &.{"body"}, &.{});
    if (@typeInfo(B) != .@"struct") @compileError("using requires a ResourceBinding or an already-owned ResourceValue");
    if (@hasDecl(B, "AlreadyOwnedResource")) {
        if (B != core_resources.ResourceValue(B.AlreadyOwnedResource)) @compileError("using rejects forged ResourceValue ownership evidence");
        const Out = inference.unary(roles.get("body", supplied), B, "using.body");
        inference.requireEffect(Out, "using.body");
        return Out;
    }
    if (!@hasDecl(B, "Resource") or !@hasField(B, "acquire")) @compileError("using requires a ResourceBinding or an already-owned ResourceValue");
    const Acquire = @FieldType(B, "acquire");
    inference.requireEffect(Acquire, "using.acquire");
    if (B != core_resources.ResourceBinding(Acquire.Success, Acquire.Error, Acquire.Environment)) @compileError("using rejects forged ResourceBinding ownership evidence");
    const Out = inference.unary(roles.get("body", supplied), core_resources.ResourceValue(B.Resource), "using.body");
    inference.requireEffect(Out, "using.body");
    if (Out != effects.Effect(Out.Success, Acquire.Error, Acquire.Environment)) @compileError("using.body must preserve acquisition E/R; map errors or project environments explicitly");
    return Out;
}

fn capturedUsingType(comptime B: type, comptime T: type, comptime R: type, comptime supplied: anytype) type {
    roles.validate(roles.recordType(supplied), "usingCaptured", &.{"body"}, &.{});
    if (@typeInfo(B) != .@"struct" or !@hasDecl(B, "AlreadyOwnedResource") or B != core_resources.ResourceValue(B.AlreadyOwnedResource)) @compileError("usingCaptured requires an already-owned ResourceValue; establish its outer resource owner first");
    const Out = inference.result(roles.get("body", supplied), &.{ *const T, B, *const R }, "usingCaptured.body");
    inference.requireEffect(Out, "usingCaptured.body");
    if (Out.Environment != R) @compileError("usingCaptured.body environment mismatch; use an explicit projection");
    return Out;
}

/// Capture application inputs for a nested body while borrowing the original
/// ResourceValue. Its enclosing resource owner must cover this body's run.
pub fn usingCaptured(env: anytype, resource: anytype, capture: anytype, comptime supplied: anytype) capturedUsingType(@TypeOf(resource), @TypeOf(capture), @typeInfo(@TypeOf(env)).pointer.child, supplied) {
    const T = @TypeOf(capture);
    const B = @TypeOf(resource);
    const R = @typeInfo(@TypeOf(env)).pointer.child;
    const Out = capturedUsingType(B, T, R, supplied);
    const Stored = struct {
        pub const effect_owned_payload = true;
        inputs: ownership.Capture(T),
        borrowed_resource: B,
        pub fn deinit(self: *@This()) void {
            self.inputs.deinit();
        }
    };
    var seed = effects.Effect(void, Out.Error, R).succeed({});
    return seed.flatMapCapturedOwned(env, Out.Success, Stored{ .inputs = .{ .value = capture }, .borrowed_resource = resource }, struct {
        fn body(stored: *const Stored, _: void, current: *const R) Out {
            return roles.get("body", supplied)(&stored.inputs.value, stored.borrowed_resource, current);
        }
    }.body);
}

/// Reusing an already-owned ResourceValue invokes its body without another
/// acquisition, registration or release. The surrounding owner stays in charge.
pub inline fn using(resource: anytype, comptime supplied: anytype) usingType(@TypeOf(resource), supplied) {
    const B = @TypeOf(resource);
    const Out = usingType(B, supplied);
    if (comptime @typeInfo(B) == .@"struct" and @hasDecl(B, "AlreadyOwnedResource")) {
        return roles.get("body", supplied)(resource);
    }
    return effects.EffectBuilder(Out.Error, Out.Environment).using(resource, roles.get("body", supplied));
}

fn validateScopeType(comptime ScopePtr: type, comptime E: type, comptime operation: []const u8) type {
    comptime {
        const p = switch (@typeInfo(ScopePtr)) {
            .pointer => |info| info,
            else => @compileError(operation ++ " requires *Scope(E, domain)"),
        };
        if (p.size != .one or p.attrs.@"const") @compileError(operation ++ " requires mutable *Scope(E, domain)");
        const S = p.child;
        if (@typeInfo(S) != .@"struct" or !@hasDecl(S, "io_domain") or !@hasDecl(S, "Error")) {
            @compileError(operation ++ " requires the canonical core.scope.Scope(E, domain)");
        }
        if (S != scopes.Scope(E, S.io_domain)) {
            @compileError(operation ++ " scope error type mismatch");
        }
        return S;
    }
}

fn capturedAcquireType(comptime T: type, comptime R: type, comptime supplied: anytype) type {
    roles.validate(roles.recordType(supplied), "scopeAcquire", &.{ "acquire", "release" }, &.{});
    const Acquire = inference.result(roles.get("acquire", supplied), &.{ *const T, *const R }, "scopeAcquire.acquire");
    inference.requireEffect(Acquire, "scopeAcquire.acquire");
    if (Acquire.Environment != R) @compileError("scopeAcquire.acquire environment mismatch; use an explicit projection");
    if (ownership.containsOwned(Acquire.Success)) @compileError("scopeAcquire must expose a borrowed resource handle; keep owning values inside their scope");
    const Release = inference.result(roles.get("release", supplied), &.{ *const T, Acquire.Success, *const R }, "scopeAcquire.release");
    if (Release != effects.Effect(void, Acquire.Error, R)) @compileError("scopeAcquire.release requires exact Effect(void,E,R)");
    return Acquire;
}

fn mergeCleanupExit(
    comptime A: type,
    comptime E: type,
    body_exit: outcomes.Exit(A, E),
    cleanup_storage: *outcomes.CleanupStorage(E),
) outcomes.Exit(A, E) {
    if (cleanup_storage.isEmpty()) return body_exit;
    var body = body_exit;
    return switch (body) {
        .success => |*val| blk: {
            outcomes.discardPayload(val);
            break :blk .{ .finalization_failed = cleanup_storage.intoFinalization(.succeeded) };
        },
        .fail => |err| .{ .finalization_failed = cleanup_storage.intoFinalization(.{ .failed = err }) },
        .die => |defect| .{ .finalization_failed = cleanup_storage.intoFinalization(.{ .defected = defect }) },
        .interrupted => .{ .finalization_failed = cleanup_storage.intoFinalization(.was_interrupted) },
        .finalization_failed => |*existing| blk: {
            var combined = outcomes.CleanupStorage(E).init(existing.allocator orelse cleanup_storage.allocator);
            const primary = existing.primary;
            combined.append(existing.first);
            var cur = existing.rest;
            while (cur) |node| {
                const next = node.next;
                combined.append(node.failure);
                if (existing.allocator) |alloc| alloc.destroy(node);
                cur = next;
            }
            combined.omitted += existing.omitted;
            existing.rest = null;
            existing.tail = null;

            if (cleanup_storage.first) |first_outer| {
                combined.append(first_outer);
                cleanup_storage.first = null;
            }
            var outer_cur = cleanup_storage.rest;
            while (outer_cur) |node| {
                const next = node.next;
                combined.append(node.failure);
                if (cleanup_storage.allocator) |alloc| alloc.destroy(node);
                outer_cur = next;
            }
            combined.omitted += cleanup_storage.omitted;
            cleanup_storage.rest = null;
            cleanup_storage.tail = null;
            cleanup_storage.count = 0;
            cleanup_storage.omitted = 0;
            cleanup_storage.overflow_recorded = false;
            break :blk .{ .finalization_failed = combined.intoFinalization(primary) };
        },
    };
}

/// Move runtime inputs once into `R.memory` storage. Successful registrations
/// retain the cleanup node in `FramePool(.cleanup)` (or regional cleanup storage)
/// independently of the returned description's lifetime.
pub fn acquire(env: anytype, scope: anytype, capture: anytype, comptime supplied: anytype) capturedAcquireType(@TypeOf(capture), @typeInfo(@TypeOf(env)).pointer.child, supplied) {
    const T = @TypeOf(capture);
    const R = @typeInfo(@TypeOf(env)).pointer.child;
    const Acquire = capturedAcquireType(T, R, supplied);
    const A = Acquire.Success;
    const E = Acquire.Error;
    const ScopeT = comptime validateScopeType(@TypeOf(scope), E, "scopeAcquire");
    const Stored = ownership.Capture(T);
    const StoredOwner = capture_owner.Owner(Stored);

    const FinalizerNode = struct {
        cell: core_resources.CleanupCell(@This()) = undefined,
        stored: StoredOwner,
        value: A,
        env: *const R,
        services: rt.Services,

        fn run(raw: *anyopaque) outcomes.Exit(void, E) {
            const self: *@This() = @ptrCast(@alignCast(raw));
            var stored = self.stored;
            const val = self.value;
            const run_env = self.env;
            const svcs = self.services;
            var cell = self.cell;

            var rel_state: rt.State = .{ .services = svcs, .protection = 1 };
            var rel_prog = roles.get("release", supplied)(&stored.borrow().value, val, run_env);
            defer rel_prog.deinit();
            const exit_val = rel_prog.runWithState(run_env, &rel_state);

            stored.deinit();
            cell.deinit();
            return exit_val;
        }
    };

    const CaptureBox = struct {
        pub const effect_owned_payload = true;
        scope_ptr: *ScopeT,
        stored: StoredOwner,
        pub fn deinit(self: *@This()) void {
            self.stored.deinit();
        }
    };

    const svcs = rt.services(R, env);
    const work_alloc = effects.resolveWorkAllocator(R, env, svcs) orelse {
        var abandoned = Stored{ .value = capture };
        abandoned.deinit();
        return Acquire.die(outcomes.Defect.init(.invalid_configuration, diagnostics.missing_runtime_storage));
    };

    const Node = struct {
        header: rt.DescriptionNode,
        box: CaptureBox,

        fn destroy(header: *rt.DescriptionNode) void {
            const node: *@This() = @alignCast(@fieldParentPtr("header", header));
            node.box.deinit();
            header.allocator.destroy(node);
        }

        fn ready(run_env: *const R, stored_val: Acquire.Value, state: *rt.State) outcomes.Exit(A, E) {
            const node: *const @This() = @ptrCast(@alignCast(stored_val.borrowed));
            const retained = node.box.stored.retainClone();
            var fin_cell = core_resources.CleanupCell(FinalizerNode).allocate(R, run_env, state.services, .{
                .stored = retained,
                .value = undefined,
                .env = run_env,
                .services = state.services,
            }) catch |err| {
                var dropped = retained;
                dropped.deinit();
                return .{
                    .die = switch (err) {
                        error.CleanupOverflow => outcomes.Defect.cleanup_overflow(diagnostics.cleanup_overflow),
                        error.MissingRuntimeStorage => outcomes.Defect.init(.invalid_configuration, diagnostics.missing_runtime_storage),
                    },
                };
            };

            state.protection += 1;
            var acq_prog = roles.get("acquire", supplied)(&fin_cell.ptr().stored.borrow().value, run_env);
            defer acq_prog.deinit();
            const acq_exit = acq_prog.runWithState(run_env, state);
            if (acq_exit != .success) {
                state.protection -= 1;
                fin_cell.ptr().stored.deinit();
                fin_cell.deinit();
                return acq_exit;
            }

            const resource_val = acq_exit.success;
            const fin_node = fin_cell.ptr();
            fin_node.cell = fin_cell;
            fin_node.value = resource_val;

            node.box.scope_ptr.register(.{
                .data = @ptrCast(fin_node),
                .run = FinalizerNode.run,
            }) catch |reg_err| {
                var rel_prog = roles.get("release", supplied)(&fin_node.stored.borrow().value, resource_val, run_env);
                defer rel_prog.deinit();
                var rel_exit = rel_prog.runWithState(run_env, state);
                state.protection -= 1;
                fin_node.stored.deinit();
                fin_cell.deinit();

                const base_exit: outcomes.Exit(A, E) = switch (reg_err) {
                    error.ScopeClosing => .interrupted,
                    error.ScopeClosed => .{ .die = outcomes.Defect.init(.invalid_configuration, "scope already closed") },
                    error.CapacityExceeded, error.OutOfMemory => .{
                        .die = outcomes.Defect.cleanup_overflow(diagnostics.cleanup_overflow),
                    },
                };
                if (rel_exit == .success) return base_exit;
                const cleanup_alloc = effects.resolveCleanupAllocator(R, run_env, state.services);
                var storage = outcomes.CleanupStorage(E).init(cleanup_alloc);
                storage.appendExit(void, &rel_exit);
                return mergeCleanupExit(A, E, base_exit, &storage);
            };

            state.protection -= 1;
            return .{ .success = resource_val };
        }
    };

    const stored_owner = StoredOwner.create(work_alloc, .{ .value = capture }) catch {
        return Acquire.die(outcomes.Defect.out_of_memory(diagnostics.allocation_failed));
    };
    const node = work_alloc.create(Node) catch {
        var abandoned = stored_owner;
        abandoned.deinit();
        return Acquire.die(outcomes.Defect.out_of_memory(diagnostics.allocation_failed));
    };
    node.* = .{
        .header = .{
            .previous = null,
            .allocator = work_alloc,
            .destroy = Node.destroy,
            .origin = .effect,
        },
        .box = .{
            .scope_ptr = scope,
            .stored = stored_owner,
        },
    };
    return .{
        .value = .{ .borrowed = @ptrCast(node) },
        .ready = Node.ready,
        .ownership = &node.header,
    };
}

fn finalizerType(comptime T: type, comptime R: type, comptime supplied: anytype) type {
    roles.validate(roles.recordType(supplied), "registerFinalizer", &.{"run"}, &.{});
    const Unit = inference.result(roles.get("run", supplied), &.{ *const T, *const R }, "registerFinalizer.run");
    inference.requireEffect(Unit, "registerFinalizer.run");
    if (Unit.Success != void or Unit.Environment != R) @compileError("registerFinalizer.run requires exact Effect(void,E,R)");
    return Unit;
}

pub fn finalizer(env: anytype, scope: anytype, capture: anytype, comptime supplied: anytype) finalizerType(@TypeOf(capture), @typeInfo(@TypeOf(env)).pointer.child, supplied) {
    const T = @TypeOf(capture);
    const R = @typeInfo(@TypeOf(env)).pointer.child;
    const Unit = finalizerType(T, R, supplied);
    return acquire(env, scope, capture, .{
        .acquire = struct {
            fn start(_: *const T, _: *const R) Unit {
                return Unit.succeed({});
            }
        }.start,
        .release = struct {
            fn release(stored: *const T, _: void, current: *const R) Unit {
                return roles.get("run", supplied)(stored, current);
            }
        }.release,
    });
}

fn resourceType(comptime T: type, comptime R: type, comptime supplied: anytype) type {
    roles.validate(roles.recordType(supplied), "resourceCaptured", &.{ "acquire", "body", "release" }, &.{});
    const Acquire = inference.result(roles.get("acquire", supplied), &.{ *const T, *const R }, "resourceCaptured.acquire");
    inference.requireEffect(Acquire, "resourceCaptured.acquire");
    const Out = inference.result(roles.get("body", supplied), &.{ *const T, Acquire.Success, *const R }, "resourceCaptured.body");
    inference.requireEffect(Out, "resourceCaptured.body");
    if (Acquire.Environment != R or Out.Environment != R or Acquire.Error != Out.Error) @compileError("resourceCaptured acquisition/body E/R mismatch; map errors or project environments explicitly");
    if (inference.result(roles.get("release", supplied), &.{ *const T, Acquire.Success, inference.primaryInput(roles.get("release", supplied), 2, Out.Error), *const R }, "resourceCaptured.release") != effects.Effect(void, Out.Error, R)) @compileError("resourceCaptured.release requires exact Effect(void,E,R)");
    return Out;
}

pub fn bracket(env: anytype, capture: anytype, comptime supplied: anytype) resourceType(@TypeOf(capture), @typeInfo(@TypeOf(env)).pointer.child, supplied) {
    const T = @TypeOf(capture);
    const R = @typeInfo(@TypeOf(env)).pointer.child;
    const Out = resourceType(T, R, supplied);
    const Acquire = inference.result(roles.get("acquire", supplied), &.{ *const T, *const R }, "resourceCaptured.acquire");
    const A = Acquire.Success;
    const B = Out.Success;
    const E = Out.Error;
    const Unit = effects.Effect(void, E, R);
    const PrimaryArg = inference.primaryInput(roles.get("release", supplied), 2, E);
    const Stored = ownership.Capture(T);

    const svcs = rt.services(R, env);
    const work_alloc = effects.resolveWorkAllocator(R, env, svcs) orelse {
        var abandoned = Stored{ .value = capture };
        abandoned.deinit();
        return Out.die(outcomes.Defect.init(.invalid_configuration, diagnostics.missing_runtime_storage));
    };

    const Node = struct {
        const NodeSelf = @This();
        header: rt.DescriptionNode,
        payload: Stored,

        fn destroy(header: *rt.DescriptionNode) void {
            const node: *NodeSelf = @alignCast(@fieldParentPtr("header", header));
            node.payload.deinit();
            header.allocator.destroy(node);
        }

        const Frame = struct {
            cell: core_resources.CleanupCell(@This()) = undefined,
            parent: *Out.Job,
            node: *const NodeSelf,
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
                    const err_exit = effects.recastFailureExit(B, E, frame.acq_exit);
                    var cell = frame.cell;
                    cell.deinit();
                    return parent.finish(err_exit);
                }
                frame.resource_val = frame.acq_exit.success;
                const body_prog = roles.get("body", supplied)(&frame.node.payload.value, frame.resource_val, frame.parent.env);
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
                const rel_prog = if (comptime PrimaryArg == *const outcomes.PrimaryOutcome(E))
                    roles.get("release", supplied)(&frame.node.payload.value, frame.resource_val, &frame.primary, frame.parent.env)
                else
                    roles.get("release", supplied)(&frame.node.payload.value, frame.resource_val, frame.primary, frame.parent.env);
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
                    if (frame.rel_exit == .success) break :blk frame.use_exit;
                    const cleanup_alloc = effects.resolveCleanupAllocator(R, parent.env, state.services);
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
            const cell = core_resources.CleanupCell(Frame).allocate(R, parent.env, state.services, .{
                .parent = parent,
                .node = node,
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
            const acq_prog = roles.get("acquire", supplied)(&node.payload.value, parent.env);
            frame.acq_job = .{
                .program = acq_prog,
                .owned = acq_prog.ownership,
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
        var abandoned = Stored{ .value = capture };
        abandoned.deinit();
        return Out.die(outcomes.Defect.out_of_memory(diagnostics.allocation_failed));
    };
    node.* = .{
        .header = .{
            .previous = null,
            .allocator = work_alloc,
            .destroy = Node.destroy,
            .origin = .effect,
        },
        .payload = .{ .value = capture },
    };
    return .{
        .value = .{ .borrowed = @ptrCast(node) },
        .start = Node.start,
        .ownership = &node.header,
    };
}

fn scopedType(comptime T: type, comptime R: type, comptime supplied: anytype) type {
    roles.validate(roles.recordType(supplied), "scopedCaptured", &.{"body"}, &.{});
    const Body = inference.info(roles.get("body", supplied), "scopedCaptured.body");
    const Out = Body.return_type orelse @compileError("scopedCaptured.body requires a concrete Effect return or a Dsl(E,R) anchor");
    inference.requireEffect(Out, "scopedCaptured.body");
    if (Out.Environment != R) @compileError("scopedCaptured.body environment mismatch; use an explicit projection");
    const ScopeT = core_resources.ScopeFor(Out.Error, R);
    if (inference.result(roles.get("body", supplied), &.{ *const T, *ScopeT, *const R }, "scopedCaptured.body") != Out) @compileError("scopedCaptured.body result mismatch");
    return Out;
}

pub fn scoped(env: anytype, capture: anytype, comptime supplied: anytype) scopedType(@TypeOf(capture), @typeInfo(@TypeOf(env)).pointer.child, supplied) {
    const T = @TypeOf(capture);
    const R = @typeInfo(@TypeOf(env)).pointer.child;
    const Out = scopedType(T, R, supplied);
    const ScopeT = core_resources.ScopeFor(Out.Error, R);
    const Stored = ownership.Capture(T);
    return core_resources.scopedCaptured(Out.Success, Out.Error, R, env, Stored{ .value = capture }, struct {
        fn body(stored: *const Stored, scope: *ScopeT, current: *const R) Out {
            return roles.get("body", supplied)(&stored.value, scope, current);
        }
    }.body);
}
