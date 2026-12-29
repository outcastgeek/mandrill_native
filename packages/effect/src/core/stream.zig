//! Lazy, bounded, effectful streams (`Chunk`, `StreamReader`, `Stream`).
//!
//! `Chunk(A)` includes an inline single-item `.inline_one: A` variant so
//! iterator-backed streams (`Stream.fromIterable`) yield items with ZERO
//! `alloc(A, 1)` heap allocations per item. All multi-item buffers and reader
//! control blocks allocate strictly from sealed `R.memory`'s work region.

const std = @import("std");
const state = @import("../runtime/state.zig");
const outcomes = @import("outcome.zig");
const effect_mod = @import("effect.zig");
const async_run = @import("async_run.zig");

/// Single unit yielded by pulling a `StreamReader(A, E, R)`.
///
/// The `.inline_one` variant stores a single `A` directly by value so
/// per-item iterators never allocate a 1-element heap slice.
pub fn Chunk(comptime A: type) type {
    return union(enum) {
        const Self = @This();

        pub const Item = A;
        pub const effect_output_owner_witness = true;
        pub const effect_owned_payload = true;

        borrowed: []const A,
        owned: outcomes.OwnedSlice(A),
        inline_one: A,
        end,

        /// Borrow the elements of this chunk as a contiguous slice.
        /// For `.inline_one`, returns a 1-element slice referencing `self.inline_one`
        /// with zero heap allocation.
        pub fn slice(self: *const Self) []const A {
            return switch (self.*) {
                .borrowed => |s| s,
                .owned => |*o| o.asSlice(),
                .inline_one => |*item| @as(*const [1]A, item)[0..1],
                .end => &.{},
            };
        }

        /// Report whether this chunk marks the end of the stream.
        pub fn isEnd(self: Self) bool {
            return self == .end;
        }

        /// Return the number of items in this chunk (`0` for `.end`).
        pub fn len(self: *const Self) usize {
            return self.slice().len;
        }

        /// Release any owned storage or payload held by this chunk. Idempotent.
        pub fn deinit(self: *Self) void {
            switch (self.*) {
                .borrowed => {
                    self.* = .end;
                },
                .owned => |*o| {
                    o.deinit();
                    self.* = .end;
                },
                .inline_one => |*item| {
                    outcomes.discardPayload(item);
                    self.* = .end;
                },
                .end => {},
            }
        }

        /// Deep-clone this chunk, preserving ownership semantics.
        pub fn clone(self: Self) outcomes.CloneError!Self {
            return switch (self) {
                .borrowed => |s| .{ .borrowed = s },
                .owned => |o| .{ .owned = try o.clone() },
                .inline_one => |item| .{ .inline_one = try outcomes.clonePayload(item) },
                .end => .end,
            };
        }
    };
}

