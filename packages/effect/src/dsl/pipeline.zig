//! Heterogeneous compile-time stage recursion; owned stages consume their
//! sources and use the ordinary Effect description ownership chain backed by
//! sealed `R.memory`.
const std = @import("std");
const effects = @import("../core/effect.zig");
const combinators = @import("../core/combinators.zig");
const provision = @import("../core/provision.zig");
const outcomes = @import("../core/outcome.zig");
const rt = @import("../runtime/state.zig");
const diagnostics = @import("../runtime/diagnostics.zig");
const inference = @import("inference.zig");
const ownership = @import("ownership.zig");

const Kind = enum { map, bind, recover, map_error };

fn Stage(comptime kind: Kind, comptime run: anytype, comptime label: []const u8) type {
    return struct {
        pub fn Output(comptime Source: type) type {
            return struct {
                const Type = outputType(Source);
            }.Type;
        }
        fn outputType(comptime Source: type) type {
            inference.requireEffect(Source, "pipeline " ++ label);
            const Input = if (kind == .recover or kind == .map_error) Source.Error else Source.Success;
            const CallbackResult = if (kind == .bind) inference.continuation(run, Input, Source.Environment, "pipeline " ++ label) else inference.unary(run, Input, "pipeline " ++ label);
            if (kind == .bind or kind == .recover) {
                inference.requireEffect(CallbackResult, "pipeline " ++ label);
                if (CallbackResult.Error != Source.Error) @compileError("pipeline " ++ label ++ " error type mismatch; use explicit mapError");
                if (CallbackResult.Environment != Source.Environment) @compileError("pipeline " ++ label ++ " environment mismatch; use explicit project/provide");
                if (kind == .recover and CallbackResult.Success != Source.Success) @compileError("pipeline " ++ label ++ " recovery success type mismatch");
                return CallbackResult;
            }
            return if (kind == .map) effects.Effect(CallbackResult, Source.Error, Source.Environment) else effects.Effect(Source.Success, CallbackResult, Source.Environment);
        }
        pub fn static(_: @This(), comptime source: anytype) Output(@TypeOf(source)) {
            return switch (kind) {
                .map => source.map(run),
                .bind => source.flatMap(run),
                .recover => source.catchAll(run),
                .map_error => source.mapError(run),
            };
        }
        pub fn owned(_: @This(), source: anytype, env: anytype) Output(@TypeOf(source.*)) {
            const Source = @TypeOf(source.*);
            const Out = Output(Source);
            const BuildR = @typeInfo(@TypeOf(env)).pointer.child;
            const alloc = effects.resolveWorkAllocator(BuildR, env, .{}) orelse {
                source.deinit();
                return Out.die(outcomes.Defect.init(.invalid_configuration, diagnostics.missing_runtime_storage));
            };
            return switch (kind) {
                .map => ownedMapOrBind(Source, Out, source, alloc, false, run),
                .bind => ownedMapOrBind(Source, Out, source, alloc, true, run),
                .recover => ownedRecoverOrMapError(Source, Out, source, alloc, true, run),
                .map_error => ownedRecoverOrMapError(Source, Out, source, alloc, false, run),
            };
        }
    };
}

fn ownedMapOrBind(
    comptime Source: type,
    comptime Out: type,
    source: *Source,
    alloc: std.mem.Allocator,
    comptime is_bind: bool,
    comptime run: anytype,
) Out {
    const R = Source.Environment;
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
            cell: effects.WorkCell(@This()) = undefined,
            parent: *Out.Job,
            child: Source.Job = undefined,
            result: outcomes.Exit(Source.Success, Source.Error) = undefined,

            fn done(state: *rt.State, raw: ?*anyopaque) rt.Step {
                const frame: *@This() = @ptrCast(@alignCast(raw.?));
                const parent = frame.parent;
                const src_exit = frame.result;
                var cell = frame.cell;
                cell.deinit();

                if (src_exit != .success) {
                    return parent.finish(effects.recastFailureExit(Out.Success, Out.Error, src_exit));
                }
                if (state.cancelled()) {
                    var dropped = src_exit;
                    dropped.deinit();
                    return parent.finish(.interrupted);
                }
                if (comptime is_bind) {
                    const info = comptime inference.info(run, "pipeline.bind");
                    const next_prog = if (comptime info.param_types.len == 2)
                        run(src_exit.success, parent.env)
                    else
                        run(src_exit.success);
                    parent.replace(next_prog);
                    return parent.step();
                } else {
                    return parent.finish(.{ .success = run(src_exit.success) });
                }
            }
        };

        fn start(state: *rt.State, parent: *Out.Job) rt.Step {
            const node: *const @This() = @ptrCast(@alignCast(parent.program.value.borrowed));
            const cell = effects.WorkCell(Frame).allocate(R, parent.env, state.services, .{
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
                .owned = node.source_prog.ownership,
                .env = parent.env,
                .sink = .{
                    .output = &frame.result,
                    .next_step = .{
                        .data = @ptrCast(frame),
                        .advance = Frame.done,
                    },
                },
            };
            if (node.source_prog.ownership) |own| own.retain();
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
        .source_prog = source.*,
    };
    source.* = undefined;
    return .{
        .value = .{ .borrowed = @ptrCast(node) },
        .resolve = Node.resolve,
        .start = Node.start,
        .ownership = &node.header,
    };
}

