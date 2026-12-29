//! Environment provision combinators (`provide`, `provideSome`,
//! `provideSomeOwned`, `provideSomeCaptured`).
//!
//! Provision strictly preserves the enclosing consumer's `R.memory`, `R.io`,
//! regions, and cancellation via `Services.inherit` (`enclosing.inherit(inner)`)
//! so inner provisioned environments can NEVER escape the consumer's memory
//! budget, I/O topology, or logical cancellation token.

const std = @import("std");
const rt = @import("../runtime/state.zig");
const diagnostics = @import("../runtime/diagnostics.zig");
const outcomes = @import("outcome.zig");
const core_effect = @import("effect.zig");

const Effect = core_effect.Effect;

fn ProjectionKind(comptime Inner: type, comptime Projected: type, comptime operation: []const u8) enum { pointer, value } {
    if (Projected == *const Inner) return .pointer;
    if (Projected == Inner) return .value;
    @compileError(operation ++ " projection must return " ++ @typeName(*const Inner) ++ " or " ++ @typeName(Inner) ++ "; got " ++ @typeName(Projected));
}

/// Merge services so enclosing consumer `memory`, `io`, `cancellation`, and
/// region bindings always take precedence over inner provisioned environments.
/// Inner services only fill fields absent in the enclosing environment (e.g. `Outer == void`).
pub inline fn preserveEnclosingServices(enclosing: rt.Services, inner: rt.Services) rt.Services {
    return enclosing.inherit(inner);
}