/// Active pull cursor opened from a `Stream(A, E, R)`.
///
/// Call `pull()` (or `pullDirect`) repeatedly until `Chunk(A).end` is observed,
/// then call `deinit()` to release any underlying reader state.
pub fn StreamReader(comptime A: type, comptime E: type, comptime R: type) type {
    return struct {
        const Self = @This();

        pub const Item = A;
        pub const Error = E;
        pub const Environment = R;
        pub const ChunkType = Chunk(A);
        pub const effect_output_owner_witness = true;
        pub const effect_owned_payload = true;

        pub const PullFn = *const fn (?*anyopaque, *const R, *state.State) outcomes.Exit(ChunkType, E);
        pub const DeinitFn = *const fn (?*anyopaque) void;
        pub const CloseFn = *const fn (?*anyopaque, *outcomes.CleanupStorage(E)) void;
        pub const CloneFn = *const fn (?*anyopaque) outcomes.CloneError!?*anyopaque;

        data: ?*anyopaque = null,
        pull_fn: PullFn,
        deinit_fn: ?DeinitFn = null,
        close_fn: ?CloseFn = null,
        clone_fn: ?CloneFn = null,

        /// Pull the next `Chunk(A)` directly against `env` and active `state.State`.
        pub fn pullDirect(self: *const Self, env: *const R, active: *state.State) outcomes.Exit(ChunkType, E) {
            if (active.cancelled()) return .interrupted;
            return self.pull_fn(self.data, env, active);
        }

        /// Return a lazy `Effect(Chunk(A), E, R)` that pulls the next chunk from this reader.
        pub fn pull(self: *const Self) effect_mod.Effect(ChunkType, E, R) {
            return .{
                .value = .{ .borrowed = @ptrCast(self) },
                .ready = struct {
                    fn ready(
                        env: *const R,
                        stored: effect_mod.Effect(ChunkType, E, R).Value,
                        active: *state.State,
                    ) outcomes.Exit(ChunkType, E) {
                        const reader: *const Self = @ptrCast(@alignCast(stored.borrowed));
                        return reader.pullDirect(env, active);
                    }
                }.ready,
            };
        }

        /// Release any underlying state owned by this reader, recording any
        /// finalizer failure into `cleanup`. Idempotent.
        pub fn close(self: *Self, cleanup: *outcomes.CleanupStorage(E)) void {
            if (self.close_fn) |close_impl| {
                const ptr = self.data;
                self.data = null;
                self.deinit_fn = null;
                self.close_fn = null;
                self.clone_fn = null;
                close_impl(ptr, cleanup);
                return;
            }
            self.deinit();
        }

        /// Release any underlying state owned by this reader. Idempotent.
        pub fn deinit(self: *Self) void {
            if (self.deinit_fn) |drop| {
                const ptr = self.data;
                self.data = null;
                self.deinit_fn = null;
                self.close_fn = null;
                self.clone_fn = null;
                drop(ptr);
            } else {
                self.data = null;
            }
        }

        /// Clone this reader handle when supported by its backing state.
        pub fn clone(self: Self) outcomes.CloneError!Self {
            if (self.clone_fn) |clone_state| {
                const cloned_data = try clone_state(self.data);
                return .{
                    .data = cloned_data,
                    .pull_fn = self.pull_fn,
                    .deinit_fn = self.deinit_fn,
                    .close_fn = self.close_fn,
                    .clone_fn = self.clone_fn,
                };
            }
            if (self.data == null) {
                return self;
            }
            return error.UnsupportedRunContract;
        }
    };
}

