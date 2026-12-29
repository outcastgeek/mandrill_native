//! Pull-demand composition using the canonical `core/stream.zig`, `core/scope.zig`,
//! and `core/effect.zig` kernel backed strictly by `R.memory`.
const std = @import("std");
const effects = @import("../core/effect.zig");
const core_stream = @import("../core/stream.zig");
const core_resources = @import("../core/resources.zig");
const outcomes = @import("../core/outcome.zig");
const rt = @import("../runtime/state.zig");
const scopes = @import("../core/scope.zig");
const diagnostics = @import("../runtime/diagnostics.zig");
const inference = @import("inference.zig");
const ownership = @import("ownership.zig");
const roles = @import("roles.zig");

pub fn requireStream(comptime T: type) void {
    if (@typeInfo(T) != .@"struct" or !@hasDecl(T, "Item") or !@hasDecl(T, "Error") or !@hasDecl(T, "Environment")) @compileError("stream plan requires an exact Stream(Item,E,R)");
    if (T != core_stream.Stream(T.Item, T.Error, T.Environment)) @compileError("stream plan requires an exact Stream(Item,E,R)");
}

/// Append inert stream descriptions. Only the demanded member opens; each
/// member's lexical scope closes before the next member is initialized.
pub fn append(comptime sources: anytype) AppendType(sources) {
    const Source = AppendType(sources);
    const Index = struct { value: usize = 0 };
    return unfold(struct {
        fn initialize(_: *const Source.Environment) Index {
            return .{};
        }
    }.initialize, struct {
        fn next(index: *Index, env: *const Source.Environment) ?Source {
            inline for (sources, 0..) |source, n| if (index.value == n) {
                index.value += 1;
                return source;
            };
            _ = env;
            return null;
        }
    }.next);
}

fn AppendType(comptime sources: anytype) type {
    if (sources.len == 0) @compileError("stream append requires a source to infer Item/E/R");
    const Source = @TypeOf(sources[0]);
    requireStream(Source);
    for (sources) |source| if (@TypeOf(source) != Source) @compileError("stream append item/error/environment mismatch");
    return Source;
}

fn NextStream(comptime initialize: anytype, comptime next: anytype) type {
    const R = inference.environment(initialize, "stream.unfold.initialize");
    const S = inference.unary(initialize, *const R, "stream.unfold.initialize");
    const Selected = inference.result(next, &.{ *S, *const R }, "stream.unfold.next");
    const Optional = if (inference.isEffect(Selected)) Selected.Success else Selected;
    if (@typeInfo(Optional) != .optional) @compileError("stream.unfold.next requires ?Stream(Item,E,R)");
    const Stream = @typeInfo(Optional).optional.child;
    requireStream(Stream);
    if (Stream.Environment != R) @compileError("stream.unfold environment mismatch");
    if (inference.isEffect(Selected) and Selected != effects.Effect(Optional, Stream.Error, R)) @compileError("stream.unfold.next error/environment mismatch");
    ownership.validate(S);
    return Stream;
}

