//! Canonical budgeted stream DSL built directly on `core/stream.zig` and `core/sink.zig`.
//!
//! Uses `Chunk(A).inline_one` for single-item emission so iterator sources,
//! `map`, `filter`, and `take` perform ZERO per-item `alloc(A, 1)` heap allocations
//! and ZERO per-pull `deferredPull` nodes. All cursor/operator control blocks allocate
//! strictly from sealed `R.memory`'s work region (never `R.allocator` or ambient allocators).

const std = @import("std");
const state = @import("../runtime/state.zig");
const outcomes = @import("../core/outcome.zig");
const effect_mod = @import("../core/effect.zig");
const stream_mod = @import("../core/stream.zig");
const sink_mod = @import("../core/sink.zig");
const async_run = @import("../core/async_run.zig");

/// Control decision re-exported from `core/sink.zig` for stream folds.
pub const Control = sink_mod.Control;

/// Lazy stream type alias re-exported from `core/stream.zig`.
pub const Stream = stream_mod.Stream;

/// Active pull cursor type alias re-exported from `core/stream.zig`.
pub const StreamReader = stream_mod.StreamReader;

/// Chunk type alias re-exported from `core/stream.zig` (carries `.inline_one: A`).
pub const Chunk = stream_mod.Chunk;

/// Pure integer range iterator producing values in `[start, end)` with zero heap allocation.
pub fn Range(comptime T: type) type {
    comptime {
        if (@typeInfo(T) != .int) {
            @compileError("dsl.streams.Range requires an integer type; got " ++ @typeName(T));
        }
    }
    return struct {
        current: T,
        end: T,
        step: T = 1,

        /// Construct a half-open ascending range `[start, end)` with step `1`.
        pub fn init(start: T, end: T) @This() {
            return .{ .current = start, .end = end, .step = 1 };
        }

        /// Construct a half-open range `[start, end)` with an explicit positive step.
        pub fn initStep(start: T, end: T, step: T) @This() {
            return .{ .current = start, .end = end, .step = step };
        }

        /// Return the next integer in the range, or `null` when exhausted.
        pub fn next(self: *@This()) ?T {
            if (self.step <= 0 or self.current >= self.end) return null;
            const value = self.current;
            self.current = std.math.add(T, value, self.step) catch self.end;
            return value;
        }
    };
}

fn unwrapStreamPtr(comptime T: type, comptime op: []const u8) type {
    comptime {
        const ptr_info = switch (@typeInfo(T)) {
            .pointer => |p| p,
            else => @compileError(op ++ " expects *const Stream(A, E, R); got " ++ @typeName(T)),
        };
        if (ptr_info.size != .one) {
            @compileError(op ++ " expects a single-item pointer *const Stream(A, E, R); got " ++ @typeName(T));
        }
        const S = ptr_info.child;
        if (@typeInfo(S) != .@"struct" or !@hasDecl(S, "Item") or !@hasDecl(S, "Error") or !@hasDecl(S, "Environment")) {
            @compileError(op ++ " expects *const Stream(A, E, R); got " ++ @typeName(T));
        }
        if (S != Stream(S.Item, S.Error, S.Environment)) {
            @compileError(op ++ " expects *const Stream(A, E, R); got " ++ @typeName(T));
        }
        return S;
    }
}

/// Construct a stream from any iterator exposing `next(*Iterator) ?A`.
/// Each pull emits `Chunk(A).inline_one` directly by value with zero per-item allocation.
pub fn from(
    comptime A: type,
    comptime E: type,
    comptime R: type,
    comptime Iterator: type,
    initial: *const Iterator,
) Stream(A, E, R) {
    return Stream(A, E, R).fromIterable(Iterator, initial);
}

/// Construct a zero-copy stream yielding a borrowed slice once as `Chunk(A).borrowed`.
pub fn borrowed(
    comptime A: type,
    comptime E: type,
    comptime R: type,
    items: *const []const A,
) Stream(A, E, R) {
    return Stream(A, E, R).fromSlice(items);
}

