//! Core Effect combinators: transformation, sequencing, error recovery,
//! aggregation, scheduling (`retry`/`repeat`), and interruption control.
//!
//! Budgeted environments (`R` with `memory` or `FramePool(.work)`) allocate
//! trampoline frames strictly from `FramePool(.work)` / `R.memory` with zero
//! ambient allocation. Pure memory-free environments (`R == void`) execute
//! zero-allocation on the iterative trampoline.

const std = @import("std");
const rt = @import("../runtime/state.zig");
const diagnostics = @import("../runtime/diagnostics.zig");
const outcomes = @import("outcome.zig");
const core_effect = @import("effect.zig");

const Effect = core_effect.Effect;

/// Infer the mapped success type `B` for `Effect.map`.
pub fn MapSuccess(comptime Source: type, comptime f: anytype) type {
    comptime {
        if (!core_effect.isEffect(Source)) {
            @compileError("Effect.map requires an Effect; got " ++ @typeName(Source));
        }
        return core_effect.continuationResult(f, Source.Success, Source.Environment, "Effect.map");
    }
}

/// Infer the resulting Effect type for `Effect.flatMap`.
pub fn FlatMapResult(comptime Source: type, comptime f: anytype) type {
    comptime {
        if (!core_effect.isEffect(Source)) {
            @compileError("Effect.flatMap requires an Effect; got " ++ @typeName(Source));
        }
        const Out = core_effect.continuationResult(f, Source.Success, Source.Environment, "Effect.flatMap");
        core_effect.requireEffect(Out, Source.Error, Source.Environment, "Effect.flatMap");
        return Out;
    }
}

/// Infer the mapped error type `E2` for `Effect.mapError`.
pub fn MapErrorType(comptime Source: type, comptime f: anytype) type {
    comptime {
        if (!core_effect.isEffect(Source)) {
            @compileError("Effect.mapError requires an Effect; got " ++ @typeName(Source));
        }
        return core_effect.continuationResult(f, Source.Error, Source.Environment, "Effect.mapError");
    }
}

/// Infer the resulting Effect type for `Effect.catchAll`.
pub fn CatchAllResult(comptime Source: type, comptime f: anytype) type {
    comptime {
        if (!core_effect.isEffect(Source)) {
            @compileError("Effect.catchAll requires an Effect; got " ++ @typeName(Source));
        }
        const Out = core_effect.continuationResult(f, Source.Error, Source.Environment, "Effect.catchAll");
        if (!core_effect.isEffect(Out)) {
            @compileError("Effect.catchAll continuation must return an Effect; got " ++ @typeName(Out));
        }
        if (Out.Success != Source.Success) {
            @compileError("Effect.catchAll recovery must preserve success type " ++ @typeName(Source.Success));
        }
        if (Out.Environment != Source.Environment) {
            @compileError("Effect.catchAll recovery must preserve environment " ++ @typeName(Source.Environment));
        }
        return Out;
    }
}

/// Compute the tuple of success types for `Effect.all(effects_tuple)`.
pub fn AllSuccess(comptime TupleType: type) type {
    comptime {
        const info = switch (@typeInfo(TupleType)) {
            .@"struct" => |s| s,
            else => @compileError("Effect.all requires a tuple of Effects; got " ++ @typeName(TupleType)),
        };
        if (!info.is_tuple or info.field_types.len == 0) {
            @compileError("Effect.all requires a non-empty tuple of Effects");
        }
        var types: [info.field_types.len]type = undefined;
        const First = info.field_types[0];
        if (!core_effect.isEffect(First)) {
            @compileError("Effect.all element 0 must be an Effect");
        }
        for (info.field_types, 0..) |Elem, idx| {
            core_effect.requireEffect(Elem, First.Error, First.Environment, "Effect.all");
            types[idx] = Elem.Success;
        }
        return @Tuple(&types);
    }
}

fn convertCleanupFailureToDefect(
    comptime E1: type,
    comptime E2: type,
    failure: outcomes.CleanupFailure(E1),
) outcomes.CleanupFailure(E2) {
    if (comptime E1 == E2) return failure;
    return switch (failure) {
        .release_failure => |e| blk: {
            var dropped = e;
            outcomes.discardPayload(&dropped);
            break :blk .{ .release_defect = outcomes.Defect.init(.explicit, "cleanup failure across converted error channel") };
        },
        .release_defect => |d| .{ .release_defect = d },
        .release_interrupted => .release_interrupted,
    };
}

fn convertFinalization(
    comptime E1: type,
    comptime E2: type,
    fin: outcomes.Finalization(E1),
) outcomes.Finalization(E2) {
    if (comptime E1 == E2) return fin;
    const mapped_primary: outcomes.PrimaryOutcome(E2) = switch (fin.primary) {
        .succeeded => .succeeded,
        .failed => |e| blk: {
            var dropped = e;
            outcomes.discardPayload(&dropped);
            break :blk .{ .defected = outcomes.Defect.init(.explicit, "primary failure attached to cleanup failure across converted error channel") };
        },
        .defected => |d| .{ .defected = d },
        .was_interrupted => .was_interrupted,
    };
    const mapped_first = convertCleanupFailureToDefect(E1, E2, fin.first);
    var head: ?*outcomes.CleanupNode(E2) = null;
    var tail: ?*outcomes.CleanupNode(E2) = null;
    var omitted = fin.omitted;
    var cur = fin.rest;
    while (cur) |node| {
        const next_node = node.next;
        const mapped = convertCleanupFailureToDefect(E1, E2, node.failure);
        if (fin.allocator) |alloc| {
            alloc.destroy(node);
            if (alloc.create(outcomes.CleanupNode(E2))) |new_node| {
                new_node.* = .{ .failure = mapped, .next = null };
                if (tail) |t| {
                    t.next = new_node;
                } else {
                    head = new_node;
                }
                tail = new_node;
            } else |_| {
                var dropped = mapped;
                dropped.deinit();
                omitted += 1;
            }
        } else {
            var dropped = mapped;
            dropped.deinit();
            omitted += 1;
        }
        cur = next_node;
    }
    return .{
        .primary = mapped_primary,
        .first = mapped_first,
        .rest = head,
        .tail = tail,
        .allocator = fin.allocator,
        .omitted = omitted,
    };
}