/// A generated per-reader state machine. A next callback selects an inert
/// stream only when the consumer requests another chunk. State owns all values
/// it initializes; generated cleanup runs after the active child scope drains.
pub fn unfold(comptime initialize: anytype, comptime next: anytype) NextStream(initialize, next) {
    const Source = NextStream(initialize, next);
    const A = Source.Item;
    const E = Source.Error;
    const R = Source.Environment;
    const S = inference.unary(initialize, *const R, "stream.unfold.initialize");
    const ChunkType = core_stream.Chunk(A);
    const Reader = core_stream.StreamReader(A, E, R);
    const NextResult = inference.result(next, &.{ *S, *const R }, "stream.unfold.next");
    const ScopeT = scopes.Scope(E, core_resources.scopeDomainFor(R));

    const Frame = struct {
        const Self = @This();
        allocator: std.mem.Allocator,
        io: std.Io,
        state: S,
        scope: ScopeT,
        ended: bool = false,
        reader: ?Reader = null,

        fn open(_: ?*const anyopaque, env: *const R, active: *rt.State) outcomes.Exit(Reader, E) {
            const alloc = effects.resolveWorkAllocator(R, env, active.services) orelse
                return .{ .die = outcomes.Defect.init(.invalid_configuration, diagnostics.missing_runtime_storage) };
            const io = active.services.io orelse rt.services(R, env).io orelse
                return .{ .die = outcomes.Defect.init(.provider_unavailable, diagnostics.provider_unavailable) };
            const frame = alloc.create(Self) catch
                return .{ .die = outcomes.Defect.out_of_memory(diagnostics.allocation_failed) };
            frame.* = .{
                .allocator = alloc,
                .io = io,
                .state = initialize(env),
                .scope = ScopeT.init(alloc, io),
            };
            return .{
                .success = .{
                    .data = @ptrCast(frame),
                    .pull_fn = pull,
                    .deinit_fn = drop,
                    .clone_fn = null,
                },
            };
        }

        fn pull(raw: ?*anyopaque, env: *const R, active: *rt.State) outcomes.Exit(ChunkType, E) {
            const frame: *Self = @ptrCast(@alignCast(raw.?));
            while (true) {
                if (active.cancelled()) return .interrupted;
                if (frame.ended) return .{ .success = .end };

                if (frame.reader) |*active_reader| {
                    const chunk_exit = active_reader.pullDirect(env, active);
                    if (chunk_exit != .success or !chunk_exit.success.isEnd()) {
                        return chunk_exit;
                    }
                    // Current reader ended: close reader and drain lexical child scope before advancing.
                    active_reader.deinit();
                    frame.reader = null;

                    const cleanup_alloc = effects.resolveCleanupAllocator(R, env, active.services) orelse frame.allocator;
                    var storage = outcomes.CleanupStorage(E).init(cleanup_alloc);
                    active.protection += 1;
                    frame.scope.drain(&storage);
                    active.protection -= 1;
                    frame.scope.deinit();
                    frame.scope = ScopeT.init(frame.allocator, frame.io);

                    if (!storage.isEmpty()) {
                        return .{ .finalization_failed = storage.intoFinalization(.succeeded) };
                    }
                }

                const maybe_source: ?Source = if (comptime inference.isEffect(NextResult)) blk: {
                    var sel_prog = next(&frame.state, env);
                    defer sel_prog.deinit();
                    const sel_exit = sel_prog.runWithState(env, active);
                    if (sel_exit != .success) return effects.recastFailureExit(ChunkType, E, sel_exit);
                    break :blk sel_exit.success;
                } else next(&frame.state, env);

                const source = maybe_source orelse {
                    frame.ended = true;
                    return .{ .success = .end };
                };

                const open_exit = source.openDirect(env, active);
                if (open_exit != .success) return effects.recastFailureExit(ChunkType, E, open_exit);
                frame.reader = open_exit.success;
            }
        }

        fn drop(raw: ?*anyopaque) void {
            const frame: *Self = @ptrCast(@alignCast(raw orelse return));
            if (frame.reader) |*r| {
                r.deinit();
                frame.reader = null;
            }
            var storage = outcomes.CleanupStorage(E).init(frame.allocator);
            frame.scope.drain(&storage);
            storage.deinit();
            frame.scope.deinit();
            ownership.discard(&frame.state);
            const alloc = frame.allocator;
            alloc.destroy(frame);
        }
    };

    return .{
        .ctx = null,
        .open_fn = Frame.open,
    };
}

fn LoopStream(comptime supplied: anytype) type {
    roles.validate(roles.recordType(supplied), "stream.loop", &.{ "initialize", "condition", "body", "advance" }, &.{});
    const R = inference.environment(roles.get("initialize", supplied), "stream.loop.initialize");
    const S = inference.unary(roles.get("initialize", supplied), *const R, "stream.loop.initialize");
    if (inference.result(roles.get("condition", supplied), &.{ *const S, *const R }, "stream.loop.condition") != bool) @compileError("stream.loop.condition requires bool");
    if (inference.result(roles.get("advance", supplied), &.{ *S, *const R }, "stream.loop.advance") != void) @compileError("stream.loop.advance requires void; use unfold for Effect-driven iteration selection");
    const Stream = inference.result(roles.get("body", supplied), &.{ *S, *const R }, "stream.loop.body");
    requireStream(Stream);
    if (Stream.Environment != R) @compileError("stream.loop.body environment mismatch");
    return Stream;
}

/// Generate loop cursor and lexical iteration scopes from application roles.
/// Advance runs after the previous reader drains, never across a live yield.
pub fn loop(comptime supplied: anytype) LoopStream(supplied) {
    const Stream = LoopStream(supplied);
    const R = Stream.Environment;
    const S = inference.unary(roles.get("initialize", supplied), *const R, "stream.loop.initialize");
    const State = struct {
        pub const effect_owned_payload = true;
        value: S,
        first: bool = true,
        pub fn deinit(self: *@This()) void {
            ownership.discard(&self.value);
        }
    };
    return unfold(struct {
        fn initialize(env: *const R) State {
            return .{ .value = roles.get("initialize", supplied)(env) };
        }
    }.initialize, struct {
        fn next(state: *State, env: *const R) ?Stream {
            if (!state.first) roles.get("advance", supplied)(&state.value, env);
            state.first = false;
            if (!roles.get("condition", supplied)(&state.value, env)) return null;
            return roles.get("body", supplied)(&state.value, env);
        }
    }.next);
}