/// Satisfy all environment requirements of `source` with a compile-time `env_value`,
/// producing an `Effect(A, E, void)`. Any enclosing `state.services` (memory, io,
/// cancellation) remain preserved via `Services.inherit`.
pub fn provide(
    comptime source: anytype,
    comptime env_value: @TypeOf(source).Environment,
) Effect(@TypeOf(source).Success, @TypeOf(source).Error, void) {
    const Source = @TypeOf(source);
    const A = Source.Success;
    const E = Source.Error;
    const Inner = Source.Environment;
    const Out = Effect(A, E, void);

    const static_env: Inner = env_value;

    const Adapter = struct {
        fn resolve(_: *const void, _: Out.Value) rt.Services {
            return source.resolveServices(&static_env);
        }

        const Frame = struct {
            cell: core_effect.WorkCell(@This()) = undefined,
            parent: *Out.Job,
            saved_services: rt.Services,
            child: Source.Job = undefined,
            result: outcomes.Exit(A, E) = undefined,

            fn done(state: *rt.State, raw: ?*anyopaque) rt.Step {
                const frame: *@This() = @ptrCast(@alignCast(raw.?));
                state.services = frame.saved_services;
                const parent = frame.parent;
                const res = frame.result;
                var cell = frame.cell;
                cell.deinit();
                return parent.finish(res);
            }
        };

        fn start(state: *rt.State, parent: *Out.Job) rt.Step {
            const saved = state.services;
            const preserved = preserveEnclosingServices(saved, source.resolveServices(&static_env));
            if (comptime !core_effect.hasMemoryCapability(Inner)) {
                state.services = preserved;
                defer state.services = saved;
                return parent.finish(source.runWithState(&static_env, state));
            }
            const cell = core_effect.WorkCell(Frame).allocate(Inner, &static_env, preserved, .{
                .parent = parent,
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
            state.services = preserved;
            frame.child = .{
                .program = source.borrow(),
                .inherited = preserved,
                .env = &static_env,
                .sink = .{
                    .output = &frame.result,
                    .next_step = .{ .data = @ptrCast(frame), .advance = Frame.done },
                },
            };
            return frame.child.step();
        }
    };

    return .{
        .start = Adapter.start,
        .resolve = Adapter.resolve,
    };
}

/// Project an `Outer` environment into `source`'s required `Inner` environment via
/// `project: fn (*const Outer) *const Inner` or `fn (*const Outer) Inner`.
/// Preserves `Outer`'s `memory`, `io`, regions, and `cancellation` via `Services.inherit`.
pub fn provideSome(
    comptime source: anytype,
    comptime Outer: type,
    comptime project: anytype,
) Effect(@TypeOf(source).Success, @TypeOf(source).Error, Outer) {
    const Source = @TypeOf(source);
    const A = Source.Success;
    const E = Source.Error;
    const Inner = Source.Environment;
    const Out = Effect(A, E, Outer);
    const Projected = comptime core_effect.unaryResult(project, *const Outer, "Effect.provideSome");
    const kind = comptime ProjectionKind(Inner, Projected, "Effect.provideSome");

    const Adapter = struct {
        fn resolve(outer_env: *const Outer, _: Out.Value) rt.Services {
            const outer_svcs = rt.services(Outer, outer_env);
            if (comptime kind == .pointer) {
                return preserveEnclosingServices(outer_svcs, source.resolveServices(project(outer_env)));
            } else {
                const inner_val = project(outer_env);
                return preserveEnclosingServices(outer_svcs, source.resolveServices(&inner_val));
            }
        }

        const Frame = struct {
            cell: core_effect.WorkCell(@This()) = undefined,
            parent: *Out.Job,
            saved_services: rt.Services,
            inner_storage: if (kind == .value) Inner else void = undefined,
            child: Source.Job = undefined,
            result: outcomes.Exit(A, E) = undefined,

            fn done(state: *rt.State, raw: ?*anyopaque) rt.Step {
                const frame: *@This() = @ptrCast(@alignCast(raw.?));
                state.services = frame.saved_services;
                const parent = frame.parent;
                const res = frame.result;
                var cell = frame.cell;
                cell.deinit();
                return parent.finish(res);
            }
        };

        fn start(state: *rt.State, parent: *Out.Job) rt.Step {
            const saved = state.services;
            const outer_svcs = preserveEnclosingServices(saved, rt.services(Outer, parent.env));

            if (comptime !core_effect.hasMemoryCapability(Outer)) {
                if (comptime kind == .pointer) {
                    const inner_ptr = project(parent.env);
                    const preserved = preserveEnclosingServices(outer_svcs, source.resolveServices(inner_ptr));
                    state.services = preserved;
                    defer state.services = saved;
                    return parent.finish(source.runWithState(inner_ptr, state));
                } else {
                    const inner_val = project(parent.env);
                    const preserved = preserveEnclosingServices(outer_svcs, source.resolveServices(&inner_val));
                    state.services = preserved;
                    defer state.services = saved;
                    return parent.finish(source.runWithState(&inner_val, state));
                }
            }

            const cell = core_effect.WorkCell(Frame).allocate(Outer, parent.env, outer_svcs, .{
                .parent = parent,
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

            const inner_ptr: *const Inner = if (comptime kind == .pointer)
                project(parent.env)
            else blk: {
                frame.inner_storage = project(parent.env);
                break :blk &frame.inner_storage;
            };

            const preserved = preserveEnclosingServices(outer_svcs, source.resolveServices(inner_ptr));
            state.services = preserved;
            frame.child = .{
                .program = source.borrow(),
                .inherited = preserved,
                .env = inner_ptr,
                .sink = .{
                    .output = &frame.result,
                    .next_step = .{ .data = @ptrCast(frame), .advance = Frame.done },
                },
            };
            return frame.child.step();
        }
    };

    return .{
        .start = Adapter.start,
        .resolve = Adapter.resolve,
    };
}

/// Project `Outer` into an owned runtime `*Effect(A, E, Inner)`, retaining its
/// description chain in a node allocated strictly from `Outer`'s `R.memory` work
/// allocator. Consumes `source.*` and preserves `Outer`'s memory and I/O topology.
pub fn provideSomeOwned(
    source: anytype,
    comptime Outer: type,
    env: *const Outer,
    comptime project: anytype,
) Effect(@typeInfo(@TypeOf(source)).pointer.child.Success, @typeInfo(@TypeOf(source)).pointer.child.Error, Outer) {
    const Source = @typeInfo(@TypeOf(source)).pointer.child;
    const A = Source.Success;
    const E = Source.Error;
    const Inner = Source.Environment;
    const Out = Effect(A, E, Outer);
    comptime core_effect.requireWorkMemory(Outer, "provision.provideSomeOwned");
    const Projected = comptime core_effect.unaryResult(project, *const Outer, "provision.provideSomeOwned");
    const kind = comptime ProjectionKind(Inner, Projected, "provision.provideSomeOwned");

    const svcs = rt.services(Outer, env);
    const alloc = core_effect.resolveWorkAllocator(Outer, env, svcs) orelse {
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

        fn resolve(outer_env: *const Outer, stored: Out.Value) rt.Services {
            const node: *const @This() = @ptrCast(@alignCast(stored.borrowed));
            const outer_svcs = rt.services(Outer, outer_env);
            if (comptime kind == .pointer) {
                return preserveEnclosingServices(outer_svcs, node.source_prog.resolveServices(project(outer_env)));
            } else {
                const inner_val = project(outer_env);
                return preserveEnclosingServices(outer_svcs, node.source_prog.resolveServices(&inner_val));
            }
        }

        const Frame = struct {
            cell: core_effect.WorkCell(@This()) = undefined,
            parent: *Out.Job,
            saved_services: rt.Services,
            inner_storage: if (kind == .value) Inner else void = undefined,
            child: Source.Job = undefined,
            result: outcomes.Exit(A, E) = undefined,

            fn done(state: *rt.State, raw: ?*anyopaque) rt.Step {
                const frame: *@This() = @ptrCast(@alignCast(raw.?));
                state.services = frame.saved_services;
                const parent = frame.parent;
                const res = frame.result;
                var cell = frame.cell;
                cell.deinit();
                return parent.finish(res);
            }
        };

        fn start(state: *rt.State, parent: *Out.Job) rt.Step {
            const node: *const @This() = @ptrCast(@alignCast(parent.program.value.borrowed));
            const saved = state.services;
            const outer_svcs = preserveEnclosingServices(saved, rt.services(Outer, parent.env));

            const cell = core_effect.WorkCell(Frame).allocate(Outer, parent.env, outer_svcs, .{
                .parent = parent,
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

            const inner_ptr: *const Inner = if (comptime kind == .pointer)
                project(parent.env)
            else blk: {
                frame.inner_storage = project(parent.env);
                break :blk &frame.inner_storage;
            };

            const preserved = preserveEnclosingServices(outer_svcs, node.source_prog.resolveServices(inner_ptr));
            state.services = preserved;
            frame.child = .{
                .program = node.source_prog.borrow(),
                .inherited = preserved,
                .env = inner_ptr,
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
        .resolve = Node.resolve,
        .ownership = &node.header,
    };
}

/// Project `Outer` and a moved runtime `capture` into `source`'s `Inner` environment,
/// storing `capture` strictly inside `Outer`'s `R.memory` work allocator while
/// preserving `Outer`'s memory and I/O topology via `Services.inherit`.
pub fn provideSomeCaptured(
    comptime source: anytype,
    comptime Outer: type,
    env: *const Outer,
    capture: anytype,
    comptime project: anytype,
) Effect(@TypeOf(source).Success, @TypeOf(source).Error, Outer) {
    const Source = @TypeOf(source);
    const A = Source.Success;
    const E = Source.Error;
    const Inner = Source.Environment;
    const Capture = @TypeOf(capture);
    const Out = Effect(A, E, Outer);
    comptime core_effect.requireWorkMemory(Outer, "provision.provideSomeCaptured");

    const info = comptime core_effect.fnInfo(project, "provision.provideSomeCaptured");
    const Projected = comptime if (info.param_types.len == 2)
        core_effect.resultType(project, &.{ *const Capture, *const Outer }, "provision.provideSomeCaptured")
    else
        core_effect.unaryResult(project, *const Capture, "provision.provideSomeCaptured");
    const kind = comptime ProjectionKind(Inner, Projected, "provision.provideSomeCaptured");

    const svcs = rt.services(Outer, env);
    const alloc = core_effect.resolveWorkAllocator(Outer, env, svcs) orelse {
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

        fn callProject(payload: *const Capture, outer_env: *const Outer) Projected {
            return if (comptime info.param_types.len == 2)
                project(payload, outer_env)
            else
                project(payload);
        }

        fn resolve(outer_env: *const Outer, stored: Out.Value) rt.Services {
            const node: *const @This() = @ptrCast(@alignCast(stored.borrowed));
            const outer_svcs = rt.services(Outer, outer_env);
            if (comptime kind == .pointer) {
                return preserveEnclosingServices(outer_svcs, source.resolveServices(callProject(&node.payload, outer_env)));
            } else {
                const inner_val = callProject(&node.payload, outer_env);
                return preserveEnclosingServices(outer_svcs, source.resolveServices(&inner_val));
            }
        }

        const Frame = struct {
            cell: core_effect.WorkCell(@This()) = undefined,
            parent: *Out.Job,
            saved_services: rt.Services,
            inner_storage: if (kind == .value) Inner else void = undefined,
            child: Source.Job = undefined,
            result: outcomes.Exit(A, E) = undefined,

            fn done(state: *rt.State, raw: ?*anyopaque) rt.Step {
                const frame: *@This() = @ptrCast(@alignCast(raw.?));
                state.services = frame.saved_services;
                const parent = frame.parent;
                const res = frame.result;
                var cell = frame.cell;
                cell.deinit();
                return parent.finish(res);
            }
        };

        fn start(state: *rt.State, parent: *Out.Job) rt.Step {
            const node: *const @This() = @ptrCast(@alignCast(parent.program.value.borrowed));
            const saved = state.services;
            const outer_svcs = preserveEnclosingServices(saved, rt.services(Outer, parent.env));

            const cell = core_effect.WorkCell(Frame).allocate(Outer, parent.env, outer_svcs, .{
                .parent = parent,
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

            const inner_ptr: *const Inner = if (comptime kind == .pointer)
                callProject(&node.payload, parent.env)
            else blk: {
                frame.inner_storage = callProject(&node.payload, parent.env);
                break :blk &frame.inner_storage;
            };

            const preserved = preserveEnclosingServices(outer_svcs, source.resolveServices(inner_ptr));
            state.services = preserved;
            frame.child = .{
                .program = source.borrow(),
                .inherited = preserved,
                .env = inner_ptr,
                .sink = .{
                    .output = &frame.result,
                    .next_step = .{ .data = @ptrCast(frame), .advance = Frame.done },
                },
            };
            return frame.child.step();
        }
    };

    const node = alloc.create(Node) catch {
        var abandoned = capture;
        outcomes.discardPayload(&abandoned);
        return Out.die(outcomes.Defect.out_of_memory(diagnostics.allocation_failed));
    };
    node.* = .{
        .header = .{
            .previous = null,
            .allocator = alloc,
            .destroy = Node.destroy,
            .origin = .effect,
        },
        .payload = capture,
    };
    return .{
        .value = .{ .borrowed = @ptrCast(node) },
        .start = Node.start,
        .resolve = Node.resolve,
        .ownership = &node.header,
    };
}