fn ownedRecoverOrMapError(
    comptime Source: type,
    comptime Out: type,
    source: *Source,
    alloc: std.mem.Allocator,
    comptime is_recover: bool,
    comptime run: anytype,
) Out {
    const R = Source.Environment;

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
            cell: effects.WorkCell(@This()) = undefined,
            parent: *Out.Job,
            child: Source.Job = undefined,
            result: outcomes.Exit(Source.Success, Source.Error) = undefined,

            fn done(state: *rt.State, raw: ?*anyopaque) rt.Step {
                const frame: *@This() = @ptrCast(@alignCast(raw.?));
                const parent = frame.parent;
                const src_exit = frame.result;
                var cell = frame.cell;
                cell.deinit();

                if (comptime is_recover) {
                    if (src_exit != .fail) {
                        return parent.finish(effects.recastFailureExit(Out.Success, Out.Error, src_exit));
                    }
                    if (state.cancelled()) {
                        var dropped = src_exit;
                        dropped.deinit();
                        return parent.finish(.interrupted);
                    }
                    const next_prog = run(src_exit.fail);
                    parent.replace(next_prog);
                    return parent.step();
                } else {
                    const mapped = outcomes.mapError(Source.Success, Source.Error, Out.Error, src_exit, run);
                    return parent.finish(mapped);
                }
            }
        };

        fn start(state: *rt.State, parent: *Out.Job) rt.Step {
            const node: *const @This() = @ptrCast(@alignCast(parent.program.value.borrowed));
            const cell = effects.WorkCell(Frame).allocate(R, parent.env, state.services, .{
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
                .owned = node.source_prog.ownership,
                .env = parent.env,
                .sink = .{
                    .output = &frame.result,
                    .next_step = .{
                        .data = @ptrCast(frame),
                        .advance = Frame.done,
                    },
                },
            };
            if (node.source_prog.ownership) |own| own.retain();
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
        .source_prog = source.*,
    };
    source.* = undefined;
    return .{
        .value = .{ .borrowed = @ptrCast(node) },
        .resolve = Node.resolve,
        .start = Node.start,
        .ownership = &node.header,
    };
}

pub fn map(comptime run: anytype) Stage(.map, run, "map") {
    return .{};
}
pub fn bind(comptime run: anytype) Stage(.bind, run, "bind") {
    return .{};
}
pub fn recover(comptime run: anytype) Stage(.recover, run, "recover") {
    return .{};
}
pub fn mapError(comptime run: anytype) Stage(.map_error, run, "mapError") {
    return .{};
}
pub fn labeled(comptime label: []const u8, comptime kind: Kind, comptime run: anytype) Stage(kind, run, label) {
    return .{};
}