/// Lazy, typed, effectful stream yielding chunks of `A`, failing with `E`,
/// and requiring caller environment `R`.
pub fn Stream(comptime A: type, comptime E: type, comptime R: type) type {
    return struct {
        const Self = @This();

        pub const Item = A;
        pub const Error = E;
        pub const Environment = R;
        pub const ChunkType = Chunk(A);
        pub const Reader = StreamReader(A, E, R);

        pub const OpenFn = *const fn (?*const anyopaque, *const R, *state.State) outcomes.Exit(Reader, E);

        ctx: ?*const anyopaque = null,
        open_fn: OpenFn,

        /// Construct a stateless `Stream` backed directly by a pull function.
        pub fn fromPull(
            comptime pull_fn: fn (*const R, *state.State) outcomes.Exit(ChunkType, E),
        ) Self {
            const Adapter = struct {
                fn pull(_: ?*anyopaque, env: *const R, active: *state.State) outcomes.Exit(ChunkType, E) {
                    return pull_fn(env, active);
                }

                fn open(_: ?*const anyopaque, _: *const R, _: *state.State) outcomes.Exit(Reader, E) {
                    return .{
                        .success = .{
                            .data = null,
                            .pull_fn = pull,
                            .deinit_fn = null,
                            .clone_fn = null,
                        },
                    };
                }
            };
            return .{
                .ctx = null,
                .open_fn = Adapter.open,
            };
        }

        /// Construct a managed `Stream` acquiring a handle via `acquire`,
        /// pulling `Chunk(A)` values via `pull_fn(handle)`, and releasing the
        /// handle uninterruptibly via `release_fn(handle)` when the reader closes.
        pub fn fromManagedPull(
            comptime acquire: anytype,
            comptime pull_fn: anytype,
            comptime release_fn: anytype,
        ) Self {
            const Acquire = @TypeOf(acquire);
            const Handle = Acquire.Success;
            const ManagedState = struct {
                alloc: std.mem.Allocator,
                refs: std.atomic.Value(usize),
                handle: Handle,
                env: *const R,
                services: state.Services,

                fn pull(raw: ?*anyopaque, env: *const R, active: *state.State) outcomes.Exit(ChunkType, E) {
                    const st: *@This() = @ptrCast(@alignCast(raw.?));
                    var pull_eff = pull_fn(st.handle);
                    defer pull_eff.deinit();
                    return pull_eff.runWithState(env, active);
                }

                fn closeState(raw: ?*anyopaque, cleanup: *outcomes.CleanupStorage(E)) void {
                    const st: *@This() = @ptrCast(@alignCast(raw orelse return));
                    if (st.refs.fetchSub(1, .acq_rel) != 1) return;
                    var rel_state: state.State = .{
                        .services = st.services,
                        .protection = 1,
                    };
                    var rel_eff = release_fn(st.handle);
                    defer rel_eff.deinit();
                    var rel_exit = rel_eff.runWithState(st.env, &rel_state);
                    cleanup.appendExit(void, &rel_exit);
                    const alloc = st.alloc;
                    alloc.destroy(st);
                }

                fn drop(raw: ?*anyopaque) void {
                    var unused = outcomes.CleanupStorage(E).init(null);
                    closeState(raw, &unused);
                    unused.deinit();
                }

                fn cloneState(raw: ?*anyopaque) outcomes.CloneError!?*anyopaque {
                    const st: *@This() = @ptrCast(@alignCast(raw orelse return null));
                    _ = st.refs.fetchAdd(1, .monotonic);
                    return raw;
                }

                fn open(_: ?*const anyopaque, env: *const R, active: *state.State) outcomes.Exit(Reader, E) {
                    const alloc = effect_mod.resolveWorkAllocator(R, env, active.services) orelse {
                        return .{ .die = outcomes.Defect.out_of_memory("Stream.fromManagedPull requires a work region allocator") };
                    };
                    const acq_exit = acquire.runWithState(env, active);
                    if (acq_exit != .success) {
                        return effect_mod.recastFailureExit(Reader, E, acq_exit);
                    }
                    const st = alloc.create(@This()) catch {
                        var rel_state: state.State = .{
                            .services = active.services,
                            .protection = 1,
                        };
                        var rel_eff = release_fn(acq_exit.success);
                        defer rel_eff.deinit();
                        var rel_exit = rel_eff.runWithState(env, &rel_state);
                        rel_exit.deinit();
                        return .{ .die = outcomes.Defect.out_of_memory("Stream.fromManagedPull state allocation failed") };
                    };
                    st.* = .{
                        .alloc = alloc,
                        .refs = .init(1),
                        .handle = acq_exit.success,
                        .env = env,
                        .services = active.services,
                    };
                    return .{
                        .success = .{
                            .data = @ptrCast(st),
                            .pull_fn = pull,
                            .deinit_fn = drop,
                            .close_fn = closeState,
                            .clone_fn = cloneState,
                        },
                    };
                }
            };
            return .{
                .ctx = null,
                .open_fn = ManagedState.open,
            };
        }

        /// Construct a `Stream` from a borrowed slice, yielding it once as `.borrowed`
        /// with zero heap allocation.
        pub fn fromSlice(items: *const []const A) Self {
            const SliceState = struct {
                alloc: std.mem.Allocator,
                refs: std.atomic.Value(usize),
                slice: []const A,
                emitted: bool,

                fn pull(raw: ?*anyopaque, _: *const R, _: *state.State) outcomes.Exit(ChunkType, E) {
                    const st: *@This() = @ptrCast(@alignCast(raw.?));
                    if (st.emitted or st.slice.len == 0) {
                        st.emitted = true;
                        return .{ .success = .end };
                    }
                    st.emitted = true;
                    return .{ .success = .{ .borrowed = st.slice } };
                }

                fn drop(raw: ?*anyopaque) void {
                    const st: *@This() = @ptrCast(@alignCast(raw orelse return));
                    if (st.refs.fetchSub(1, .acq_rel) != 1) return;
                    const alloc = st.alloc;
                    alloc.destroy(st);
                }

                fn cloneState(raw: ?*anyopaque) outcomes.CloneError!?*anyopaque {
                    const st: *@This() = @ptrCast(@alignCast(raw orelse return null));
                    _ = st.refs.fetchAdd(1, .monotonic);
                    return raw;
                }

                fn open(ctx_raw: ?*const anyopaque, env: *const R, active: *state.State) outcomes.Exit(Reader, E) {
                    const slice_ptr: *const []const A = @ptrCast(@alignCast(ctx_raw.?));
                    const alloc = effect_mod.resolveWorkAllocator(R, env, active.services) orelse {
                        return .{ .die = outcomes.Defect.out_of_memory("Stream.fromSlice requires a work region allocator") };
                    };
                    const st = alloc.create(@This()) catch {
                        return .{ .die = outcomes.Defect.out_of_memory("failed to allocate SliceState") };
                    };
                    st.* = .{
                        .alloc = alloc,
                        .refs = .init(1),
                        .slice = slice_ptr.*,
                        .emitted = false,
                    };
                    return .{
                        .success = .{
                            .data = @ptrCast(st),
                            .pull_fn = pull,
                            .deinit_fn = drop,
                            .clone_fn = cloneState,
                        },
                    };
                }
            };
            return .{
                .ctx = @ptrCast(items),
                .open_fn = SliceState.open,
            };
        }

        /// Construct a `Stream` from any Zig iterator type exposing `next(*Iterator) ?A`.
        ///
        /// Each `pull()` yields `Chunk(A).{ .inline_one = item }` directly by value,
        /// performing ZERO `alloc(A, 1)` heap allocations per item.
        pub fn fromIterable(comptime Iterator: type, initial: *const Iterator) Self {
            comptime {
                if (!@hasDecl(Iterator, "next")) {
                    @compileError("Stream.fromIterable requires Iterator type " ++ @typeName(Iterator) ++ " to define `next`");
                }
            }

            const IterState = struct {
                alloc: std.mem.Allocator,
                refs: std.atomic.Value(usize),
                iter: Iterator,

                fn pull(raw: ?*anyopaque, _: *const R, active: *state.State) outcomes.Exit(ChunkType, E) {
                    if (active.cancelled()) return .interrupted;
                    const st: *@This() = @ptrCast(@alignCast(raw.?));
                    if (st.iter.next()) |item| {
                        // Zero-allocation inline single-item chunk.
                        return .{ .success = .{ .inline_one = item } };
                    }
                    return .{ .success = .end };
                }

                fn drop(raw: ?*anyopaque) void {
                    const st: *@This() = @ptrCast(@alignCast(raw orelse return));
                    if (st.refs.fetchSub(1, .acq_rel) != 1) return;
                    const alloc = st.alloc;
                    alloc.destroy(st);
                }

                fn cloneState(raw: ?*anyopaque) outcomes.CloneError!?*anyopaque {
                    const st: *@This() = @ptrCast(@alignCast(raw orelse return null));
                    _ = st.refs.fetchAdd(1, .monotonic);
                    return raw;
                }

                fn open(ctx_raw: ?*const anyopaque, env: *const R, active: *state.State) outcomes.Exit(Reader, E) {
                    const seed: *const Iterator = @ptrCast(@alignCast(ctx_raw.?));
                    const alloc = effect_mod.resolveWorkAllocator(R, env, active.services) orelse {
                        return .{ .die = outcomes.Defect.out_of_memory("Stream.fromIterable requires a work region allocator") };
                    };
                    const st = alloc.create(@This()) catch {
                        return .{ .die = outcomes.Defect.out_of_memory("failed to allocate Stream iterable state") };
                    };
                    st.* = .{
                        .alloc = alloc,
                        .refs = .init(1),
                        .iter = seed.*,
                    };
                    return .{
                        .success = .{
                            .data = @ptrCast(st),
                            .pull_fn = pull,
                            .deinit_fn = drop,
                            .clone_fn = cloneState,
                        },
                    };
                }
            };

            return .{
                .ctx = @ptrCast(initial),
                .open_fn = IterState.open,
            };
        }

        /// Open a `StreamReader` directly against `env` and active `state.State`.
        pub fn openDirect(self: *const Self, env: *const R, active: *state.State) outcomes.Exit(Reader, E) {
            if (active.cancelled()) return .interrupted;
            return self.open_fn(self.ctx, env, active);
        }

        /// Return a lazy `Effect(StreamReader(A, E, R), E, R)` that opens this stream.
        pub fn open(self: *const Self) effect_mod.Effect(Reader, E, R) {
            return .{
                .value = .{ .borrowed = @ptrCast(self) },
                .ready = struct {
                    fn ready(
                        env: *const R,
                        stored: effect_mod.Effect(Reader, E, R).Value,
                        active: *state.State,
                    ) outcomes.Exit(Reader, E) {
                        const stream_ptr: *const Self = @ptrCast(@alignCast(stored.borrowed));
                        return stream_ptr.openDirect(env, active);
                    }
                }.ready,
            };
        }

        /// Transform each element of this stream via an effectful function `f(A, *const R) -> Effect(B, E, R)`.
        ///
        /// Preserves zero-allocation `.inline_one` chunks for single-item upstream chunks.
        pub fn mapEffect(
            self: *const Self,
            comptime B: type,
            comptime f: fn (A, *const R) effect_mod.Effect(B, E, R),
        ) Stream(B, E, R) {
            const OutStream = Stream(B, E, R);
            const OutChunk = Chunk(B);
            const OutReader = StreamReader(B, E, R);

            const MapState = struct {
                alloc: std.mem.Allocator,
                refs: std.atomic.Value(usize),
                upstream: Reader,

                fn pull(raw: ?*anyopaque, env: *const R, active: *state.State) outcomes.Exit(OutChunk, E) {
                    const st: *@This() = @ptrCast(@alignCast(raw.?));
                    var up_exit = st.upstream.pullDirect(env, active);
                    switch (up_exit) {
                        .success => |*chunk| {
                            defer chunk.deinit();
                            if (chunk.isEnd()) return .{ .success = .end };

                            const elems = chunk.slice();
                            if (elems.len == 0) {
                                return .{ .success = .{ .borrowed = &.{} } };
                            }
                            if (elems.len == 1) {
                                const prog = f(elems[0], env);
                                const mapped = async_run.executeEffect(effect_mod.Effect(B, E, R), prog, env, active);
                                return switch (mapped) {
                                    .success => |val| .{ .success = .{ .inline_one = val } },
                                    else => effect_mod.recastFailureExit(OutChunk, E, mapped),
                                };
                            }

                            const buf = st.alloc.alloc(B, elems.len) catch {
                                return .{ .die = outcomes.Defect.out_of_memory("Stream.mapEffect failed to allocate mapped chunk") };
                            };
                            var written: usize = 0;
                            errdefer {
                                var j: usize = 0;
                                while (j < written) : (j += 1) {
                                    outcomes.discardPayload(&buf[j]);
                                }
                                st.alloc.free(buf);
                            }

                            for (elems, 0..) |item, i| {
                                if (active.cancelled()) {
                                    var j: usize = 0;
                                    while (j < written) : (j += 1) {
                                        outcomes.discardPayload(&buf[j]);
                                    }
                                    st.alloc.free(buf);
                                    return .interrupted;
                                }
                                const prog = f(item, env);
                                const mapped = async_run.executeEffect(effect_mod.Effect(B, E, R), prog, env, active);
                                switch (mapped) {
                                    .success => |val| {
                                        buf[i] = val;
                                        written = i + 1;
                                    },
                                    else => {
                                        var j: usize = 0;
                                        while (j < written) : (j += 1) {
                                            outcomes.discardPayload(&buf[j]);
                                        }
                                        st.alloc.free(buf);
                                        return effect_mod.recastFailureExit(OutChunk, E, mapped);
                                    },
                                }
                            }
                            return .{ .success = .{ .owned = outcomes.OwnedSlice(B).init(st.alloc, buf) } };
                        },
                        else => return effect_mod.recastFailureExit(OutChunk, E, up_exit),
                    }
                }

                fn closeState(raw: ?*anyopaque, cleanup: *outcomes.CleanupStorage(E)) void {
                    const st: *@This() = @ptrCast(@alignCast(raw orelse return));
                    if (st.refs.fetchSub(1, .acq_rel) != 1) return;
                    st.upstream.close(cleanup);
                    const alloc = st.alloc;
                    alloc.destroy(st);
                }

                fn drop(raw: ?*anyopaque) void {
                    const st: *@This() = @ptrCast(@alignCast(raw orelse return));
                    if (st.refs.fetchSub(1, .acq_rel) != 1) return;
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
                    const upstream_stream: *const Self = @ptrCast(@alignCast(ctx_raw.?));
                    const alloc = effect_mod.resolveWorkAllocator(R, env, active.services) orelse {
                        return .{ .die = outcomes.Defect.out_of_memory("Stream.mapEffect requires a work region allocator") };
                    };
                    const open_exit = upstream_stream.openDirect(env, active);
                    switch (open_exit) {
                        .success => |up_reader| {
                            const st = alloc.create(@This()) catch {
                                var r = up_reader;
                                r.deinit();
                                return .{ .die = outcomes.Defect.out_of_memory("failed to allocate Stream.mapEffect state") };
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
                                    .close_fn = closeState,
                                    .clone_fn = cloneState,
                                },
                            };
                        },
                        else => return effect_mod.recastFailureExit(OutReader, E, open_exit),
                    }
                }
            };

            return OutStream{
                .ctx = @ptrCast(self),
                .open_fn = MapState.open,
            };
        }

        /// Map the error channel of this stream from `E` to `E2` using `mapper`.
        pub fn mapError(
            self: *const Self,
            comptime E2: type,
            comptime mapper: fn (E) E2,
        ) Stream(A, E2, R) {
            const OutStream = Stream(A, E2, R);
            const OutReader = StreamReader(A, E2, R);

            const ErrState = struct {
                alloc: std.mem.Allocator,
                refs: std.atomic.Value(usize),
                upstream: Reader,

                fn pull(raw: ?*anyopaque, env: *const R, active: *state.State) outcomes.Exit(ChunkType, E2) {
                    const st: *@This() = @ptrCast(@alignCast(raw.?));
                    const up_exit = st.upstream.pullDirect(env, active);
                    return outcomes.mapError(ChunkType, E, E2, up_exit, mapper);
                }

                fn drop(raw: ?*anyopaque) void {
                    const st: *@This() = @ptrCast(@alignCast(raw orelse return));
                    if (st.refs.fetchSub(1, .acq_rel) != 1) return;
                    st.upstream.deinit();
                    const alloc = st.alloc;
                    alloc.destroy(st);
                }

                fn cloneState(raw: ?*anyopaque) outcomes.CloneError!?*anyopaque {
                    const st: *@This() = @ptrCast(@alignCast(raw orelse return null));
                    _ = st.refs.fetchAdd(1, .monotonic);
                    return raw;
                }

                fn open(ctx_raw: ?*const anyopaque, env: *const R, active: *state.State) outcomes.Exit(OutReader, E2) {
                    const upstream_stream: *const Self = @ptrCast(@alignCast(ctx_raw.?));
                    const alloc = effect_mod.resolveWorkAllocator(R, env, active.services) orelse {
                        return .{ .die = outcomes.Defect.out_of_memory("Stream.mapError requires a work region allocator") };
                    };
                    const open_exit = upstream_stream.openDirect(env, active);
                    const mapped_open = outcomes.mapError(Reader, E, E2, open_exit, mapper);
                    switch (mapped_open) {
                        .success => |up_reader| {
                            const st = alloc.create(@This()) catch {
                                var r = up_reader;
                                r.deinit();
                                return .{ .die = outcomes.Defect.out_of_memory("failed to allocate Stream.mapError state") };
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
                        else => return effect_mod.recastFailureExit(OutReader, E2, mapped_open),
                    }
                }
            };

            return OutStream{
                .ctx = @ptrCast(self),
                .open_fn = ErrState.open,
            };
        }

        /// Collect up to `limit` elements from this stream into a regionally
        /// allocated `OwnedSlice(A)`.
        ///
        /// Fails with `Defect.out_of_memory` if the stream yields more than `limit`
        /// elements, always closing the opened `StreamReader` before returning.
        pub fn runCollect(self: *const Self, limit: usize) effect_mod.Effect(outcomes.OwnedSlice(A), E, R) {
            const Out = outcomes.OwnedSlice(A);
            return .{
                .value = .{
                    .sequence = .{
                        .items = @ptrCast(self),
                        .len = limit,
                        .concurrency = null,
                    },
                },
                .ready = struct {
                    fn ready(
                        env: *const R,
                        stored: effect_mod.Effect(Out, E, R).Value,
                        active: *state.State,
                    ) outcomes.Exit(Out, E) {
                        const stream_ptr: *const Self = @ptrCast(@alignCast(stored.sequence.items));
                        const max_items = stored.sequence.len;

                        const alloc = effect_mod.resolveWorkAllocator(R, env, active.services) orelse {
                            return .{ .die = outcomes.Defect.out_of_memory("Stream.runCollect requires a work region allocator") };
                        };

                        const open_exit = stream_ptr.openDirect(env, active);
                        var reader = switch (open_exit) {
                            .success => |r| r,
                            else => return effect_mod.recastFailureExit(Out, E, open_exit),
                        };

                        var cleanup = outcomes.CleanupStorage(E).init(
                            effect_mod.resolveCleanupAllocator(R, env, active.services),
                        );

                        const primary: outcomes.Exit(Out, E) = collect_blk: {
                            if (max_items == 0) {
                                var pull_exit = reader.pullDirect(env, active);
                                switch (pull_exit) {
                                    .success => |*chunk| {
                                        defer chunk.deinit();
                                        if (chunk.isEnd() or chunk.len() == 0) {
                                            break :collect_blk .{ .success = Out.empty(alloc) };
                                        }
                                        break :collect_blk .{ .die = outcomes.Defect.out_of_memory("Stream.runCollect limit exceeded") };
                                    },
                                    else => break :collect_blk effect_mod.recastFailureExit(Out, E, pull_exit),
                                }
                            }

                            var buffer = alloc.alloc(A, max_items) catch {
                                break :collect_blk .{ .die = outcomes.Defect.out_of_memory("Stream.runCollect failed to allocate collection buffer") };
                            };
                            var count: usize = 0;

                            while (true) {
                                if (active.cancelled()) {
                                    var j: usize = 0;
                                    while (j < count) : (j += 1) {
                                        outcomes.discardPayload(&buffer[j]);
                                    }
                                    alloc.free(buffer);
                                    break :collect_blk .interrupted;
                                }

                                var pull_exit = reader.pullDirect(env, active);
                                switch (pull_exit) {
                                    .success => |*chunk| {
                                        defer chunk.deinit();
                                        if (chunk.isEnd()) {
                                            if (count == 0) {
                                                alloc.free(buffer);
                                                break :collect_blk .{ .success = Out.empty(alloc) };
                                            }
                                            if (count == max_items) {
                                                break :collect_blk .{ .success = Out.init(alloc, buffer) };
                                            }
                                            const exact = alloc.alloc(A, count) catch {
                                                var j: usize = 0;
                                                while (j < count) : (j += 1) {
                                                    outcomes.discardPayload(&buffer[j]);
                                                }
                                                alloc.free(buffer);
                                                break :collect_blk .{ .die = outcomes.Defect.out_of_memory("Stream.runCollect failed to shrink buffer") };
                                            };
                                            @memcpy(exact, buffer[0..count]);
                                            alloc.free(buffer);
                                            break :collect_blk .{ .success = Out.init(alloc, exact) };
                                        }

                                        const elems = chunk.slice();
                                        if (count + elems.len > max_items) {
                                            var j: usize = 0;
                                            while (j < count) : (j += 1) {
                                                outcomes.discardPayload(&buffer[j]);
                                            }
                                            alloc.free(buffer);
                                            break :collect_blk .{ .die = outcomes.Defect.out_of_memory("Stream.runCollect limit exceeded") };
                                        }

                                        for (elems) |item| {
                                            const cloned = outcomes.clonePayload(item) catch {
                                                var j: usize = 0;
                                                while (j < count) : (j += 1) {
                                                    outcomes.discardPayload(&buffer[j]);
                                                }
                                                alloc.free(buffer);
                                                break :collect_blk .{ .die = outcomes.Defect.out_of_memory("Stream.runCollect failed to clone element") };
                                            };
                                            buffer[count] = cloned;
                                            count += 1;
                                        }
                                    },
                                    else => {
                                        var j: usize = 0;
                                        while (j < count) : (j += 1) {
                                            outcomes.discardPayload(&buffer[j]);
                                        }
                                        alloc.free(buffer);
                                        break :collect_blk effect_mod.recastFailureExit(Out, E, pull_exit);
                                    },
                                }
                            }
                        };

                        reader.close(&cleanup);
                        return async_run.mergeCleanupIntoExit(Out, E, primary, &cleanup);
                    }
                }.ready,
            };
        }

        /// Consume every element of this stream by executing `f(item, env)`,
        /// always closing the opened `StreamReader` on completion, error, or cancellation.
        pub fn runForEach(
            self: *const Self,
            comptime f: fn (A, *const R) effect_mod.Effect(void, E, R),
        ) effect_mod.Effect(void, E, R) {
            return .{
                .value = .{ .borrowed = @ptrCast(self) },
                .ready = struct {
                    fn ready(
                        env: *const R,
                        stored: effect_mod.Effect(void, E, R).Value,
                        active: *state.State,
                    ) outcomes.Exit(void, E) {
                        const stream_ptr: *const Self = @ptrCast(@alignCast(stored.borrowed));
                        const open_exit = stream_ptr.openDirect(env, active);
                        var reader = switch (open_exit) {
                            .success => |r| r,
                            else => return effect_mod.recastFailureExit(void, E, open_exit),
                        };
                        defer reader.deinit();

                        while (true) {
                            if (active.cancelled()) return .interrupted;

                            var pull_exit = reader.pullDirect(env, active);
                            switch (pull_exit) {
                                .success => |*chunk| {
                                    defer chunk.deinit();
                                    if (chunk.isEnd()) return .{ .success = {} };

                                    for (chunk.slice()) |item| {
                                        if (active.cancelled()) return .interrupted;
                                        const prog = f(item, env);
                                        const step_exit = async_run.executeEffect(effect_mod.Effect(void, E, R), prog, env, active);
                                        switch (step_exit) {
                                            .success => {},
                                            else => return step_exit,
                                        }
                                    }
                                },
                                else => return effect_mod.recastFailureExit(void, E, pull_exit),
                            }
                        }
                    }
                }.ready,
            };
        }
    };
}