/// Transform the success value `A -> B` using `f(a)` or `f(a, env)`.
pub fn map(
    comptime source: anytype,
    comptime f: anytype,
) Effect(MapSuccess(@TypeOf(source), f), @TypeOf(source).Error, @TypeOf(source).Environment) {
    const Source = @TypeOf(source);
    const A = Source.Success;
    const E = Source.Error;
    const R = Source.Environment;
    const B = comptime MapSuccess(Source, f);
    const Out = Effect(B, E, R);

    const Adapter = struct {
        const Frame = struct {
            cell: core_effect.WorkCell(@This()) = undefined,
            parent: *Out.Job,
            child: Source.Job = undefined,
            result: outcomes.Exit(A, E) = undefined,

            fn done(_: *rt.State, raw: ?*anyopaque) rt.Step {
                const frame: *@This() = @ptrCast(@alignCast(raw.?));
                const parent = frame.parent;
                const mapped: outcomes.Exit(B, E) = switch (frame.result) {
                    .success => |a| .{ .success = core_effect.callContinuation(f, a, parent.env) },
                    else => core_effect.recastFailureExit(B, E, frame.result),
                };
                var cell = frame.cell;
                cell.deinit();
                return parent.finish(mapped);
            }
        };

        fn start(state: *rt.State, parent: *Out.Job) rt.Step {
            if (comptime !core_effect.hasMemoryCapability(R) or source.start == null) {
                const src_exit = source.runWithState(parent.env, state);
                const mapped: outcomes.Exit(B, E) = switch (src_exit) {
                    .success => |a| .{ .success = core_effect.callContinuation(f, a, parent.env) },
                    else => core_effect.recastFailureExit(B, E, src_exit),
                };
                return parent.finish(mapped);
            }
            const cell = core_effect.WorkCell(Frame).allocate(R, parent.env, state.services, .{
                .parent = parent,
            }) catch |err| {
                const defect = switch (err) {
                    error.OutOfMemory => outcomes.Defect.out_of_memory(diagnostics.allocation_failed),
                    error.MissingRuntimeStorage => outcomes.Defect.init(.invalid_configuration, diagnostics.missing_runtime_storage),
                };
                return parent.finish(.{ .die = defect });
            };
            const frame = cell.ptr();
            frame.cell = cell;
            frame.child = .{
                .program = source.borrow(),
                .inherited = state.services,
                .env = parent.env,
                .sink = .{
                    .output = &frame.result,
                    .next_step = .{ .data = @ptrCast(frame), .advance = Frame.done },
                },
            };
            return frame.child.step();
        }
    };

    if (comptime source.entry != null and !core_effect.hasMemoryCapability(R)) {
        return .{
            .entry = struct {
                fn entry(env: *const R, _: Out.Value) outcomes.Exit(B, E) {
                    const src_exit = source.entry.?(env, source.value);
                    return switch (src_exit) {
                        .success => |a| .{ .success = core_effect.callContinuation(f, a, env) },
                        else => core_effect.recastFailureExit(B, E, src_exit),
                    };
                }
            }.entry,
            .start = Adapter.start,
        };
    }

    if (comptime source.start == null) {
        return .{
            .ready = struct {
                fn ready(env: *const R, _: Out.Value, state: *rt.State) outcomes.Exit(B, E) {
                    const src_exit = source.runWithState(env, state);
                    return switch (src_exit) {
                        .success => |a| .{ .success = core_effect.callContinuation(f, a, env) },
                        else => core_effect.recastFailureExit(B, E, src_exit),
                    };
                }
            }.ready,
        };
    }

    return .{ .start = Adapter.start };
}

/// Sequence `source` into a continuation `f(a)` or `f(a, env)` returning `Effect(B, E, R)`.
pub fn flatMap(
    comptime source: anytype,
    comptime f: anytype,
) FlatMapResult(@TypeOf(source), f) {
    const Source = @TypeOf(source);
    const A = Source.Success;
    const E = Source.Error;
    const R = Source.Environment;
    const Out = comptime FlatMapResult(Source, f);
    const B = Out.Success;

    const Adapter = struct {
        const Frame = struct {
            cell: core_effect.WorkCell(@This()) = undefined,
            parent: *Out.Job,
            child: Source.Job = undefined,
            result: outcomes.Exit(A, E) = undefined,

            fn done(state: *rt.State, raw: ?*anyopaque) rt.Step {
                const frame: *@This() = @ptrCast(@alignCast(raw.?));
                const parent = frame.parent;
                const src_exit = frame.result;
                var cell = frame.cell;
                cell.deinit();

                if (src_exit != .success) {
                    return parent.finish(core_effect.recastFailureExit(B, E, src_exit));
                }
                if (state.cancelled()) {
                    var dropped = src_exit;
                    dropped.deinit();
                    return parent.finish(.interrupted);
                }
                const next_prog = core_effect.callContinuation(f, src_exit.success, parent.env);
                parent.replace(next_prog);
                return parent.step();
            }
        };

        fn start(state: *rt.State, parent: *Out.Job) rt.Step {
            if (comptime !core_effect.hasMemoryCapability(R) or source.start == null) {
                const src_exit = source.runWithState(parent.env, state);
                if (src_exit != .success) {
                    return parent.finish(core_effect.recastFailureExit(B, E, src_exit));
                }
                if (state.cancelled()) {
                    var dropped = src_exit;
                    dropped.deinit();
                    return parent.finish(.interrupted);
                }
                const next_prog = core_effect.callContinuation(f, src_exit.success, parent.env);
                parent.replace(next_prog);
                return parent.step();
            }
            const cell = core_effect.WorkCell(Frame).allocate(R, parent.env, state.services, .{
                .parent = parent,
            }) catch |err| {
                const defect = switch (err) {
                    error.OutOfMemory => outcomes.Defect.out_of_memory(diagnostics.allocation_failed),
                    error.MissingRuntimeStorage => outcomes.Defect.init(.invalid_configuration, diagnostics.missing_runtime_storage),
                };
                return parent.finish(.{ .die = defect });
            };
            const frame = cell.ptr();
            frame.cell = cell;
            frame.child = .{
                .program = source.borrow(),
                .inherited = state.services,
                .env = parent.env,
                .sink = .{
                    .output = &frame.result,
                    .next_step = .{ .data = @ptrCast(frame), .advance = Frame.done },
                },
            };
            return frame.child.step();
        }
    };

    if (comptime source.entry != null and !core_effect.hasMemoryCapability(R)) {
        return .{
            .entry = struct {
                fn entry(env: *const R, _: Out.Value) outcomes.Exit(B, E) {
                    const src_exit = source.entry.?(env, source.value);
                    if (src_exit != .success) return core_effect.recastFailureExit(B, E, src_exit);
                    const next_prog = core_effect.callContinuation(f, src_exit.success, env);
                    if (next_prog.entry) |next_entry| return next_entry(env, next_prog.value);
                    var active: rt.State = .{ .services = rt.services(R, env) };
                    return next_prog.runWithState(env, &active);
                }
            }.entry,
            .start = Adapter.start,
        };
    }

    if (comptime source.start == null) {
        return .{
            .ready = struct {
                fn ready(env: *const R, _: Out.Value, state: *rt.State) outcomes.Exit(B, E) {
                    const src_exit = source.runWithState(env, state);
                    if (src_exit != .success) return core_effect.recastFailureExit(B, E, src_exit);
                    if (state.cancelled()) {
                        var dropped = src_exit;
                        dropped.deinit();
                        return .interrupted;
                    }
                    var next_prog = core_effect.callContinuation(f, src_exit.success, env);
                    defer next_prog.deinit();
                    return next_prog.runWithState(env, state);
                }
            }.ready,
        };
    }

    return .{ .start = Adapter.start };
}

/// Sequence a runtime-owned `*Effect(A, E, R)` into `f`, returning `Effect(B, E, R)`.
/// Consumes `source.*` and retains its description chain in a node backed by `R.memory`.
pub fn flatMapOwned(
    source: anytype,
    env: anytype,
    comptime B: type,
    comptime f: anytype,
) Effect(B, @typeInfo(@TypeOf(source)).pointer.child.Error, @typeInfo(@TypeOf(source)).pointer.child.Environment) {
    const Source = @typeInfo(@TypeOf(source)).pointer.child;
    return flatMapOwnedImpl(Source.Success, Source.Error, Source.Environment, source, env, B, f);
}