/// Construct an empty stream that immediately yields `Chunk(A).end` with zero allocation.
pub fn empty(
    comptime A: type,
    comptime E: type,
    comptime R: type,
) Stream(A, E, R) {
    return Stream(A, E, R).fromPull(struct {
        fn pull(_: *const R, _: *state.State) outcomes.Exit(Chunk(A), E) {
            return .{ .success = .end };
        }
    }.pull);
}

/// Construct a stream over a `Range(T)` descriptor using `Chunk(T).inline_one`.
pub fn range(
    comptime T: type,
    comptime E: type,
    comptime R: type,
    spec: *const Range(T),
) Stream(T, E, R) {
    return Stream(T, E, R).fromIterable(Range(T), spec);
}

fn inferMapReturn(
    comptime A: type,
    comptime E: type,
    comptime R: type,
    comptime B: type,
    comptime f: anytype,
) enum { pure_unary, pure_env, effect_unary, effect_env } {
    const info = effect_mod.fnInfo(f, "dsl.streams.map");
    if (info.param_types.len == 1) {
        const Out = effect_mod.unaryResult(f, A, "dsl.streams.map");
        if (effect_mod.isEffect(Out)) {
            effect_mod.requireEffect(Out, E, R, "dsl.streams.map");
            if (Out.Success != B) @compileError("dsl.streams.map effect success type mismatch");
            return .effect_unary;
        }
        if (Out != B) @compileError("dsl.streams.map callback return type must match " ++ @typeName(B));
        return .pure_unary;
    }
    if (info.param_types.len == 2) {
        const Out = effect_mod.resultType(f, &.{ A, *const R }, "dsl.streams.map");
        if (effect_mod.isEffect(Out)) {
            effect_mod.requireEffect(Out, E, R, "dsl.streams.map");
            if (Out.Success != B) @compileError("dsl.streams.map effect success type mismatch");
            return .effect_env;
        }
        if (Out != B) @compileError("dsl.streams.map callback return type must match " ++ @typeName(B));
        return .pure_env;
    }
    @compileError("dsl.streams.map callback must accept (A) or (A, *const R)");
}