pub fn project(comptime run: anytype) Project(run) {
    return .{};
}
fn Project(comptime run: anytype) type {
    const Large = inference.environment(run, "pipeline.project");
    return struct {
        pub fn Output(comptime Source: type) type {
            if (inference.unary(run, *const Large, "pipeline.project") != *const Source.Environment) @compileError("pipeline.project expected pointer to source environment");
            return effects.Effect(Source.Success, Source.Error, Large);
        }
        pub fn static(_: @This(), comptime source: anytype) Output(@TypeOf(source)) {
            return source.provideSome(Large, run);
        }
        pub fn owned(_: @This(), source: anytype, env: anytype) Output(@TypeOf(source.*)) {
            const Source = @TypeOf(source.*);
            const Out = Output(Source);
            const BuildR = @typeInfo(@TypeOf(env)).pointer.child;
            const alloc = effects.resolveWorkAllocator(BuildR, env, .{}) orelse {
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

                fn resolve(outer_env: *const Large, stored: Out.Value) rt.Services {
                    const node: *const @This() = @ptrCast(@alignCast(stored.borrowed));
                    const outer_svcs = rt.services(Large, outer_env);
                    const inner_env = run(outer_env);
                    const inner_svcs = if (comptime @typeInfo(@TypeOf(inner_env)) == .pointer)
                        node.source_prog.resolveServices(inner_env)
                    else
                        node.source_prog.resolveServices(&inner_env);
                    return inner_svcs.inherit(outer_svcs);
                }

                const Frame = struct {
                    cell: effects.WorkCell(@This()) = undefined,
                    parent: *Out.Job,
                    child: Source.Job = undefined,
                    result: outcomes.Exit(Source.Success, Source.Error) = undefined,
                    inner_val: if (@typeInfo(inference.unary(run, *const Large, "pipeline.project")) == .pointer) void else Source.Environment = undefined,

                    fn done(_: *rt.State, raw: ?*anyopaque) rt.Step {
                        const frame: *@This() = @ptrCast(@alignCast(raw.?));
                        const parent = frame.parent;
                        const src_exit = frame.result;
                        var cell = frame.cell;
                        cell.deinit();
                        return parent.finish(src_exit);
                    }
                };

                fn start(state: *rt.State, parent: *Out.Job) rt.Step {
                    const node: *const @This() = @ptrCast(@alignCast(parent.program.value.borrowed));
                    const cell = effects.WorkCell(Frame).allocate(Large, parent.env, state.services, .{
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
                    const inner_ptr: *const Source.Environment = if (comptime @typeInfo(inference.unary(run, *const Large, "pipeline.project")) == .pointer)
                        run(parent.env)
                    else blk: {
                        frame.inner_val = run(parent.env);
                        break :blk &frame.inner_val;
                    };
                    frame.child = .{
                        .program = node.source_prog.borrow(),
                        .inherited = state.services,
                        .owned = node.source_prog.ownership,
                        .env = inner_ptr,
                        .sink = .{
                            .output = &frame.result,
                            .next_step = .{
                                .data = @ptrCast(frame),
                                .advance = Frame.done,
                            },
                        },
                    };
                    if (node.source_prog.ownership) |own| own.retain();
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
                .source_prog = source.*,
            };
            source.* = undefined;
            return .{
                .value = .{ .borrowed = @ptrCast(node) },
                .resolve = Node.resolve,
                .start = Node.start,
                .ownership = &node.header,
            };
        }
    };
}

pub fn captured(capture: anytype, comptime run: anytype) Captured(@TypeOf(capture), run) {
    return .{ .capture = capture };
}
fn Captured(comptime C: type, comptime run: anytype) type {
    return struct {
        capture: C,
        pub fn Output(comptime Source: type) type {
            const Out = inference.result(run, &.{ *const C, Source.Success, *const Source.Environment }, "pipeline.captured");
            @import("../dsl.zig").checkContext(Out, Source.Error, Source.Environment, "pipeline.captured");
            return Out;
        }
        pub fn owned(self: @This(), source: anytype, env: anytype) Output(@TypeOf(source.*)) {
            const Source = @TypeOf(source.*);
            const Out = Output(Source);
            const Stored = ownership.Capture(C);
            return combinators.flatMapCapturedOwned(source, env, Out.Success, Stored{ .value = self.capture }, struct {
                fn next(value: *const Stored, input: Source.Success, current: *const Source.Environment) Out {
                    return run(&value.value, input, current);
                }
            }.next);
        }
    };
}

pub fn Result(comptime Source: type, comptime Stages: type, comptime index: usize) type {
    return struct {
        const Type = resultType(Source, Stages, index);
    }.Type;
}
fn resultType(comptime Source: type, comptime Stages: type, comptime index: usize) type {
    const fields = @typeInfo(Stages).@"struct".field_types;
    if (index == fields.len) return Source;
    const StageType = fields[index];
    if (!@hasDecl(StageType, "Output")) @compileError("pipeline stage " ++ std.fmt.comptimePrint("{d}", .{index}) ++ " requires a checked stage descriptor");
    return Result(StageType.Output(Source), Stages, index + 1);
}

pub fn pipe(comptime source: anytype, comptime stages: anytype) Result(@TypeOf(source), @TypeOf(stages), 0) {
    return staticAt(source, stages, 0);
}
fn staticAt(comptime source: anytype, comptime stages: anytype, comptime index: usize) Result(@TypeOf(source), @TypeOf(stages), index) {
    return struct {
        const value = staticValue(source, stages, index);
    }.value;
}
fn staticValue(comptime source: anytype, comptime stages: anytype, comptime index: usize) Result(@TypeOf(source), @TypeOf(stages), index) {
    if (index == stages.len) return source;
    return staticAt(stages[index].static(source), stages, index + 1);
}

pub fn owned(source: anytype, env: anytype, stages: anytype) Result(@TypeOf(source.*), @TypeOf(stages), 0) {
    if (@typeInfo(@TypeOf(source)).pointer.attrs.@"const") @compileError("owned pipeline requires a mutable consuming source");
    if (stages.len == 0) @compileError("empty consuming pipeline cannot copy an owner; use explicit transfer");
    return ownedAt(source, env, stages, 0);
}
fn ownedAt(source: anytype, env: anytype, stages: anytype, comptime index: usize) Result(@TypeOf(source.*), @TypeOf(stages), index) {
    if (index == stages.len) return transfer(source);
    var next = stages[index].owned(source, env);
    return ownedAt(&next, env, stages, index + 1);
}

/// Explicit move for an empty chain. Invalidates the original description.
pub fn transfer(source: anytype) @TypeOf(source.*) {
    if (@typeInfo(@TypeOf(source)).pointer.attrs.@"const") @compileError("transfer requires a mutable consuming source");
    const moved = source.*;
    source.* = undefined;
    return moved;
}