fn flatMapOwnedImpl(
    comptime A: type,
    comptime E: type,
    comptime R: type,
    source: *Effect(A, E, R),
    env: *const R,
    comptime B: type,
    comptime f: anytype,
) Effect(B, E, R) {
    const Source = Effect(A, E, R);
    const Out = Effect(B, E, R);
    comptime {
        core_effect.requireWorkMemory(R, "Effect.flatMapOwned");
        const Res = core_effect.continuationResult(f, A, R, "Effect.flatMapOwned");
        core_effect.requireEffect(Res, E, R, "Effect.flatMapOwned");
        if (Res.Success != B) {
            @compileError("Effect.flatMapOwned continuation success type mismatch");
        }
    }

    const svcs = rt.services(R, env);
    const alloc = core_effect.resolveWorkAllocator(R, env, svcs) orelse {
        source.deinit();
        return Out.die(outcomes.Defect.init(.invalid_configuration, diagnostics.missing_runtime_storage));
    };

    const Node = struct {
        header: rt.DescriptionNode,
        source_prog: Source,

        fn destroy(header: *rt.DescriptionNode) void {
            const node: *@This() = @alignCast(@fieldParentPtr("header", header));
            header.allocator.destroy(node);
        }

        fn resolve(run_env: *const R, stored: Out.Value) rt.Services {
            const node: *const @This() = @ptrCast(@alignCast(stored.borrowed));
            return node.source_prog.resolveServices(run_env);
        }

        const Frame = struct {
            cell: core_effect.WorkCell(@This()) = undefined,
            parent: *Out.Job,
            child: Source.Job = undefined,
            result: outcomes.Exit(A, E) = undefined,

            fn done(state: *rt.State, raw: ?*anyopaque) rt.Step {
                const frame: *@This() = @ptrCast(@alignCast(raw.?));
                const parent = frame.parent;
                const src_exit = frame.result;
                var cell = frame.cell;
                cell.deinit();

                if (src_exit != .success) {
                    return parent.finish(core_effect.recastFailureExit(B, E, src_exit));
                }
                if (state.cancelled()) {
                    var dropped = src_exit;
                    dropped.deinit();
                    return parent.finish(.interrupted);
                }
                const next_prog = core_effect.callContinuation(f, src_exit.success, parent.env);
                parent.replace(next_prog);
                return parent.step();
            }
        };

        fn start(state: *rt.State, parent: *Out.Job) rt.Step {
            const node: *const @This() = @ptrCast(@alignCast(parent.program.value.borrowed));
            const cell = core_effect.WorkCell(Frame).allocate(R, parent.env, state.services, .{
                .parent = parent,
            }) catch |err| {
                const defect = switch (err) {
                    error.OutOfMemory => outcomes.Defect.out_of_memory(diagnostics.allocation_failed),
                    error.MissingRuntimeStorage => outcomes.Defect.init(.invalid_configuration, diagnostics.missing_runtime_storage),
                };
                return parent.finish(.{ .die = defect });
            };
            const frame = cell.ptr();
            frame.cell = cell;
            frame.child = .{
                .program = node.source_prog.borrow(),
                .inherited = state.services,
                .env = parent.env,
                .sink = .{
                    .output = &frame.result,
                    .next_step = .{ .data = @ptrCast(frame), .advance = Frame.done },
                },
            };
            return frame.child.step();
        }
    };

    const node = alloc.create(Node) catch {
        source.deinit();
        return Out.die(outcomes.Defect.out_of_memory(diagnostics.allocation_failed));
    };
    node.* = .{
        .header = .{
            .concurrent_safe = source.concurrentSafe(),
            .previous = source.ownership,
            .allocator = alloc,
            .destroy = Node.destroy,
            .origin = .effect,
        },
        .source_prog = source.borrow(),
    };
    source.* = undefined;
    return .{
        .value = .{ .borrowed = @ptrCast(node) },
        .start = Node.start,
        .ownership = &node.header,
    };
}

/// Sequence a runtime-owned `*Effect(A, E, R)` with a moved runtime `capture` into `f`,
/// allocating its description node strictly from `R.memory`'s work allocator.
pub fn flatMapCapturedOwned(
    source: anytype,
    env: anytype,
    comptime B: type,
    capture: anytype,
    comptime f: anytype,
) Effect(B, @typeInfo(@TypeOf(source)).pointer.child.Error, @typeInfo(@TypeOf(source)).pointer.child.Environment) {
    const Source = @typeInfo(@TypeOf(source)).pointer.child;
    const A = Source.Success;
    const E = Source.Error;
    const R = Source.Environment;
    const Capture = @TypeOf(capture);
    const Out = Effect(B, E, R);
    const info = comptime core_effect.fnInfo(f, "Effect.flatMapCapturedOwned");
    comptime {
        core_effect.requireWorkMemory(R, "Effect.flatMapCapturedOwned");
        const Res = if (info.param_types.len == 3)
            core_effect.resultType(f, &.{ *const Capture, A, *const R }, "Effect.flatMapCapturedOwned")
        else
            core_effect.resultType(f, &.{ *const Capture, A }, "Effect.flatMapCapturedOwned");
        core_effect.requireEffect(Res, E, R, "Effect.flatMapCapturedOwned");
        if (Res.Success != B) {
            @compileError("Effect.flatMapCapturedOwned continuation success type mismatch");
        }
    }

    const svcs = rt.services(R, env);
    const alloc = core_effect.resolveWorkAllocator(R, env, svcs) orelse {
        source.deinit();
        var abandoned = capture;
        outcomes.discardPayload(&abandoned);
        return Out.die(outcomes.Defect.init(.invalid_configuration, diagnostics.missing_runtime_storage));
    };

    const Node = struct {
        const SelfNode = @This();

        header: rt.DescriptionNode,
        source_prog: Source,
        payload: Capture,

        fn destroy(header: *rt.DescriptionNode) void {
            const node: *SelfNode = @alignCast(@fieldParentPtr("header", header));
            outcomes.discardPayload(&node.payload);
            header.allocator.destroy(node);
        }

        fn resolve(run_env: *const R, stored: Out.Value) rt.Services {
            const node: *const SelfNode = @ptrCast(@alignCast(stored.borrowed));
            return node.source_prog.resolveServices(run_env);
        }

        const Frame = struct {
            cell: core_effect.WorkCell(@This()) = undefined,
            parent: *Out.Job,
            node: *const SelfNode,
            child: Source.Job = undefined,
            result: outcomes.Exit(A, E) = undefined,

            fn done(state: *rt.State, raw: ?*anyopaque) rt.Step {
                const frame: *@This() = @ptrCast(@alignCast(raw.?));
                const parent = frame.parent;
                const node_ptr = frame.node;
                const src_exit = frame.result;
                var cell = frame.cell;
                cell.deinit();

                if (src_exit != .success) {
                    return parent.finish(core_effect.recastFailureExit(B, E, src_exit));
                }
                if (state.cancelled()) {
                    var dropped = src_exit;
                    dropped.deinit();
                    return parent.finish(.interrupted);
                }
                parent.retainDescription(@constCast(&node_ptr.header)) catch {
                    var dropped = src_exit;
                    dropped.deinit();
                    return parent.finish(.{ .die = outcomes.Defect.out_of_memory(diagnostics.allocation_failed) });
                };
                const next_prog = if (comptime info.param_types.len == 3)
                    f(&node_ptr.payload, src_exit.success, parent.env)
                else
                    f(&node_ptr.payload, src_exit.success);
                parent.replace(next_prog);
                return parent.step();
            }
        };

        fn start(state: *rt.State, parent: *Out.Job) rt.Step {
            const node: *const @This() = @ptrCast(@alignCast(parent.program.value.borrowed));
            const cell = core_effect.WorkCell(Frame).allocate(R, parent.env, state.services, .{
                .parent = parent,
                .node = node,
            }) catch |err| {
                const defect = switch (err) {
                    error.OutOfMemory => outcomes.Defect.out_of_memory(diagnostics.allocation_failed),
                    error.MissingRuntimeStorage => outcomes.Defect.init(.invalid_configuration, diagnostics.missing_runtime_storage),
                };
                return parent.finish(.{ .die = defect });
            };
            const frame = cell.ptr();
            frame.cell = cell;
            frame.child = .{
                .program = node.source_prog.borrow(),
                .inherited = state.services,
                .env = parent.env,
                .sink = .{
                    .output = &frame.result,
                    .next_step = .{ .data = @ptrCast(frame), .advance = Frame.done },
                },
            };
            return frame.child.step();
        }
    };

    const node = alloc.create(Node) catch {
        source.deinit();
        var abandoned = capture;
        outcomes.discardPayload(&abandoned);
        return Out.die(outcomes.Defect.out_of_memory(diagnostics.allocation_failed));
    };
    node.* = .{
        .header = .{
            .concurrent_safe = source.concurrentSafe(),
            .previous = source.ownership,
            .allocator = alloc,
            .destroy = Node.destroy,
            .origin = .effect,
        },
        .source_prog = source.borrow(),
        .payload = capture,
    };
    source.* = undefined;
    return .{
        .value = .{ .borrowed = @ptrCast(node) },
        .start = Node.start,
        .ownership = &node.header,
    };
}