/// Lazily transform every element of `source` via a pure or effectful mapper `f`.
///
/// Emits each transformed item directly in `Chunk(B).inline_one` using an inline
/// cursor over the current upstream chunk — ZERO per-item `alloc(B, 1)` and ZERO
/// per-chunk temporary array allocation.
pub fn map(
    source: anytype,
    comptime B: type,
    comptime f: anytype,
) Stream(
    B,
    unwrapStreamPtr(@TypeOf(source), "dsl.streams.map").Error,
    unwrapStreamPtr(@TypeOf(source), "dsl.streams.map").Environment,
) {
    const Source = comptime unwrapStreamPtr(@TypeOf(source), "dsl.streams.map");
    const A = Source.Item;
    const E = Source.Error;
    const R = Source.Environment;
    const mode = comptime inferMapReturn(A, E, R, B, f);

    const OutStream = Stream(B, E, R);
    const OutChunk = Chunk(B);
    const OutReader = StreamReader(B, E, R);

    const MapState = struct {
        alloc: std.mem.Allocator,
        refs: std.atomic.Value(usize),
        upstream: StreamReader(A, E, R),
        current_chunk: Chunk(A) = .end,
        cursor: usize = 0,

        fn apply(item: A, env: *const R, active: *state.State) outcomes.Exit(B, E) {
            return switch (comptime mode) {
                .pure_unary => .{ .success = f(item) },
                .pure_env => .{ .success = f(item, env) },
                .effect_unary => async_run.executeEffect(effect_mod.Effect(B, E, R), f(item), env, active),
                .effect_env => async_run.executeEffect(effect_mod.Effect(B, E, R), f(item, env), env, active),
            };
        }

        fn pull(raw: ?*anyopaque, env: *const R, active: *state.State) outcomes.Exit(OutChunk, E) {
            const st: *@This() = @ptrCast(@alignCast(raw.?));
            while (true) {
                if (active.cancelled()) return .interrupted;

                const slice = st.current_chunk.slice();
                if (st.cursor < slice.len) {
                    const item = slice[st.cursor];
                    st.cursor += 1;
                    const mapped = apply(item, env, active);
                    return switch (mapped) {
                        .success => |val| .{ .success = .{ .inline_one = val } },
                        else => effect_mod.recastFailureExit(OutChunk, E, mapped),
                    };
                }

                st.current_chunk.deinit();
                st.cursor = 0;

                var up_exit = st.upstream.pullDirect(env, active);
                switch (up_exit) {
                    .success => |*next_chunk| {
                        if (next_chunk.isEnd()) {
                            return .{ .success = .end };
                        }
                        if (next_chunk.* == .inline_one) {
                            defer next_chunk.deinit();
                            const mapped = apply(next_chunk.inline_one, env, active);
                            return switch (mapped) {
                                .success => |val| .{ .success = .{ .inline_one = val } },
                                else => effect_mod.recastFailureExit(OutChunk, E, mapped),
                            };
                        }
                        st.current_chunk = next_chunk.*;
                    },
                    else => return effect_mod.recastFailureExit(OutChunk, E, up_exit),
                }
            }
        }

        fn drop(raw: ?*anyopaque) void {
            const st: *@This() = @ptrCast(@alignCast(raw orelse return));
            if (st.refs.fetchSub(1, .acq_rel) != 1) return;
            st.current_chunk.deinit();
            st.upstream.deinit();
            const alloc = st.alloc;
            alloc.destroy(st);
        }

        fn cloneState(raw: ?*anyopaque) outcomes.CloneError!?*anyopaque {
            const st: *@This() = @ptrCast(@alignCast(raw orelse return null));
            _ = st.refs.fetchAdd(1, .monotonic);
            return raw;
        }

        fn open(ctx_raw: ?*const anyopaque, env: *const R, active: *state.State) outcomes.Exit(OutReader, E) {
            const upstream_stream: *const Source = @ptrCast(@alignCast(ctx_raw.?));
            const alloc = effect_mod.resolveWorkAllocator(R, env, active.services) orelse {
                return .{ .die = outcomes.Defect.out_of_memory("dsl.streams.map requires a work region allocator") };
            };
            const open_exit = upstream_stream.openDirect(env, active);
            switch (open_exit) {
                .success => |up_reader| {
                    const st = alloc.create(@This()) catch {
                        var r = up_reader;
                        r.deinit();
                        return .{ .die = outcomes.Defect.out_of_memory("failed to allocate dsl.streams.map state") };
                    };
                    st.* = .{
                        .alloc = alloc,
                        .refs = .init(1),
                        .upstream = up_reader,
                    };
                    return .{
                        .success = .{
                            .data = @ptrCast(st),
                            .pull_fn = pull,
                            .deinit_fn = drop,
                            .clone_fn = cloneState,
                        },
                    };
                },
                else => return effect_mod.recastFailureExit(OutReader, E, open_exit),
            }
        }
    };

    return OutStream{
        .ctx = @ptrCast(source),
        .open_fn = MapState.open,
    };
}

fn inferFilterMode(
    comptime A: type,
    comptime E: type,
    comptime R: type,
    comptime predicate: anytype,
) struct { pass_ptr: bool, has_env: bool, effectful: bool } {
    const info = effect_mod.fnInfo(predicate, "dsl.streams.filter");
    if (info.param_types.len != 1 and info.param_types.len != 2) {
        @compileError("dsl.streams.filter predicate must accept (Item [, *const R]) or (*const Item [, *const R])");
    }
    const pass_ptr = info.param_types[0] != null and info.param_types[0].? == *const A;
    const Input = if (pass_ptr) *const A else A;
    const has_env = info.param_types.len == 2;
    const Out = if (has_env)
        effect_mod.resultType(predicate, &.{ Input, *const R }, "dsl.streams.filter")
    else
        effect_mod.unaryResult(predicate, Input, "dsl.streams.filter");
    if (effect_mod.isEffect(Out)) {
        effect_mod.requireEffect(Out, E, R, "dsl.streams.filter");
        if (Out.Success != bool) @compileError("dsl.streams.filter effect predicate must succeed with bool");
        return .{ .pass_ptr = pass_ptr, .has_env = has_env, .effectful = true };
    }
    if (Out != bool) @compileError("dsl.streams.filter predicate must return bool or Effect(bool, E, R)");
    return .{ .pass_ptr = pass_ptr, .has_env = has_env, .effectful = false };
}