fn BoundStream(comptime source: anytype, comptime continuation: anytype) type {
    const Source = @TypeOf(source);
    inference.requireEffect(Source, "stream.bind source");
    const Stream = inference.result(continuation, &.{ *const Source.Success, *const Source.Environment }, "stream.bind continuation");
    requireStream(Stream);
    if (Stream.Error != Source.Error or Stream.Environment != Source.Environment) @compileError("stream.bind item/error/environment mismatch");
    return Stream;
}

/// Bind an ordinary Effect into a stream without running it before demand.
/// Its value lives in the generated reader state through all yielded work.
pub fn bind(comptime source: anytype, comptime continuation: anytype) BoundStream(source, continuation) {
    const Stream = BoundStream(source, continuation);
    const A = @TypeOf(source).Success;
    const R = Stream.Environment;
    const Next = effects.Effect(?Stream, Stream.Error, R);
    const State = struct {
        pub const effect_owned_payload = true;
        initialized: bool = false,
        value: A = undefined,
        pub fn deinit(self: *@This()) void {
            if (self.initialized) outcomes.discardPayload(&self.value);
        }
    };
    return unfold(struct {
        fn initialize(_: *const R) State {
            return .{};
        }
    }.initialize, struct {
        fn next(state: *State, env: *const R) Next {
            if (state.initialized) return Next.succeed(null);
            var described = source;
            return described.flatMapCapturedOwned(env, ?Stream, state, struct {
                fn completed(pointer: *const *State, value: A, current: *const R) Next {
                    pointer.*.value = value;
                    pointer.*.initialized = true;
                    return Next.succeed(continuation(&pointer.*.value, current));
                }
            }.completed);
        }
    }.next);
}

/// Validate both branches, and select exactly one after the first demand.
pub fn branch(comptime condition: anytype, comptime when_true: anytype, comptime when_false: @TypeOf(when_true)) @TypeOf(when_true) {
    const Source = @TypeOf(condition);
    inference.requireEffect(Source, "stream.branch condition");
    if (Source.Success != bool) @compileError("stream.branch condition requires Effect(bool,E,R)");
    return bind(condition, struct {
        fn select(value: *const bool, _: *const Source.Environment) @TypeOf(when_true) {
            return if (value.*) when_true else when_false;
        }
    }.select);
}

fn YieldType(comptime Source: type) type {
    inference.requireEffect(Source, "stream.yield");
    return core_stream.Stream(Source.Success, Source.Error, Source.Environment);
}

/// Yield one value on demand using zero-allocation `Chunk(A).inline_one`.
/// The generated binding owns the value until the yielded chunk is consumed
/// and the lexical child reader closes.
pub fn yieldEffect(comptime source: anytype) YieldType(@TypeOf(source)) {
    const Effect = @TypeOf(source);
    comptime inference.requireEffect(Effect, "stream.yield");
    const A = Effect.Success;
    const E = Effect.Error;
    const R = Effect.Environment;
    const Stream = core_stream.Stream(A, E, R);
    const ChunkType = core_stream.Chunk(A);
    const Reader = core_stream.StreamReader(A, E, R);

    const Cursor = struct {
        alloc: std.mem.Allocator,
        item: *const A,
        emitted: bool = false,

        fn open(ctx_raw: ?*const anyopaque, env: *const R, active: *rt.State) outcomes.Exit(Reader, E) {
            const alloc = effects.resolveWorkAllocator(R, env, active.services) orelse
                return .{ .die = outcomes.Defect.init(.invalid_configuration, diagnostics.missing_runtime_storage) };
            const cursor = alloc.create(@This()) catch
                return .{ .die = outcomes.Defect.out_of_memory(diagnostics.allocation_failed) };
            cursor.* = .{
                .alloc = alloc,
                .item = @ptrCast(@alignCast(ctx_raw.?)),
                .emitted = false,
            };
            return .{
                .success = .{
                    .data = @ptrCast(cursor),
                    .pull_fn = pull,
                    .deinit_fn = drop,
                    .clone_fn = null,
                },
            };
        }

        fn pull(raw: ?*anyopaque, _: *const R, active: *rt.State) outcomes.Exit(ChunkType, E) {
            if (active.cancelled()) return .interrupted;
            const cursor: *@This() = @ptrCast(@alignCast(raw.?));
            if (cursor.emitted) return .{ .success = .end };
            cursor.emitted = true;
            const cloned = outcomes.clonePayload(cursor.item.*) catch
                return .{ .die = outcomes.Defect.out_of_memory(diagnostics.allocation_failed) };
            return .{ .success = .{ .inline_one = cloned } };
        }

        fn drop(raw: ?*anyopaque) void {
            const cursor: *@This() = @ptrCast(@alignCast(raw orelse return));
            const alloc = cursor.alloc;
            alloc.destroy(cursor);
        }
    };

    return bind(source, struct {
        fn select(value: *const A, _: *const R) Stream {
            return .{
                .ctx = @ptrCast(value),
                .open_fn = Cursor.open,
            };
        }
    }.select);
}