/// Map the expected error channel `E -> E2` (including errors attached to finalization chains).
pub fn mapError(
    comptime source: anytype,
    comptime f: anytype,
) Effect(@TypeOf(source).Success, MapErrorType(@TypeOf(source), f), @TypeOf(source).Environment) {
    const Source = @TypeOf(source);
    const A = Source.Success;
    const E = Source.Error;
    const R = Source.Environment;
    const E2 = comptime MapErrorType(Source, f);
    const Out = Effect(A, E2, R);

    const MapHelper = struct {
        fn call(env: *const R, err: E) E2 {
            return core_effect.callContinuation(f, err, env);
        }
    };

    const Adapter = struct {
        const Frame = struct {
            cell: core_effect.WorkCell(@This()) = undefined,
            parent: *Out.Job,
            child: Source.Job = undefined,
            result: outcomes.Exit(A, E) = undefined,

            fn done(_: *rt.State, raw: ?*anyopaque) rt.Step {
                const frame: *@This() = @ptrCast(@alignCast(raw.?));
                const parent = frame.parent;
                const mapped = outcomes.mapErrorCaptured(A, E, E2, frame.result, parent.env, MapHelper.call);
                var cell = frame.cell;
                cell.deinit();
                return parent.finish(mapped);
            }
        };

        fn start(state: *rt.State, parent: *Out.Job) rt.Step {
            if (comptime !core_effect.hasMemoryCapability(R) or source.start == null) {
                const src_exit = source.runWithState(parent.env, state);
                return parent.finish(outcomes.mapErrorCaptured(A, E, E2, src_exit, parent.env, MapHelper.call));
            }
            const cell = core_effect.WorkCell(Frame).allocate(R, parent.env, state.services, .{
                .parent = parent,
            }) catch |err| {
                const defect = switch (err) {
                    error.OutOfMemory => outcomes.Defect.out_of_memory(diagnostics.allocation_failed),
                    error.MissingRuntimeStorage => outcomes.Defect.init(.invalid_configuration, diagnostics.missing_runtime_storage),
                };
                return parent.finish(.{ .die = defect });
            };
            const frame = cell.ptr();
            frame.cell = cell;
            frame.child = .{
                .program = source.borrow(),
                .inherited = state.services,
                .env = parent.env,
                .sink = .{
                    .output = &frame.result,
                    .next_step = .{ .data = @ptrCast(frame), .advance = Frame.done },
                },
            };
            return frame.child.step();
        }
    };

    if (comptime source.entry != null and !core_effect.hasMemoryCapability(R)) {
        return .{
            .entry = struct {
                fn entry(env: *const R, _: Out.Value) outcomes.Exit(A, E2) {
                    const src_exit = source.entry.?(env, source.value);
                    return outcomes.mapErrorCaptured(A, E, E2, src_exit, env, MapHelper.call);
                }
            }.entry,
            .start = Adapter.start,
        };
    }

    return .{ .start = Adapter.start };
}

/// Recover from an expected typed failure `E` by invoking `f(err)` or `f(err, env)`.
/// Defects, interruptions, and finalization failures are preserved unmodified.
pub fn catchAll(
    comptime source: anytype,
    comptime f: anytype,
) CatchAllResult(@TypeOf(source), f) {
    const Source = @TypeOf(source);
    const A = Source.Success;
    const E = Source.Error;
    const R = Source.Environment;
    const Out = comptime CatchAllResult(Source, f);
    const E2 = Out.Error;

    const Adapter = struct {
        fn handleExit(state: *rt.State, parent: *Out.Job, src_exit: outcomes.Exit(A, E)) rt.Step {
            return switch (src_exit) {
                .success => |a| parent.finish(.{ .success = a }),
                .die => |d| parent.finish(.{ .die = d }),
                .interrupted => parent.finish(.interrupted),
                .finalization_failed => |fin| parent.finish(.{ .finalization_failed = convertFinalization(E, E2, fin) }),
                .fail => |err| blk: {
                    if (state.cancelled()) {
                        var dropped = err;
                        outcomes.discardPayload(&dropped);
                        break :blk parent.finish(.interrupted);
                    }
                    const recovered = core_effect.callContinuation(f, err, parent.env);
                    parent.replace(recovered);
                    break :blk parent.step();
                },
            };
        }

        const Frame = struct {
            cell: core_effect.WorkCell(@This()) = undefined,
            parent: *Out.Job,
            child: Source.Job = undefined,
            result: outcomes.Exit(A, E) = undefined,

            fn done(state: *rt.State, raw: ?*anyopaque) rt.Step {
                const frame: *@This() = @ptrCast(@alignCast(raw.?));
                const parent = frame.parent;
                const src_exit = frame.result;
                var cell = frame.cell;
                cell.deinit();
                return handleExit(state, parent, src_exit);
            }
        };

        fn start(state: *rt.State, parent: *Out.Job) rt.Step {
            if (comptime !core_effect.hasMemoryCapability(R) or source.start == null) {
                return handleExit(state, parent, source.runWithState(parent.env, state));
            }
            const cell = core_effect.WorkCell(Frame).allocate(R, parent.env, state.services, .{
                .parent = parent,
            }) catch |err| {
                const defect = switch (err) {
                    error.OutOfMemory => outcomes.Defect.out_of_memory(diagnostics.allocation_failed),
                    error.MissingRuntimeStorage => outcomes.Defect.init(.invalid_configuration, diagnostics.missing_runtime_storage),
                };
                return parent.finish(.{ .die = defect });
            };
            const frame = cell.ptr();
            frame.cell = cell;
            frame.child = .{
                .program = source.borrow(),
                .inherited = state.services,
                .env = parent.env,
                .sink = .{
                    .output = &frame.result,
                    .next_step = .{ .data = @ptrCast(frame), .advance = Frame.done },
                },
            };
            return frame.child.step();
        }
    };

    if (comptime source.entry != null and !core_effect.hasMemoryCapability(R)) {
        return .{
            .entry = struct {
                fn entry(env: *const R, _: Out.Value) outcomes.Exit(A, E2) {
                    const src_exit = source.entry.?(env, source.value);
                    return switch (src_exit) {
                        .success => |a| .{ .success = a },
                        .die => |d| .{ .die = d },
                        .interrupted => .interrupted,
                        .finalization_failed => |fin| .{ .finalization_failed = convertFinalization(E, E2, fin) },
                        .fail => |err| blk: {
                            const recovered = core_effect.callContinuation(f, err, env);
                            if (recovered.entry) |rec_entry| break :blk rec_entry(env, recovered.value);
                            if (recovered.value == .terminal and recovered.start == null) break :blk recovered.value.terminal;
                            var active: rt.State = .{ .services = rt.services(R, env) };
                            break :blk recovered.runWithState(env, &active);
                        },
                    };
                }
            }.entry,
            .start = Adapter.start,
        };
    }

    return .{ .start = Adapter.start };
}