/// Lazily retain only elements of `source` for which `predicate` returns `true`.
///
/// Runs iteratively over an inline chunk cursor emitting `Chunk(A).inline_one`
/// with zero per-item allocation and zero recursion stack growth.
pub fn filter(
    source: anytype,
    comptime predicate: anytype,
) unwrapStreamPtr(@TypeOf(source), "dsl.streams.filter") {
    const Source = comptime unwrapStreamPtr(@TypeOf(source), "dsl.streams.filter");
    const A = Source.Item;
    const E = Source.Error;
    const R = Source.Environment;
    const mode = comptime inferFilterMode(A, E, R, predicate);

    const OutChunk = Chunk(A);
    const OutReader = StreamReader(A, E, R);

    const FilterState = struct {
        alloc: std.mem.Allocator,
        refs: std.atomic.Value(usize),
        upstream: StreamReader(A, E, R),
        current_chunk: Chunk(A) = .end,
        cursor: usize = 0,

        fn testItem(item_ptr: *const A, env: *const R, active: *state.State) outcomes.Exit(bool, E) {
            const raw = if (comptime mode.has_env)
                (if (comptime mode.pass_ptr) predicate(item_ptr, env) else predicate(item_ptr.*, env))
            else
                (if (comptime mode.pass_ptr) predicate(item_ptr) else predicate(item_ptr.*));

            if (comptime mode.effectful) {
                return async_run.executeEffect(effect_mod.Effect(bool, E, R), raw, env, active);
            }
            return .{ .success = raw };
        }

        fn pull(raw: ?*anyopaque, env: *const R, active: *state.State) outcomes.Exit(OutChunk, E) {
            const st: *@This() = @ptrCast(@alignCast(raw.?));
            while (true) {
                if (active.cancelled()) return .interrupted;

                const slice = st.current_chunk.slice();
                while (st.cursor < slice.len) {
                    if (active.cancelled()) return .interrupted;
                    const item_ptr = &slice[st.cursor];
                    st.cursor += 1;
                    const keep_exit = testItem(item_ptr, env, active);
                    switch (keep_exit) {
                        .success => |keep| {
                            if (keep) {
                                const cloned = outcomes.clonePayload(item_ptr.*) catch {
                                    return .{ .die = outcomes.Defect.out_of_memory("dsl.streams.filter failed to clone element") };
                                };
                                return .{ .success = .{ .inline_one = cloned } };
                            }
                        },
                        else => return effect_mod.recastFailureExit(OutChunk, E, keep_exit),
                    }
                }

                st.current_chunk.deinit();
                st.cursor = 0;

                var up_exit = st.upstream.pullDirect(env, active);
                switch (up_exit) {
                    .success => |*next_chunk| {
                        if (next_chunk.isEnd()) {
                            return .{ .success = .end };
                        }
                        if (next_chunk.* == .inline_one) {
                            const keep_exit = testItem(&next_chunk.inline_one, env, active);
                            switch (keep_exit) {
                                .success => |keep| {
                                    if (keep) {
                                        return .{ .success = next_chunk.* };
                                    }
                                    next_chunk.deinit();
                                },
                                else => {
                                    next_chunk.deinit();
                                    return effect_mod.recastFailureExit(OutChunk, E, keep_exit);
                                },
                            }
                        } else {
                            st.current_chunk = next_chunk.*;
                        }
                    },
                    else => return effect_mod.recastFailureExit(OutChunk, E, up_exit),
                }
            }
        }

        fn drop(raw: ?*anyopaque) void {
            const st: *@This() = @ptrCast(@alignCast(raw orelse return));
            if (st.refs.fetchSub(1, .acq_rel) != 1) return;
            st.current_chunk.deinit();
            st.upstream.deinit();
            const alloc = st.alloc;
            alloc.destroy(st);
        }

        fn cloneState(raw: ?*anyopaque) outcomes.CloneError!?*anyopaque {
            const st: *@This() = @ptrCast(@alignCast(raw orelse return null));
            _ = st.refs.fetchAdd(1, .monotonic);
            return raw;
        }

        fn open(ctx_raw: ?*const anyopaque, env: *const R, active: *state.State) outcomes.Exit(OutReader, E) {
            const upstream_stream: *const Source = @ptrCast(@alignCast(ctx_raw.?));
            const alloc = effect_mod.resolveWorkAllocator(R, env, active.services) orelse {
                return .{ .die = outcomes.Defect.out_of_memory("dsl.streams.filter requires a work region allocator") };
            };
            const open_exit = upstream_stream.openDirect(env, active);
            switch (open_exit) {
                .success => |up_reader| {
                    const st = alloc.create(@This()) catch {
                        var r = up_reader;
                        r.deinit();
                        return .{ .die = outcomes.Defect.out_of_memory("failed to allocate dsl.streams.filter state") };
                    };
                    st.* = .{
                        .alloc = alloc,
                        .refs = .init(1),
                        .upstream = up_reader,
                    };
                    return .{
                        .success = .{
                            .data = @ptrCast(st),
                            .pull_fn = pull,
                            .deinit_fn = drop,
                            .clone_fn = cloneState,
                        },
                    };
                },
                else => return effect_mod.recastFailureExit(OutReader, E, open_exit),
            }
        }
    };

    return Source{
        .ctx = @ptrCast(source),
        .open_fn = FilterState.open,
    };
}

