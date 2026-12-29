//! Scoped service construction and dependency composition (`Layer`).
//!
//! `Layer(Input, E, Output)` lazily builds a service `Output` inside a `Scope`
//! from environment `Input`, registering cleanup finalizers in `core/scope.zig`
//! and preserving the enclosing consumer's `R.memory` and `R.io` via
//! `provision.preserveEnclosingServices` (`Services.inherit`).

const std = @import("std");
const rt = @import("../runtime/state.zig");
const diagnostics = @import("../runtime/diagnostics.zig");
const outcomes = @import("outcome.zig");
const core_effect = @import("effect.zig");
const provision = @import("provision.zig");
const resources = @import("resources.zig");

const Effect = core_effect.Effect;

/// Comptime check recognizing an exact `Layer(Input, E, Output)` type.
pub fn isLayer(comptime T: type) bool {
    if (@typeInfo(T) != .@"struct") return false;
    if (!@hasDecl(T, "Environment") or !@hasDecl(T, "Error") or !@hasDecl(T, "Service")) return false;
    if (@TypeOf(T.Environment) != type or @TypeOf(T.Error) != type or @TypeOf(T.Service) != type) return false;
    return T == Layer(T.Environment, T.Error, T.Service);
}

/// Scoped service layer constructing `Output` from `Input` with expected error `E`.
///
/// Layer outputs must be borrowed dependency records or handles; owning resources
/// must register their release with the layer's `Scope` via `Layer.scoped`.
pub fn Layer(comptime Input: type, comptime E: type, comptime Output: type) type {
    if (outcomes.ownsPayload(Output)) {
        @compileError("Layer service type must be a borrowed record or handle; register owning resources in Scope via Layer.scoped");
    }

    return struct {
        const Self = @This();

        /// Required input environment type.
        pub const Environment = Input;
        /// Expected application-failure type.
        pub const Error = E;
        /// Produced service type.
        pub const Service = Output;
        /// Scope owning resources acquired while building this Layer.
        pub const Scope = resources.ScopeFor(E, Input);
        /// Underlying build Effect for this Layer.
        pub const Build = Effect(Output, E, Input);

        build_fn: *const fn (*Scope) Build,

        /// Materialize the scoped build `Effect(Output, E, Input)` into `scope`.
        pub fn build(comptime self: Self, scope: *Scope) Build {
            return self.build_fn(scope);
        }

        /// Construct a Layer that succeeds immediately with a comptime service value.
        pub fn succeed(comptime value: Output) Self {
            return .{
                .build_fn = struct {
                    fn buildLayer(_: *Scope) Build {
                        return Build.succeed(value);
                    }
                }.buildLayer,
            };
        }

        /// Lift an existing `Effect(Output, E, Input)` into a Layer without registering cleanup.
        pub fn fromEffect(comptime program: Build) Self {
            return .{
                .build_fn = struct {
                    fn buildLayer(_: *Scope) Build {
                        return program;
                    }
                }.buildLayer,
            };
        }

        /// Construct a scoped Layer that acquires `Output` uninterruptibly and registers
        /// `release` on the Layer's `Scope` with `FramePool(.cleanup)` isolation.
        pub fn scoped(comptime acquire: Build, comptime release: anytype) Self {
            return .{
                .build_fn = struct {
                    fn buildLayer(scope: *Scope) Build {
                        return resources.scopeAcquire(acquire, scope, release);
                    }
                }.buildLayer,
            };
        }

        /// Combine two independent Layers sharing `Input` and `E` into a single Layer
        /// whose service value is produced by `combine(left_service, right_service)`.
        pub fn merge(
            comptime self: Self,
            comptime right: anytype,
            comptime combine: anytype,
        ) Layer(Input, E, core_effect.resultType(combine, &.{ Output, @TypeOf(right).Service }, "Layer.merge")) {
            const Right = @TypeOf(right);
            comptime {
                if (!isLayer(Right)) {
                    @compileError("Layer.merge requires another Layer; got " ++ @typeName(Right));
                }
                if (Right.Environment != Input or Right.Error != E) {
                    @compileError("Layer.merge requires matching Input environment and Error types");
                }
            }
            const Merged = comptime core_effect.resultType(combine, &.{ Output, Right.Service }, "Layer.merge");
            const RightBuild = Effect(Right.Service, E, Input);
            const Out = Effect(Merged, E, Input);

            const Adapter = struct {
                const Frame = struct {
                    cell: core_effect.WorkCell(@This()) = undefined,
                    parent: *Out.Job,
                    scope: *Scope,
                    left_job: Build.Job = undefined,
                    right_job: RightBuild.Job = undefined,
                    left_exit: outcomes.Exit(Output, E) = undefined,
                    right_exit: outcomes.Exit(Right.Service, E) = undefined,

                    fn leftDone(state: *rt.State, raw: ?*anyopaque) rt.Step {
                        const frame: *@This() = @ptrCast(@alignCast(raw.?));
                        if (frame.left_exit != .success) {
                            const parent = frame.parent;
                            const err_exit = core_effect.recastFailureExit(Merged, E, frame.left_exit);
                            var cell = frame.cell;
                            cell.deinit();
                            return parent.finish(err_exit);
                        }
                        if (state.cancelled()) {
                            const parent = frame.parent;
                            var cell = frame.cell;
                            cell.deinit();
                            return parent.finish(.interrupted);
                        }
                        const right_prog = right.build(frame.scope);
                        frame.right_job = .{
                            .program = right_prog,
                            .owned = right_prog.ownership,
                            .inherited = state.services,
                            .env = frame.parent.env,
                            .sink = .{
                                .output = &frame.right_exit,
                                .next_step = .{ .data = @ptrCast(frame), .advance = rightDone },
                            },
                        };
                        return frame.right_job.step();
                    }

                    fn rightDone(_: *rt.State, raw: ?*anyopaque) rt.Step {
                        const frame: *@This() = @ptrCast(@alignCast(raw.?));
                        const parent = frame.parent;
                        const res: outcomes.Exit(Merged, E) = switch (frame.right_exit) {
                            .success => |rval| .{ .success = combine(frame.left_exit.success, rval) },
                            else => core_effect.recastFailureExit(Merged, E, frame.right_exit),
                        };
                        var cell = frame.cell;
                        cell.deinit();
                        return parent.finish(res);
                    }
                };

                fn start(state: *rt.State, parent: *Out.Job) rt.Step {
                    const scope: *Scope = @ptrCast(@alignCast(@constCast(parent.program.value.borrowed)));
                    if (comptime !core_effect.hasMemoryCapability(Input)) {
                        var left_prog = self.build(scope);
                        defer left_prog.deinit();
                        const left_exit = left_prog.runWithState(parent.env, state);
                        if (left_exit != .success) {
                            return parent.finish(core_effect.recastFailureExit(Merged, E, left_exit));
                        }
                        if (state.cancelled()) return parent.finish(.interrupted);
                        var right_prog = right.build(scope);
                        defer right_prog.deinit();
                        const right_exit = right_prog.runWithState(parent.env, state);
                        if (right_exit != .success) {
                            return parent.finish(core_effect.recastFailureExit(Merged, E, right_exit));
                        }
                        return parent.finish(.{ .success = combine(left_exit.success, right_exit.success) });
                    }

                    const cell = core_effect.WorkCell(Frame).allocate(Input, parent.env, state.services, .{
                        .parent = parent,
                        .scope = scope,
                    }) catch |err| {
                        const defect = switch (err) {
                            error.OutOfMemory => outcomes.Defect.out_of_memory(diagnostics.allocation_failed),
                            error.MissingRuntimeStorage => outcomes.Defect.init(.invalid_configuration, diagnostics.missing_runtime_storage),
                        };
                        return parent.finish(.{ .die = defect });
                    };
                    const frame = cell.ptr();
                    frame.cell = cell;
                    const left_prog = self.build(scope);
                    frame.left_job = .{
                        .program = left_prog,
                        .owned = left_prog.ownership,
                        .inherited = state.services,
                        .env = parent.env,
                        .sink = .{
                            .output = &frame.left_exit,
                            .next_step = .{ .data = @ptrCast(frame), .advance = Frame.leftDone },
                        },
                    };
                    return frame.left_job.step();
                }

                fn buildMerged(scope: *Scope) Out {
                    return .{
                        .value = .{ .borrowed = @ptrCast(scope) },
                        .start = start,
                    };
                }
            };

            return .{ .build_fn = Adapter.buildMerged };
        }

        /// Vertically compose `self` (`Input -> Output`) into `second` (`Output -> Out2`),
        /// producing `Layer(Input, E, Out2)` while strictly preserving `Input`'s
        /// `R.memory` and `R.io` via `Services.inherit`.
        pub fn provide(
            comptime self: Self,
            comptime second: anytype,
        ) Layer(Input, E, @TypeOf(second).Service) {
            const Second = @TypeOf(second);
            comptime {
                if (!isLayer(Second)) {
                    @compileError("Layer.provide requires another Layer; got " ++ @typeName(Second));
                }
                if (Second.Environment != Output or Second.Error != E) {
                    @compileError("Layer.provide requires second layer's Environment to match Output and Error to match E");
                }
            }
            const Out2 = Second.Service;
            const NextBuild = Effect(Out2, E, Output);
            const Out = Effect(Out2, E, Input);
            const SecondScope = Second.Scope;
            const same_scope = (Scope == SecondScope);

            const ChildScopeHolder = struct {
                cell: resources.CleanupCell(@This()) = undefined,
                child_scope: SecondScope,
                cleanup_alloc: ?std.mem.Allocator,

                fn drainFinalizer(raw: *anyopaque) outcomes.Exit(void, E) {
                    const holder: *@This() = @ptrCast(@alignCast(raw));
                    var storage = outcomes.CleanupStorage(E).init(holder.cleanup_alloc);
                    holder.child_scope.drain(&storage);
                    holder.child_scope.deinit();
                    var cell = holder.cell;
                    cell.deinit();
                    if (storage.isEmpty()) return .{ .success = {} };
                    return .{ .finalization_failed = storage.intoFinalization(.succeeded) };
                }
            };

            const Adapter = struct {
                const Frame = struct {
                    cell: core_effect.WorkCell(@This()) = undefined,
                    parent: *Out.Job,
                    scope: *Scope,
                    saved_services: rt.Services,
                    first_job: Build.Job = undefined,
                    first_exit: outcomes.Exit(Output, E) = undefined,
                    next_job: NextBuild.Job = undefined,
                    next_exit: outcomes.Exit(Out2, E) = undefined,

                    fn firstDone(state: *rt.State, raw: ?*anyopaque) rt.Step {
                        const frame: *@This() = @ptrCast(@alignCast(raw.?));
                        if (frame.first_exit != .success) {
                            state.services = frame.saved_services;
                            const parent = frame.parent;
                            const err_exit = core_effect.recastFailureExit(Out2, E, frame.first_exit);
                            var cell = frame.cell;
                            cell.deinit();
                            return parent.finish(err_exit);
                        }
                        if (state.cancelled()) {
                            state.services = frame.saved_services;
                            const parent = frame.parent;
                            var cell = frame.cell;
                            cell.deinit();
                            return parent.finish(.interrupted);
                        }

                        const next_scope: *SecondScope = if (comptime same_scope)
                            frame.scope
                        else blk: {
                            const io = state.services.io orelse {
                                state.services = frame.saved_services;
                                const parent = frame.parent;
                                var cell = frame.cell;
                                cell.deinit();
                                return parent.finish(.{ .die = outcomes.Defect.init(.provider_unavailable, diagnostics.provider_unavailable) });
                            };
                            const cleanup_alloc = core_effect.resolveCleanupAllocator(Input, frame.parent.env, state.services) orelse {
                                state.services = frame.saved_services;
                                const parent = frame.parent;
                                var cell = frame.cell;
                                cell.deinit();
                                return parent.finish(.{ .die = outcomes.Defect.init(.invalid_configuration, diagnostics.missing_runtime_storage) });
                            };
                            var holder_cell = resources.CleanupCell(ChildScopeHolder).allocate(Input, frame.parent.env, state.services, .{
                                .child_scope = SecondScope.init(cleanup_alloc, io),
                                .cleanup_alloc = cleanup_alloc,
                            }) catch |err| {
                                state.services = frame.saved_services;
                                const parent = frame.parent;
                                var cell = frame.cell;
                                cell.deinit();
                                return parent.finish(.{
                                    .die = switch (err) {
                                        error.CleanupOverflow => outcomes.Defect.cleanup_overflow(diagnostics.cleanup_overflow),
                                        error.MissingRuntimeStorage => outcomes.Defect.init(.invalid_configuration, diagnostics.missing_runtime_storage),
                                    },
                                });
                            };
                            const holder = holder_cell.ptr();
                            holder.cell = holder_cell;
                            frame.scope.register(.{
                                .data = @ptrCast(holder),
                                .run = ChildScopeHolder.drainFinalizer,
                            }) catch {
                                holder.child_scope.deinit();
                                holder_cell.deinit();
                                state.services = frame.saved_services;
                                const parent = frame.parent;
                                var cell = frame.cell;
                                cell.deinit();
                                return parent.finish(.{ .die = outcomes.Defect.cleanup_overflow(diagnostics.cleanup_overflow) });
                            };
                            break :blk &holder.child_scope;
                        };

                        const next_prog = second.build(next_scope);
                        const preserved = provision.preserveEnclosingServices(
                            frame.saved_services,
                            next_prog.resolveServices(&frame.first_exit.success),
                        );
                        state.services = preserved;
                        frame.next_job = .{
                            .program = next_prog,
                            .owned = next_prog.ownership,
                            .inherited = preserved,
                            .env = &frame.first_exit.success,
                            .sink = .{
                                .output = &frame.next_exit,
                                .next_step = .{ .data = @ptrCast(frame), .advance = nextDone },
                            },
                        };
                        return frame.next_job.step();
                    }

                    fn nextDone(state: *rt.State, raw: ?*anyopaque) rt.Step {
                        const frame: *@This() = @ptrCast(@alignCast(raw.?));
                        state.services = frame.saved_services;
                        const parent = frame.parent;
                        const res = frame.next_exit;
                        var cell = frame.cell;
                        cell.deinit();
                        return parent.finish(res);
                    }
                };

                fn start(state: *rt.State, parent: *Out.Job) rt.Step {
                    const scope: *Scope = @ptrCast(@alignCast(@constCast(parent.program.value.borrowed)));
                    const saved = state.services;
                    const outer_svcs = provision.preserveEnclosingServices(saved, rt.services(Input, parent.env));

                    if (comptime !core_effect.hasMemoryCapability(Input)) {
                        var first_prog = self.build(scope);
                        defer first_prog.deinit();
                        const first_exit = first_prog.runWithState(parent.env, state);
                        if (first_exit != .success) {
                            return parent.finish(core_effect.recastFailureExit(Out2, E, first_exit));
                        }
                        if (state.cancelled()) return parent.finish(.interrupted);

                        if (comptime same_scope) {
                            var next_prog = second.build(scope);
                            defer next_prog.deinit();
                            const preserved = provision.preserveEnclosingServices(
                                outer_svcs,
                                next_prog.resolveServices(&first_exit.success),
                            );
                            state.services = preserved;
                            defer state.services = saved;
                            return parent.finish(next_prog.runWithState(&first_exit.success, state));
                        } else {
                            return parent.finish(.{ .die = outcomes.Defect.init(.invalid_configuration, diagnostics.missing_runtime_storage) });
                        }
                    }

                    const cell = core_effect.WorkCell(Frame).allocate(Input, parent.env, outer_svcs, .{
                        .parent = parent,
                        .scope = scope,
                        .saved_services = saved,
                    }) catch |err| {
                        const defect = switch (err) {
                            error.OutOfMemory => outcomes.Defect.out_of_memory(diagnostics.allocation_failed),
                            error.MissingRuntimeStorage => outcomes.Defect.init(.invalid_configuration, diagnostics.missing_runtime_storage),
                        };
                        return parent.finish(.{ .die = defect });
                    };
                    const frame = cell.ptr();
                    frame.cell = cell;
                    const first_prog = self.build(scope);
                    frame.first_job = .{
                        .program = first_prog,
                        .owned = first_prog.ownership,
                        .inherited = outer_svcs,
                        .env = parent.env,
                        .sink = .{
                            .output = &frame.first_exit,
                            .next_step = .{ .data = @ptrCast(frame), .advance = Frame.firstDone },
                        },
                    };
                    return frame.first_job.step();
                }

                fn buildComposed(scope: *Scope) Out {
                    return .{
                        .value = .{ .borrowed = @ptrCast(scope) },
                        .start = start,
                    };
                }
            };

            return .{ .build_fn = Adapter.buildComposed };
        }

        /// Open a `Scope`, build this Layer's `Output` service into it, run `program`
        /// with that service while strictly preserving `Input`'s `R.memory` and `R.io`,
        /// and drain the `Scope` in strict LIFO order before returning.
        pub fn provideTo(
            comptime self: Self,
            comptime program: anytype,
        ) Effect(@TypeOf(program).Success, E, Input) {
            const Body = @TypeOf(program);
            comptime core_effect.requireEffect(Body, E, Output, "Layer.provideTo");
            const B = Body.Success;
            const Out = Effect(B, E, Input);

            const Adapter = struct {
                fn runScoped(scope: *Scope, outer_env: *const Input) Out {
                    _ = outer_env;
                    return .{
                        .value = .{ .borrowed = @ptrCast(scope) },
                        .ready = struct {
                            fn ready(env: *const Input, stored: Out.Value, state: *rt.State) outcomes.Exit(B, E) {
                                const sc: *Scope = @ptrCast(@alignCast(@constCast(stored.borrowed)));
                                const saved = state.services;
                                const outer_svcs = provision.preserveEnclosingServices(saved, rt.services(Input, env));

                                var build_prog = self.build(sc);
                                defer build_prog.deinit();
                                const built_exit = build_prog.runWithState(env, state);
                                if (built_exit != .success) {
                                    return core_effect.recastFailureExit(B, E, built_exit);
                                }
                                if (state.cancelled()) return .interrupted;

                                const preserved = provision.preserveEnclosingServices(
                                    outer_svcs,
                                    program.resolveServices(&built_exit.success),
                                );
                                state.services = preserved;
                                defer state.services = saved;

                                return program.runWithState(&built_exit.success, state);
                            }
                        }.ready,
                    };
                }
            };

            return resources.scoped(B, E, Input, Adapter.runScoped);
        }
    };
}