/// Expose expected failures as `Result(A, E)` on the success channel.
pub fn either(comptime source: anytype) Effect(outcomes.Result(@TypeOf(source).Success, @TypeOf(source).Error), noreturn, @TypeOf(source).Environment) {
    const Source = @TypeOf(source);
    const A = Source.Success;
    const E = Source.Error;
    const R = Source.Environment;
    const Res = outcomes.Result(A, E);
    const Out = Effect(Res, noreturn, R);

    const Adapter = struct {
        fn convert(src_exit: outcomes.Exit(A, E)) outcomes.Exit(Res, noreturn) {
            return switch (src_exit) {
                .success => |a| .{ .success = .{ .ok = a } },
                .fail => |e| .{ .success = .{ .err = e } },
                .die => |d| .{ .die = d },
                .interrupted => .interrupted,
                .finalization_failed => |fin| .{ .finalization_failed = convertFinalization(E, noreturn, fin) },
            };
        }

        const Frame = struct {
            cell: core_effect.WorkCell(@This()) = undefined,
            parent: *Out.Job,
            child: Source.Job = undefined,
            result: outcomes.Exit(A, E) = undefined,

            fn done(_: *rt.State, raw: ?*anyopaque) rt.Step {
                const frame: *@This() = @ptrCast(@alignCast(raw.?));
                const parent = frame.parent;
                const res = convert(frame.result);
                var cell = frame.cell;
                cell.deinit();
                return parent.finish(res);
            }
        };

        fn start(state: *rt.State, parent: *Out.Job) rt.Step {
            if (comptime !core_effect.hasMemoryCapability(R) or source.start == null) {
                return parent.finish(convert(source.runWithState(parent.env, state)));
            }
            const cell = core_effect.WorkCell(Frame).allocate(R, parent.env, state.services, .{
                .parent = parent,
            }) catch |err| {
                const defect = switch (err) {
                    error.OutOfMemory => outcomes.Defect.out_of_memory(diagnostics.allocation_failed),
                    error.MissingRuntimeStorage => outcomes.Defect.init(.invalid_configuration, diagnostics.missing_runtime_storage),
                };
                return parent.finish(.{ .die = defect });
            };
            const frame = cell.ptr();
            frame.cell = cell;
            frame.child = .{
                .program = source.borrow(),
                .inherited = state.services,
                .env = parent.env,
                .sink = .{
                    .output = &frame.result,
                    .next_step = .{ .data = @ptrCast(frame), .advance = Frame.done },
                },
            };
            return frame.child.step();
        }
    };

    return .{ .start = Adapter.start };
}

/// Collapse expected typed failures into `null` on an optional success channel `?A`.
pub fn option(comptime source: anytype) Effect(?@TypeOf(source).Success, noreturn, @TypeOf(source).Environment) {
    const Source = @TypeOf(source);
    const A = Source.Success;
    const E = Source.Error;
    const R = Source.Environment;
    const Out = Effect(?A, noreturn, R);

    const Adapter = struct {
        fn convert(src_exit: outcomes.Exit(A, E)) outcomes.Exit(?A, noreturn) {
            return switch (src_exit) {
                .success => |a| .{ .success = a },
                .fail => |e| blk: {
                    var dropped = e;
                    outcomes.discardPayload(&dropped);
                    break :blk .{ .success = null };
                },
                .die => |d| .{ .die = d },
                .interrupted => .interrupted,
                .finalization_failed => |fin| .{ .finalization_failed = convertFinalization(E, noreturn, fin) },
            };
        }

        const Frame = struct {
            cell: core_effect.WorkCell(@This()) = undefined,
            parent: *Out.Job,
            child: Source.Job = undefined,
            result: outcomes.Exit(A, E) = undefined,

            fn done(_: *rt.State, raw: ?*anyopaque) rt.Step {
                const frame: *@This() = @ptrCast(@alignCast(raw.?));
                const parent = frame.parent;
                const res = convert(frame.result);
                var cell = frame.cell;
                cell.deinit();
                return parent.finish(res);
            }
        };

        fn start(state: *rt.State, parent: *Out.Job) rt.Step {
            if (comptime !core_effect.hasMemoryCapability(R) or source.start == null) {
                return parent.finish(convert(source.runWithState(parent.env, state)));
            }
            const cell = core_effect.WorkCell(Frame).allocate(R, parent.env, state.services, .{
                .parent = parent,
            }) catch |err| {
                const defect = switch (err) {
                    error.OutOfMemory => outcomes.Defect.out_of_memory(diagnostics.allocation_failed),
                    error.MissingRuntimeStorage => outcomes.Defect.init(.invalid_configuration, diagnostics.missing_runtime_storage),
                };
                return parent.finish(.{ .die = defect });
            };
            const frame = cell.ptr();
            frame.cell = cell;
            frame.child = .{
                .program = source.borrow(),
                .inherited = state.services,
                .env = parent.env,
                .sink = .{
                    .output = &frame.result,
                    .next_step = .{ .data = @ptrCast(frame), .advance = Frame.done },
                },
            };
            return frame.child.step();
        }
    };

    return .{ .start = Adapter.start };
}

/// Expose the entire terminal `Exit(A, E)` (including defects, interruption, and
/// finalization failures) on the success channel.
pub fn sandbox(comptime source: anytype) Effect(outcomes.Exit(@TypeOf(source).Success, @TypeOf(source).Error), noreturn, @TypeOf(source).Environment) {
    const Source = @TypeOf(source);
    const A = Source.Success;
    const E = Source.Error;
    const R = Source.Environment;
    const Out = Effect(outcomes.Exit(A, E), noreturn, R);

    const Adapter = struct {
        const Frame = struct {
            cell: core_effect.WorkCell(@This()) = undefined,
            parent: *Out.Job,
            child: Source.Job = undefined,
            result: outcomes.Exit(A, E) = undefined,

            fn done(_: *rt.State, raw: ?*anyopaque) rt.Step {
                const frame: *@This() = @ptrCast(@alignCast(raw.?));
                const parent = frame.parent;
                const captured = frame.result;
                var cell = frame.cell;
                cell.deinit();
                return parent.finish(.{ .success = captured });
            }
        };

        fn start(state: *rt.State, parent: *Out.Job) rt.Step {
            if (comptime !core_effect.hasMemoryCapability(R) or source.start == null) {
                return parent.finish(.{ .success = source.runWithState(parent.env, state) });
            }
            const cell = core_effect.WorkCell(Frame).allocate(R, parent.env, state.services, .{
                .parent = parent,
            }) catch |err| {
                const defect = switch (err) {
                    error.OutOfMemory => outcomes.Defect.out_of_memory(diagnostics.allocation_failed),
                    error.MissingRuntimeStorage => outcomes.Defect.init(.invalid_configuration, diagnostics.missing_runtime_storage),
                };
                return parent.finish(.{ .die = defect });
            };
            const frame = cell.ptr();
            frame.cell = cell;
            frame.child = .{
                .program = source.borrow(),
                .inherited = state.services,
                .env = parent.env,
                .sink = .{
                    .output = &frame.result,
                    .next_step = .{ .data = @ptrCast(frame), .advance = Frame.done },
                },
            };
            return frame.child.step();
        }
    };

    return .{ .start = Adapter.start };
}