/// Runtime descriptor pairing an upstream stream pointer with a dynamic `take` limit.
pub fn TakeSpec(comptime A: type, comptime E: type, comptime R: type) type {
    return struct {
        source: *const Stream(A, E, R),
        limit: usize,
    };
}

fn makeTakeStream(
    comptime Source: type,
    comptime comptime_limit: ?usize,
    ctx: ?*const anyopaque,
) Source {
    const A = Source.Item;
    const E = Source.Error;
    const R = Source.Environment;
    const OutChunk = Chunk(A);
    const OutReader = StreamReader(A, E, R);

    const TakeState = struct {
        alloc: std.mem.Allocator,
        refs: std.atomic.Value(usize),
        upstream: StreamReader(A, E, R),
        remaining: usize,
        current_chunk: Chunk(A) = .end,
        cursor: usize = 0,

        fn emptyPull(_: ?*anyopaque, _: *const R, _: *state.State) outcomes.Exit(OutChunk, E) {
            return .{ .success = .end };
        }

        fn pull(raw: ?*anyopaque, env: *const R, active: *state.State) outcomes.Exit(OutChunk, E) {
            const st: *@This() = @ptrCast(@alignCast(raw.?));
            while (true) {
                if (st.remaining == 0) {
                    st.current_chunk.deinit();
                    st.cursor = 0;
                    return .{ .success = .end };
                }
                if (active.cancelled()) return .interrupted;

                const slice = st.current_chunk.slice();
                if (st.cursor < slice.len) {
                    const item = slice[st.cursor];
                    st.cursor += 1;
                    st.remaining -= 1;
                    const cloned = outcomes.clonePayload(item) catch {
                        return .{ .die = outcomes.Defect.out_of_memory("dsl.streams.take failed to clone element") };
                    };
                    return .{ .success = .{ .inline_one = cloned } };
                }

                st.current_chunk.deinit();
                st.cursor = 0;

                var up_exit = st.upstream.pullDirect(env, active);
                switch (up_exit) {
                    .success => |*next_chunk| {
                        if (next_chunk.isEnd()) {
                            st.remaining = 0;
                            return .{ .success = .end };
                        }
                        if (next_chunk.* == .inline_one) {
                            st.remaining -= 1;
                            return .{ .success = next_chunk.* };
                        }
                        st.current_chunk = next_chunk.*;
                    },
                    else => return effect_mod.recastFailureExit(OutChunk, E, up_exit),
                }
            }
        }

        fn drop(raw: ?*anyopaque) void {
            const st: *@This() = @ptrCast(@alignCast(raw orelse return));
            if (st.refs.fetchSub(1, .acq_rel) != 1) return;
            st.current_chunk.deinit();
            st.upstream.deinit();
            const alloc = st.alloc;
            alloc.destroy(st);
        }

        fn cloneState(raw: ?*anyopaque) outcomes.CloneError!?*anyopaque {
            const st: *@This() = @ptrCast(@alignCast(raw orelse return null));
            _ = st.refs.fetchAdd(1, .monotonic);
            return raw;
        }

        fn open(ctx_raw: ?*const anyopaque, env: *const R, active: *state.State) outcomes.Exit(OutReader, E) {
            const upstream_stream: *const Source = if (comptime comptime_limit != null)
                @ptrCast(@alignCast(ctx_raw.?))
            else
                @as(*const TakeSpec(A, E, R), @ptrCast(@alignCast(ctx_raw.?))).source;
            const limit: usize = if (comptime comptime_limit) |lim|
                lim
            else
                @as(*const TakeSpec(A, E, R), @ptrCast(@alignCast(ctx_raw.?))).limit;

            if (limit == 0) {
                return .{
                    .success = .{
                        .data = null,
                        .pull_fn = emptyPull,
                        .deinit_fn = null,
                        .clone_fn = null,
                    },
                };
            }

            const alloc = effect_mod.resolveWorkAllocator(R, env, active.services) orelse {
                return .{ .die = outcomes.Defect.out_of_memory("dsl.streams.take requires a work region allocator") };
            };
            const open_exit = upstream_stream.openDirect(env, active);
            switch (open_exit) {
                .success => |up_reader| {
                    const st = alloc.create(@This()) catch {
                        var r = up_reader;
                        r.deinit();
                        return .{ .die = outcomes.Defect.out_of_memory("failed to allocate dsl.streams.take state") };
                    };
                    st.* = .{
                        .alloc = alloc,
                        .refs = .init(1),
                        .upstream = up_reader,
                        .remaining = limit,
                    };
                    return .{
                        .success = .{
                            .data = @ptrCast(st),
                            .pull_fn = pull,
                            .deinit_fn = drop,
                            .clone_fn = cloneState,
                        },
                    };
                },
                else => return effect_mod.recastFailureExit(OutReader, E, open_exit),
            }
        }
    };

    return Source{
        .ctx = ctx,
        .open_fn = TakeState.open,
    };
}

/// Emit at most `limit` elements from `source` using `Chunk(A).inline_one`.
/// When `limit == 0`, opening the stream performs zero allocations and never pulls upstream.
pub fn take(
    source: anytype,
    comptime limit: usize,
) unwrapStreamPtr(@TypeOf(source), "dsl.streams.take") {
    const Source = comptime unwrapStreamPtr(@TypeOf(source), "dsl.streams.take");
    return makeTakeStream(Source, limit, @ptrCast(source));
}

/// Emit at most `spec.limit` elements from `spec.source` for a runtime-determined cap.
pub fn takeDynamic(
    comptime A: type,
    comptime E: type,
    comptime R: type,
    spec: *const TakeSpec(A, E, R),
) Stream(A, E, R) {
    return makeTakeStream(Stream(A, E, R), null, @ptrCast(spec));
}

/// Execute a comptime-inferred stateful pull fold over `source` using `core/sink.zig`.
///
/// `spec` matches `core/sink.zig`: `.{ .initialize = ..., .step = ..., .finish = ... [, .cleanup = ...] }`.
pub fn fold(
    source: anytype,
    comptime spec: anytype,
) @TypeOf(sink_mod.fold(spec).run(source)) {
    _ = comptime unwrapStreamPtr(@TypeOf(source), "dsl.streams.fold");
    return sink_mod.fold(spec).run(source);
}

/// Collect up to `limit` items from `source` into an `OwnedSlice(A)` allocated
/// strictly from sealed `R.memory`'s work region.
pub fn collect(
    source: anytype,
    limit: usize,
) effect_mod.Effect(
    outcomes.OwnedSlice(unwrapStreamPtr(@TypeOf(source), "dsl.streams.collect").Item),
    unwrapStreamPtr(@TypeOf(source), "dsl.streams.collect").Error,
    unwrapStreamPtr(@TypeOf(source), "dsl.streams.collect").Environment,
) {
    _ = comptime unwrapStreamPtr(@TypeOf(source), "dsl.streams.collect");
    return source.runCollect(limit);
}