/// Sequentially run `left` then `right`, pairing their successes into `@Tuple(&.{ A, B })`.
/// Discards `left`'s owned payload if `right` does not succeed.
pub fn zip(
    comptime left: anytype,
    comptime right: anytype,
) Effect(@Tuple(&.{ @TypeOf(left).Success, @TypeOf(right).Success }), @TypeOf(left).Error, @TypeOf(left).Environment) {
    const Left = @TypeOf(left);
    const Right = @TypeOf(right);
    const A = Left.Success;
    const B = Right.Success;
    const E = Left.Error;
    const R = Left.Environment;
    comptime core_effect.requireEffect(Right, E, R, "Effect.zip");

    const Pair = @Tuple(&.{ A, B });
    const Out = Effect(Pair, E, R);

    const Adapter = struct {
        const Frame = struct {
            cell: core_effect.WorkCell(@This()) = undefined,
            parent: *Out.Job,
            left_job: Left.Job = undefined,
            right_job: Right.Job = undefined,
            left_exit: outcomes.Exit(A, E) = undefined,
            right_exit: outcomes.Exit(B, E) = undefined,

            fn leftDone(state: *rt.State, raw: ?*anyopaque) rt.Step {
                const frame: *@This() = @ptrCast(@alignCast(raw.?));
                if (frame.left_exit != .success) {
                    const parent = frame.parent;
                    const err_exit = core_effect.recastFailureExit(Pair, E, frame.left_exit);
                    var cell = frame.cell;
                    cell.deinit();
                    return parent.finish(err_exit);
                }
                if (state.cancelled()) {
                    frame.left_exit.deinit();
                    const parent = frame.parent;
                    var cell = frame.cell;
                    cell.deinit();
                    return parent.finish(.interrupted);
                }
                frame.right_job = .{
                    .program = right.borrow(),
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
                const res: outcomes.Exit(Pair, E) = switch (frame.right_exit) {
                    .success => |b| .{ .success = .{ frame.left_exit.success, b } },
                    else => blk: {
                        frame.left_exit.deinit();
                        break :blk core_effect.recastFailureExit(Pair, E, frame.right_exit);
                    },
                };
                var cell = frame.cell;
                cell.deinit();
                return parent.finish(res);
            }
        };

        fn start(state: *rt.State, parent: *Out.Job) rt.Step {
            if (comptime !core_effect.hasMemoryCapability(R) or (left.start == null and right.start == null)) {
                var left_res = left.runWithState(parent.env, state);
                if (left_res != .success) {
                    return parent.finish(core_effect.recastFailureExit(Pair, E, left_res));
                }
                if (state.cancelled()) {
                    left_res.deinit();
                    return parent.finish(.interrupted);
                }
                const right_res = right.runWithState(parent.env, state);
                if (right_res != .success) {
                    left_res.deinit();
                    return parent.finish(core_effect.recastFailureExit(Pair, E, right_res));
                }
                return parent.finish(.{ .success = .{ left_res.success, right_res.success } });
            }
            const cell = core_effect.WorkCell(Frame).allocate(R, parent.env, state.services, .{
                .parent = parent,
            }) catch |err| {
                const defect = switch (err) {
                    error.OutOfMemory => outcomes.Defect.out_of_memory(diagnostics.allocation_failed),
                    error.MissingRuntimeStorage => outcomes.Defect.init(.invalid_configuration, diagnostics.missing_runtime_storage),
                };
                return parent.finish(.{ .die = defect });
            };
            const frame = cell.ptr();
            frame.cell = cell;
            frame.left_job = .{
                .program = left.borrow(),
                .inherited = state.services,
                .env = parent.env,
                .sink = .{
                    .output = &frame.left_exit,
                    .next_step = .{ .data = @ptrCast(frame), .advance = Frame.leftDone },
                },
            };
            return frame.left_job.step();
        }
    };

    return .{ .start = Adapter.start };
}

/// Sequentially execute a comptime tuple of Effects sharing `E` and `R`,
/// returning a tuple of all success values and cleaning up partial successes on error.
pub fn all(
    comptime effects_tuple: anytype,
) Effect(AllSuccess(@TypeOf(effects_tuple)), @TypeOf(effects_tuple[0]).Error, @TypeOf(effects_tuple[0]).Environment) {
    const TupleT = @TypeOf(effects_tuple);
    const OutTuple = comptime AllSuccess(TupleT);
    const First = @TypeOf(effects_tuple[0]);
    const E = First.Error;
    const R = First.Environment;
    const Out = Effect(OutTuple, E, R);
    const fields = @typeInfo(TupleT).@"struct".field_names;

    return .{
        .ready = struct {
            fn ready(env: *const R, _: Out.Value, state: *rt.State) outcomes.Exit(OutTuple, E) {
                var collected: OutTuple = undefined;
                var completed: usize = 0;

                inline for (fields, 0..) |field_name, idx| {
                    if (state.cancelled()) {
                        discardPartial(&collected, completed);
                        return .interrupted;
                    }
                    const elem_exit = @field(effects_tuple, field_name).runWithState(env, state);
                    switch (elem_exit) {
                        .success => |v| {
                            @field(collected, field_name) = v;
                            completed = idx + 1;
                        },
                        else => {
                            discardPartial(&collected, completed);
                            return core_effect.recastFailureExit(OutTuple, E, elem_exit);
                        },
                    }
                }
                return .{ .success = collected };
            }

            fn discardPartial(collected: *OutTuple, completed: usize) void {
                inline for (0..fields.len) |rev| {
                    const idx = fields.len - 1 - rev;
                    if (idx < completed) {
                        outcomes.discardPayload(&@field(collected.*, fields[idx]));
                    }
                }
            }
        }.ready,
    };
}

/// Sequentially apply `f(item)` or `f(item, env)` to each element in `items`,
/// collecting results into an `OwnedSlice(A)` allocated strictly from `R.memory`.
pub fn forEach(
    comptime A: type,
    comptime E: type,
    comptime R: type,
    comptime Item: type,
    items: []const Item,
    comptime f: anytype,
) Effect(outcomes.OwnedSlice(A), E, R) {
    comptime {
        const ElemOut = core_effect.continuationResult(f, Item, R, "Effect.forEach");
        core_effect.requireEffect(ElemOut, E, R, "Effect.forEach");
        if (ElemOut.Success != A) {
            @compileError("Effect.forEach element success type mismatch");
        }
    }

    const Out = Effect(outcomes.OwnedSlice(A), E, R);

    return .{
        .value = .{ .sequence = .{ .items = @ptrCast(items.ptr), .len = items.len } },
        .ready = struct {
            fn ready(env: *const R, stored: Out.Value, state: *rt.State) outcomes.Exit(outcomes.OwnedSlice(A), E) {
                const seq = stored.sequence;
                const alloc = core_effect.resolveWorkAllocator(R, env, state.services) orelse return .{
                    .die = outcomes.Defect.init(.invalid_configuration, diagnostics.missing_runtime_storage),
                };
                if (seq.len == 0) {
                    return .{ .success = outcomes.OwnedSlice(A).empty(alloc) };
                }
                const slice_ptr: [*]const Item = @ptrCast(@alignCast(seq.items));
                const input_items = slice_ptr[0..seq.len];
                const buf = alloc.alloc(A, seq.len) catch return .{
                    .die = outcomes.Defect.out_of_memory(diagnostics.allocation_failed),
                };
                var count: usize = 0;
                for (input_items) |item| {
                    if (state.cancelled()) {
                        cleanupBuf(alloc, buf, count);
                        return .interrupted;
                    }
                    var step_prog = core_effect.callContinuation(f, item, env);
                    defer step_prog.deinit();
                    const res = step_prog.runWithState(env, state);
                    switch (res) {
                        .success => |val| {
                            buf[count] = val;
                            count += 1;
                        },
                        else => {
                            cleanupBuf(alloc, buf, count);
                            return core_effect.recastFailureExit(outcomes.OwnedSlice(A), E, res);
                        },
                    }
                }
                return .{ .success = outcomes.OwnedSlice(A).init(alloc, buf) };
            }

            fn cleanupBuf(alloc: std.mem.Allocator, buf: []A, count: usize) void {
                var i = count;
                while (i > 0) {
                    i -= 1;
                    outcomes.discardPayload(&buf[i]);
                }
                alloc.free(buf);
            }
        }.ready,
    };
}

/// Sequentially apply `f(item)` or `f(item, env)` to each element in `items`,
/// discarding each success payload with zero slice allocation.
pub fn forEachDiscard(
    comptime E: type,
    comptime R: type,
    comptime Item: type,
    items: []const Item,
    comptime f: anytype,
) Effect(void, E, R) {
    const ElemOut = comptime core_effect.continuationResult(f, Item, R, "Effect.forEachDiscard");
    comptime core_effect.requireEffect(ElemOut, E, R, "Effect.forEachDiscard");
    const Out = Effect(void, E, R);

    return .{
        .value = .{ .sequence = .{ .items = @ptrCast(items.ptr), .len = items.len } },
        .ready = struct {
            fn ready(env: *const R, stored: Out.Value, state: *rt.State) outcomes.Exit(void, E) {
                const seq = stored.sequence;
                if (seq.len == 0) return .{ .success = {} };
                const slice_ptr: [*]const Item = @ptrCast(@alignCast(seq.items));
                const input_items = slice_ptr[0..seq.len];
                for (input_items) |item| {
                    if (state.cancelled()) return .interrupted;
                    var step_prog = core_effect.callContinuation(f, item, env);
                    defer step_prog.deinit();
                    var res = step_prog.runWithState(env, state);
                    switch (res) {
                        .success => |*val| outcomes.discardPayload(val),
                        else => return core_effect.recastFailureExit(void, E, res),
                    }
                }
                return .{ .success = {} };
            }
        }.ready,
    };
}

fn sleepDelay(state: *rt.State, delay: std.Io.Duration) bool {
    if (delay.nanoseconds <= 0) return !state.cancelled();
    if (state.cancelled()) return false;
    const io = state.services.io orelse return !state.cancelled();
    io.sleep(delay, .awake) catch return false;
    return !state.cancelled();
}

fn addDuration(a: std.Io.Duration, b: std.Io.Duration) ?std.Io.Duration {
    const sum = std.math.add(i96, a.nanoseconds, b.nanoseconds) catch return null;
    return .{ .nanoseconds = sum };
}

const RandomService = @import("../services/clock.zig").Random;

fn requireRandomEnvironment(comptime R: type) void {
    comptime {
        if (R == void or @typeInfo(R) != .@"struct" or !@hasField(R, "random") or @FieldType(R, "random") != RandomService) {
            @compileError("Jittered scheduling requires environment .random: effect.Random");
        }
    }
}

fn sampleRandom(comptime R: type, env: *const R) f64 {
    comptime requireRandomEnvironment(R);
    return env.random.next();
}

/// Retry `source` on expected failures according to a comptime `schedule`
/// (compatible with `schedule.zig`). Each execution starts from a fresh copy
/// of `schedule` with zero heap allocation and zero dangling pointers.
/// For runtime-constructed schedules, use `retryBorrowed`.
pub fn retry(
    comptime source: anytype,
    comptime schedule: anytype,
) @TypeOf(source) {
    const Source = @TypeOf(source);
    const A = Source.Success;
    const E = Source.Error;
    const R = Source.Environment;
    const Sched = @TypeOf(schedule);
    comptime {
        if (!@hasDecl(Sched, "step")) {
            @compileError("Effect.retry requires a Schedule with pub fn step");
        }
        if (outcomes.ownsPayload(Sched)) {
            @compileError("owning schedule state requires a fresh policy factory");
        }
        if (@hasDecl(Sched, "uses_random") and Sched.uses_random) {
            requireRandomEnvironment(R);
        }
    }

    return .{
        .ready = struct {
            fn ready(env: *const R, _: Source.Value, state: *rt.State) outcomes.Exit(A, E) {
                var sched = schedule;
                var elapsed: std.Io.Duration = .zero;
                while (true) {
                    if (state.cancelled()) return .interrupted;
                    const attempt = source.runWithState(env, state);
                    switch (attempt) {
                        .fail => |err| {
                            const sample: f64 = if (comptime @hasDecl(Sched, "uses_random") and Sched.uses_random)
                                sampleRandom(R, env)
                            else
                                0.0;
                            switch (sched.step(err, elapsed, sample)) {
                                .stop => |out_val| {
                                    var dropped_out = out_val;
                                    outcomes.discardPayload(&dropped_out);
                                    return .{ .fail = err };
                                },
                                .continue_with => |next| {
                                    var dropped_out = next.output;
                                    outcomes.discardPayload(&dropped_out);
                                    var dropped_err = err;
                                    outcomes.discardPayload(&dropped_err);
                                    if (!sleepDelay(state, next.delay)) return .interrupted;
                                    elapsed = addDuration(elapsed, next.delay) orelse return .{
                                        .die = outcomes.Defect.init(.invalid_configuration, diagnostics.invalid_configuration),
                                    };
                                },
                                .invalid => |defect| {
                                    var dropped_err = err;
                                    outcomes.discardPayload(&dropped_err);
                                    return .{ .die = defect };
                                },
                            }
                        },
                        else => return attempt,
                    }
                }
            }
        }.ready,
    };
}

/// Retry `source` using a caller-owned `*const Schedule` borrowed for the lifetime of execution.
pub fn retryBorrowed(
    comptime source: anytype,
    comptime Sched: type,
    schedule_ptr: *const Sched,
) @TypeOf(source) {
    const Source = @TypeOf(source);
    const A = Source.Success;
    const E = Source.Error;
    const R = Source.Environment;
    comptime {
        if (@hasDecl(Sched, "uses_random") and Sched.uses_random) {
            requireRandomEnvironment(R);
        }
    }

    return .{
        .value = .{ .borrowed = @ptrCast(schedule_ptr) },
        .ready = struct {
            fn ready(env: *const R, stored: Source.Value, state: *rt.State) outcomes.Exit(A, E) {
                const initial: *const Sched = @ptrCast(@alignCast(stored.borrowed));
                var sched = initial.*;
                var elapsed: std.Io.Duration = .zero;
                while (true) {
                    if (state.cancelled()) return .interrupted;
                    const attempt = source.runWithState(env, state);
                    switch (attempt) {
                        .fail => |err| {
                            const sample: f64 = if (comptime @hasDecl(Sched, "uses_random") and Sched.uses_random)
                                sampleRandom(R, env)
                            else
                                0.0;
                            switch (sched.step(err, elapsed, sample)) {
                                .stop => |out_val| {
                                    var dropped_out = out_val;
                                    outcomes.discardPayload(&dropped_out);
                                    return .{ .fail = err };
                                },
                                .continue_with => |next| {
                                    var dropped_out = next.output;
                                    outcomes.discardPayload(&dropped_out);
                                    var dropped_err = err;
                                    outcomes.discardPayload(&dropped_err);
                                    if (!sleepDelay(state, next.delay)) return .interrupted;
                                    elapsed = addDuration(elapsed, next.delay) orelse return .{
                                        .die = outcomes.Defect.init(.invalid_configuration, diagnostics.invalid_configuration),
                                    };
                                },
                                .invalid => |defect| {
                                    var dropped_err = err;
                                    outcomes.discardPayload(&dropped_err);
                                    return .{ .die = defect };
                                },
                            }
                        },
                        else => return attempt,
                    }
                }
            }
        }.ready,
    };
}

/// Repeat `source` on success according to a comptime `schedule`, returning the
/// schedule's final output. For runtime-constructed schedules, use `repeatBorrowed`.
pub fn repeat(
    comptime source: anytype,
    comptime schedule: anytype,
) Effect(@TypeOf(schedule).Output, @TypeOf(source).Error, @TypeOf(source).Environment) {
    const Source = @TypeOf(source);
    const E = Source.Error;
    const R = Source.Environment;
    const Sched = @TypeOf(schedule);
    comptime {
        if (!@hasDecl(Sched, "step")) {
            @compileError("Effect.repeat requires a Schedule with pub fn step");
        }
        if (outcomes.ownsPayload(Sched)) {
            @compileError("owning schedule state requires a fresh policy factory");
        }
        if (@hasDecl(Sched, "uses_random") and Sched.uses_random) {
            requireRandomEnvironment(R);
        }
    }
    const Out = Effect(Sched.Output, E, R);

    return .{
        .ready = struct {
            fn ready(env: *const R, _: Out.Value, state: *rt.State) outcomes.Exit(Sched.Output, E) {
                var sched = schedule;
                var elapsed: std.Io.Duration = .zero;
                while (true) {
                    if (state.cancelled()) return .interrupted;
                    const attempt = source.runWithState(env, state);
                    switch (attempt) {
                        .success => |val| {
                            const sample: f64 = if (comptime @hasDecl(Sched, "uses_random") and Sched.uses_random)
                                sampleRandom(R, env)
                            else
                                0.0;
                            switch (sched.step(val, elapsed, sample)) {
                                .stop => |out_val| {
                                    var dropped = val;
                                    outcomes.discardPayload(&dropped);
                                    return .{ .success = out_val };
                                },
                                .continue_with => |next| {
                                    var dropped = val;
                                    outcomes.discardPayload(&dropped);
                                    var dropped_out = next.output;
                                    outcomes.discardPayload(&dropped_out);
                                    if (!sleepDelay(state, next.delay)) return .interrupted;
                                    elapsed = addDuration(elapsed, next.delay) orelse return .{
                                        .die = outcomes.Defect.init(.invalid_configuration, diagnostics.invalid_configuration),
                                    };
                                },
                                .invalid => |defect| {
                                    var dropped = val;
                                    outcomes.discardPayload(&dropped);
                                    return .{ .die = defect };
                                },
                            }
                        },
                        else => return core_effect.recastFailureExit(Sched.Output, E, attempt),
                    }
                }
            }
        }.ready,
    };
}

/// Repeat `source` using a caller-owned `*const Schedule` borrowed for execution.
pub fn repeatBorrowed(
    comptime source: anytype,
    comptime Sched: type,
    schedule_ptr: *const Sched,
) Effect(Sched.Output, @TypeOf(source).Error, @TypeOf(source).Environment) {
    const Source = @TypeOf(source);
    const E = Source.Error;
    const R = Source.Environment;
    comptime {
        if (@hasDecl(Sched, "uses_random") and Sched.uses_random) {
            requireRandomEnvironment(R);
        }
    }
    const Out = Effect(Sched.Output, E, R);

    return .{
        .value = .{ .borrowed = @ptrCast(schedule_ptr) },
        .ready = struct {
            fn ready(env: *const R, stored: Out.Value, state: *rt.State) outcomes.Exit(Sched.Output, E) {
                const initial: *const Sched = @ptrCast(@alignCast(stored.borrowed));
                var sched = initial.*;
                var elapsed: std.Io.Duration = .zero;
                while (true) {
                    if (state.cancelled()) return .interrupted;
                    const attempt = source.runWithState(env, state);
                    switch (attempt) {
                        .success => |val| {
                            const sample: f64 = if (comptime @hasDecl(Sched, "uses_random") and Sched.uses_random)
                                sampleRandom(R, env)
                            else
                                0.0;
                            switch (sched.step(val, elapsed, sample)) {
                                .stop => |out_val| {
                                    var dropped = val;
                                    outcomes.discardPayload(&dropped);
                                    return .{ .success = out_val };
                                },
                                .continue_with => |next| {
                                    var dropped = val;
                                    outcomes.discardPayload(&dropped);
                                    var dropped_out = next.output;
                                    outcomes.discardPayload(&dropped_out);
                                    if (!sleepDelay(state, next.delay)) return .interrupted;
                                    elapsed = addDuration(elapsed, next.delay) orelse return .{
                                        .die = outcomes.Defect.init(.invalid_configuration, diagnostics.invalid_configuration),
                                    };
                                },
                                .invalid => |defect| {
                                    var dropped = val;
                                    outcomes.discardPayload(&dropped);
                                    return .{ .die = defect };
                                },
                            }
                        },
                        else => return core_effect.recastFailureExit(Sched.Output, E, attempt),
                    }
                }
            }
        }.ready,
    };
}

/// Shield `source` from cooperative interruption (`state.protection += 1`) until it completes.
pub fn uninterruptible(comptime source: anytype) @TypeOf(source) {
    const Source = @TypeOf(source);
    const A = Source.Success;
    const E = Source.Error;
    const R = Source.Environment;

    const Adapter = struct {
        const Frame = struct {
            cell: core_effect.WorkCell(@This()) = undefined,
            parent: *Source.Job,
            child: Source.Job = undefined,
            result: outcomes.Exit(A, E) = undefined,

            fn done(state: *rt.State, raw: ?*anyopaque) rt.Step {
                const frame: *@This() = @ptrCast(@alignCast(raw.?));
                state.protection -= 1;
                const parent = frame.parent;
                const res = frame.result;
                var cell = frame.cell;
                cell.deinit();
                return parent.finish(res);
            }
        };

        fn start(state: *rt.State, parent: *Source.Job) rt.Step {
            if (comptime !core_effect.hasMemoryCapability(R)) {
                state.protection += 1;
                defer state.protection -= 1;
                return parent.finish(source.runWithState(parent.env, state));
            }
            const cell = core_effect.WorkCell(Frame).allocate(R, parent.env, state.services, .{
                .parent = parent,
            }) catch |err| {
                const defect = switch (err) {
                    error.OutOfMemory => outcomes.Defect.out_of_memory(diagnostics.allocation_failed),
                    error.MissingRuntimeStorage => outcomes.Defect.init(.invalid_configuration, diagnostics.missing_runtime_storage),
                };
                return parent.finish(.{ .die = defect });
            };
            const frame = cell.ptr();
            frame.cell = cell;
            state.protection += 1;
            frame.child = .{
                .program = source.borrow(),
                .inherited = state.services,
                .env = parent.env,
                .sink = .{
                    .output = &frame.result,
                    .next_step = .{ .data = @ptrCast(frame), .advance = Frame.done },
                },
            };
            return frame.child.step();
        }
    };

    return .{ .start = Adapter.start };
}

/// Run an uninterruptible `cleanup` effect (`Effect(void, E, R)` or `fn (*const R) Effect(void, E, R)`)
/// whenever `source` terminates with `.interrupted`. Cleanup failures are preserved on
/// `.finalization_failed` with `.was_interrupted` as the primary outcome.
pub fn onInterrupt(
    comptime source: anytype,
    comptime cleanup: anytype,
) @TypeOf(source) {
    const Source = @TypeOf(source);
    const A = Source.Success;
    const E = Source.Error;
    const R = Source.Environment;
    const Unit = Effect(void, E, R);
    const cleanup_is_effect = comptime core_effect.isEffect(@TypeOf(cleanup));
    comptime {
        if (cleanup_is_effect) {
            core_effect.requireEffect(@TypeOf(cleanup), E, R, "Effect.onInterrupt");
            if (@TypeOf(cleanup).Success != void) {
                @compileError("Effect.onInterrupt cleanup must be Effect(void, E, R)");
            }
        } else {
            const Res = core_effect.unaryResult(cleanup, *const R, "Effect.onInterrupt");
            core_effect.requireEffect(Res, E, R, "Effect.onInterrupt");
            if (Res.Success != void) {
                @compileError("Effect.onInterrupt cleanup factory must return Effect(void, E, R)");
            }
        }
    }

    return .{
        .ready = struct {
            fn ready(env: *const R, _: Source.Value, state: *rt.State) outcomes.Exit(A, E) {
                const res = source.runWithState(env, state);
                if (res != .interrupted) return res;

                state.protection += 1;
                defer state.protection -= 1;

                var cleanup_prog: Unit = if (comptime cleanup_is_effect) cleanup else cleanup(env);
                defer if (comptime !cleanup_is_effect) cleanup_prog.deinit();

                var cleanup_exit = cleanup_prog.runWithState(env, state);
                if (cleanup_exit == .success) return .interrupted;

                const cleanup_alloc = core_effect.resolveCleanupAllocator(R, env, state.services);
                var storage = outcomes.CleanupStorage(E).init(cleanup_alloc);
                storage.appendExit(void, &cleanup_exit);
                return .{ .finalization_failed = storage.intoFinalization(.was_interrupted) };
            }
        }.ready,
    };
}
