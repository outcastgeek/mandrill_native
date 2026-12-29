//! Typed local query observation. Evaluation stays in Effect; the registry
//! supplies only scoped invalidation and never starts a second interpreter.
//! A single scoped permit serializes refreshes, while a dirty bit coalesces
//! changes received during an active evaluation into a required next pass.
const std = @import("std");
const outcomes = @import("../core/outcome.zig");
const effects = @import("../core/effect.zig");
const io_types = @import("../io/types.zig");
const pubsub = @import("../primitives/pubsub.zig");
const semaphore = @import("../primitives/semaphore.zig");
const subscription_ref = @import("../primitives/refs.zig");
const invalidation = @import("invalidation_registry.zig");
const async_result = @import("async_result.zig");
const services = @import("../services/clock.zig");
const rt = @import("../runtime/state.zig");
const diagnostics = @import("../runtime/diagnostics.zig");
const Cancellation = @import("../core/cancellation.zig").Cancellation;

/// Specialize the typed reactivity error channel from its compile-time error type.
/// Parameters:
/// - `E: comptime type`: Expected application-failure type; defects and interruption remain separate outcomes.
/// Returns (`type`): typed query failure union retaining provider and domain errors.
pub fn Error(comptime E: type) type {
    return union(enum) {
        const Self = @This();
        /// Ownership marker read by `Exit`/`Result` cleanup helpers; this payload implements `deinit`
        /// and must be released after use.
        pub const effect_owned_payload = outcomes.ownsPayload(E);
        evaluation: E,
        invalidation: invalidation.Error,
        publication: pubsub.PubSubError,
        admission: semaphore.SemaphoreError,
        disposed,
        refresh_required,

        /// Release resources owned by this value.
        /// Parameters:
        /// - `self: *Self`: Mutable borrowed receiver; this method may change or invalidate its state, as specified in the operation contract.
        /// Returns (`void`): no value.
        pub fn deinit(self: *Self) void {
            if (self.* == .evaluation) outcomes.discardPayload(&self.evaluation);
            self.* = undefined;
        }

        /// Duplicate this value; marked owning payloads are cloned, while ordinary
        /// borrowed fields retain their original lifetime.
        /// Parameters:
        /// - `self: *const Self`: Borrowed receiver; the caller keeps the referenced object alive through this call, and this pointer cannot mutate it.
        /// Returns (`outcomes.CloneError!Self`): copied value on success; error if owned storage could not be cloned. The source remains valid.
        pub fn clone(self: *const Self) outcomes.CloneError!Self {
            return switch (self.*) {
                .evaluation => |value| .{ .evaluation = try outcomes.clonePayload(value) },
                else => self.*,
            };
        }
    };
}

/// Specialize the typed state outcome for reactivity operations, bound to the
/// consuming application's `domain`.
/// Parameters:
/// - `A: comptime type`: Value type produced by a successful computation.
/// - `E: comptime type`: Expected application-failure type; defects and interruption remain separate outcomes.
/// - `domain: comptime io_types.IoDomainId`: Consumer-selected I/O domain tag.
/// Returns (`type`): observable query state distinguishing pending, success, and failure.
pub fn State(comptime A: type, comptime E: type, comptime domain: io_types.IoDomainId) type {
    const InvalidationRegistry = invalidation.Registry(domain);
    return struct {
        const Self = @This();
        pub const io_domain: io_types.IoDomainId = domain;
        /// Typed result channel described by `async_result.AsyncResult(A, E)`.
        pub const Result = async_result.AsyncResult(A, E);
        /// Typed failure channel combining domain and provider errors.
        pub const Failure = Error(E);
        const Ref = subscription_ref.SubscriptionRef(Result, domain);
        const Permit = semaphore.Semaphore(domain);
        /// Subscription handle emitted by this query state.
        pub const Subscription = Ref.Subscription;
        const single_evaluation_per_query: usize = 1;

        allocator: std.mem.Allocator,
        io: std.Io,
        mutex: std.Io.Mutex = .init,
        values: Ref,
        watch: *InvalidationRegistry.Watch,
        permit: Permit,
        dirty: bool = false,
        evaluating_generation: u64 = 0,
        refresh_interval: ?std.Io.Duration = null,
        next_refresh_at: ?std.Io.Timestamp = null,
        closed: bool = false,

        /// A configured interval is a request policy, not a timer. A caller
        /// supplies its clock through R when requesting a refresh; no ambient
        /// clock or background worker is created by the query.
        pub fn initWithRefreshInterval(
            env: anytype,
            registry: *InvalidationRegistry,
            key: []const u8,
            capacity: usize,
            max_subscribers: usize,
            max_waiters: usize,
            interval: std.Io.Duration,
        ) outcomes.Exit(Self, Failure) {
            if (interval.nanoseconds <= 0) return .{ .die = .{ .kind = .invalid_configuration, .message = "query refresh interval must be positive" } };
            var prepared = init(env, registry, key, capacity, max_subscribers, max_waiters);
            if (prepared == .success) prepared.success.refresh_interval = interval;
            return prepared;
        }

        /// Claim an expired refresh once per interval. Reading retained state
        /// never publishes an invalidation, so expiry cannot form a synchronous
        /// notification loop. A forced request bypasses the interval.
        pub fn claimRefresh(self: *Self, clock: services.Clock, force: bool) outcomes.Exit(bool, Failure) {
            const now = clock.now();
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (self.closed) return .{ .fail = .disposed };
            if (self.refresh_interval) |interval| {
                if (!force) {
                    if (self.next_refresh_at) |due| {
                        if (now.nanoseconds < due.nanoseconds) return .{ .success = false };
                    }
                }
                const due = std.math.add(i96, now.nanoseconds, interval.nanoseconds) catch
                    return .{ .die = .{ .kind = .invalid_configuration, .message = "query refresh deadline overflowed" } };
                self.next_refresh_at = .{ .nanoseconds = due };
            } else if (!force) return .{ .success = false };
            return .{ .success = true };
        }

        /// Initialize query state with an explicit regional `allocator` and `io`.
        pub fn initWithAllocator(
            allocator: std.mem.Allocator,
            io: std.Io,
            registry: *InvalidationRegistry,
            key: []const u8,
            capacity: usize,
            max_subscribers: usize,
            max_waiters: usize,
        ) outcomes.Exit(Self, Failure) {
            const watched = registry.watch(key);
            const watch = switch (watched) {
                .success => |value| value,
                .fail => |problem| return .{ .fail = .{ .invalidation = problem } },
                .die => |defect| return .{ .die = defect },
                .interrupted => return .interrupted,
                .finalization_failed => unreachable,
            };
            var values = Ref.prepare(allocator, io, .initial, capacity, max_subscribers, .drop_oldest) catch |err| {
                watch.deinit();
                return switch (err) {
                    error.InvalidCapacity => .{ .fail = .{ .publication = error.InvalidCapacity } },
                    error.Shutdown => .{ .fail = .{ .publication = error.Shutdown } },
                    error.Full => .{ .fail = .{ .publication = error.Full } },
                    error.Busy => .{ .fail = .{ .publication = error.Busy } },
                    error.InvalidSubscriber => .{ .fail = .{ .publication = error.InvalidSubscriber } },
                    error.Interrupted => .interrupted,
                    else => .{ .die = outcomes.Defect.out_of_memory(diagnostics.allocation_failed) },
                };
            };
            const permit = Permit.prepare(allocator, io, single_evaluation_per_query, max_waiters) catch |err| {
                values.deinit(allocator);
                watch.deinit();
                return switch (err) {
                    error.InvalidCapacity => .{ .fail = .{ .admission = error.InvalidCapacity } },
                    error.Shutdown => .{ .fail = .{ .admission = error.Shutdown } },
                    error.InvalidRelease => .{ .fail = .{ .admission = error.InvalidRelease } },
                    error.Busy => .{ .fail = .{ .admission = error.Busy } },
                    else => .{ .die = outcomes.Defect.out_of_memory(diagnostics.allocation_failed) },
                };
            };
            return .{ .success = .{
                .allocator = allocator,
                .io = io,
                .values = values,
                .watch = watch,
                .permit = permit,
            } };
        }

        /// The watch exists before the initial result is installed. The caller
        /// owns the returned state inside a scope and joins its pump before
        /// deinit; capacity, subscriber limit, and waiter limit are explicit caller policies.
        pub fn init(
            env: anytype,
            registry: *InvalidationRegistry,
            key: []const u8,
            capacity: usize,
            max_subscribers: usize,
            max_waiters: usize,
        ) outcomes.Exit(Self, Failure) {
            const R = @typeInfo(@TypeOf(env)).pointer.child;
            comptime {
                effects.requireWorkMemory(R, "query.State.init");
                if (!@hasField(R, "io"))
                    @compileError("query state requires caller io in R");
            }
            const svcs = rt.services(R, env);
            const allocator = effects.resolveWorkAllocator(R, env, svcs) orelse
                return .{ .die = outcomes.Defect.init(.invalid_configuration, diagnostics.missing_runtime_storage) };
            const io = svcs.io orelse
                return .{ .die = outcomes.Defect.init(.provider_unavailable, diagnostics.provider_unavailable) };
            return initWithAllocator(allocator, io, registry, key, capacity, max_subscribers, max_waiters);
        }

        /// Read through the selected capability.
        pub fn read(self: *Self) outcomes.Exit(Result, Failure) {
            const value = self.values.get() catch
                return .{ .die = outcomes.Defect.out_of_memory(diagnostics.allocation_failed) };
            return .{ .success = value };
        }

        /// Subscribe to committed query state transitions.
        pub fn subscribe(self: *Self) outcomes.Exit(Subscription, Failure) {
            const sub = self.values.subscribe() catch |problem| return .{ .fail = .{ .publication = problem } };
            return .{ .success = sub };
        }

        /// Unsubscribe a previously opened subscription handle.
        pub fn unsubscribe(self: *Self, sub: Subscription) void {
            self.values.unsubscribe(sub);
        }

        fn previous(current: *const Result) outcomes.CloneError!?A {
            return switch (current.*) {
                .initial => null,
                .waiting => |value| try outcomes.clonePayload(value),
                .success => |value| try outcomes.clonePayload(value),
                .refreshing => |value| try outcomes.clonePayload(value),
                .failure => |value| try outcomes.clonePayload(value.previous),
            };
        }

        fn mapPublishErr(err: Ref.PublishError) outcomes.Exit(void, Failure) {
            return switch (err) {
                error.InvalidCapacity => .{ .fail = .{ .publication = error.InvalidCapacity } },
                error.Shutdown => .{ .fail = .{ .publication = error.Shutdown } },
                error.Full => .{ .fail = .{ .publication = error.Full } },
                error.Busy => .{ .fail = .{ .publication = error.Busy } },
                error.InvalidSubscriber => .{ .fail = .{ .publication = error.InvalidSubscriber } },
                error.Interrupted => .interrupted,
                else => .{ .die = outcomes.Defect.out_of_memory(diagnostics.allocation_failed) },
            };
        }

        fn begin(self: *Self) outcomes.Exit(void, Failure) {
            const observed_generation = self.watch.registry.generation(self.watch.key.items);
            const generation = switch (observed_generation) {
                .success => |value| value,
                .fail => |problem| return .{ .fail = .{ .invalidation = problem } },
                .die => |defect| return .{ .die = defect },
                .interrupted => return .interrupted,
                .finalization_failed => unreachable,
            };
            self.mutex.lockUncancelable(self.io);
            if (self.closed) {
                self.mutex.unlock(self.io);
                return .{ .fail = .disposed };
            }
            self.dirty = false;
            self.evaluating_generation = generation;
            self.mutex.unlock(self.io);
            var observed = self.read();
            const current = switch (observed) {
                .success => |*value| value,
                else => return effects.recastFailureExit(void, Failure, observed),
            };
            const prior = previous(current) catch {
                observed.deinit();
                return .{ .die = outcomes.Defect.out_of_memory(diagnostics.allocation_failed) };
            };
            observed.deinit();
            const next: Result = if (prior) |value| .{ .refreshing = value } else .{ .waiting = null };
            _ = self.values.set(next, null) catch |err| return mapPublishErr(err);
            return .{ .success = {} };
        }

        /// Streaming adapters register the active generation before the
        /// first event. A newer invalidation makes a later event obsolete.
        pub fn beginStream(self: *Self) outcomes.Exit(void, Failure) {
            return self.begin();
        }

        /// Consumes the evaluator's full Exit, including owning failures.
        /// The returned flag requests one more evaluation after invalidation.
        fn finish(self: *Self, evaluated: outcomes.Exit(A, E)) outcomes.Exit(bool, Failure) {
            const observed_generation = self.watch.registry.generation(self.watch.key.items);
            const generation = switch (observed_generation) {
                .success => |value| value,
                .fail => |problem| {
                    var abandoned = evaluated;
                    abandoned.deinit();
                    return .{ .fail = .{ .invalidation = problem } };
                },
                .die => |defect| {
                    var abandoned = evaluated;
                    abandoned.deinit();
                    return .{ .die = defect };
                },
                .interrupted => {
                    var abandoned = evaluated;
                    abandoned.deinit();
                    return .interrupted;
                },
                .finalization_failed => unreachable,
            };
            self.mutex.lockUncancelable(self.io);
            const obsolete = self.dirty or generation != self.evaluating_generation;
            self.mutex.unlock(self.io);
            if (obsolete) {
                var discarded = evaluated;
                discarded.deinit();
                return .{ .success = true };
            }
            var observed = self.read();
            const current = switch (observed) {
                .success => |*value| value,
                else => {
                    var abandoned = evaluated;
                    abandoned.deinit();
                    return effects.recastFailureExit(bool, Failure, observed);
                },
            };
            const prior = previous(current) catch {
                observed.deinit();
                var abandoned = evaluated;
                abandoned.deinit();
                return .{ .die = outcomes.Defect.out_of_memory(diagnostics.allocation_failed) };
            };
            observed.deinit();
            const next = Result.fromExit(evaluated, prior);
            _ = self.values.set(next, null) catch |err| return effects.recastFailureExit(bool, Failure, mapPublishErr(err));
            self.mutex.lockUncancelable(self.io);
            const rerun = self.dirty and !self.closed;
            self.mutex.unlock(self.io);
            if (rerun) return .{ .success = true };
            const latest = self.watch.registry.generation(self.watch.key.items);
            return switch (latest) {
                .success => |value| .{ .success = value != generation },
                .fail => |problem| .{ .fail = .{ .invalidation = problem } },
                .die => |defect| .{ .die = defect },
                .interrupted => .interrupted,
                .finalization_failed => unreachable,
            };
        }

        /// Update reactive query state from one stream event.
        pub fn acceptStreamEvent(self: *Self, evaluated: outcomes.Exit(A, E)) outcomes.Exit(bool, Failure) {
            return self.finish(evaluated);
        }

        fn markDirty(self: *Self) outcomes.Exit(void, Failure) {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (self.closed) return .{ .fail = .disposed };
            self.dirty = true;
            return .{ .success = {} };
        }

        /// Stop the capability and release its retained resources.
        pub fn shutdown(self: *Self) void {
            self.mutex.lockUncancelable(self.io);
            self.closed = true;
            self.mutex.unlock(self.io);
            self.permit.close();
            self.values.close();
        }

        /// Release resources owned by this value.
        pub fn deinit(self: *Self) void {
            self.shutdown();
            self.watch.deinit();
            self.values.deinit(self.allocator);
            self.permit.deinit(self.allocator);
            self.* = undefined;
        }
    };
}

/// Typed query failure channel (re-exported above).
pub fn domainOfStateSelector(comptime A: type, comptime E: type, comptime R: type, comptime select_state: anytype, comptime op: []const u8) io_types.IoDomainId {
    const Ret = effects.unaryResult(select_state, *const R, op);
    const p = switch (@typeInfo(Ret)) {
        .pointer => |info| info,
        else => @compileError(op ++ " state selector must return *State(A, E, domain)"),
    };
    if (p.size != .one or p.attrs.@"const") @compileError(op ++ " state selector must return mutable *State(A, E, domain)");
    const Child = p.child;
    if (@typeInfo(Child) != .@"struct" or !@hasDecl(Child, "io_domain") or Child != State(A, E, Child.io_domain)) {
        @compileError(op ++ " state selector must return canonical *State(A, E, domain)");
    }
    return Child.io_domain;
}

fn acquirePermit(
    comptime A: type,
    comptime E: type,
    comptime R: type,
    comptime select_state: anytype,
    comptime body: fn (*const R, *rt.State) outcomes.Exit(void, Error(E)),
) effects.Effect(void, Error(E), R) {
    _ = comptime domainOfStateSelector(A, E, R, select_state, "query.acquirePermit");
    const Failure = Error(E);
    const Out = effects.Effect(void, Failure, R);
    return .{ .ready = struct {
        fn ready(env: *const R, _: Out.Value, active: *rt.State) outcomes.Exit(void, Failure) {
            const state_ptr = select_state(env);
            const tok: ?*Cancellation = if (effects.activeCancellation(active)) |c| @constCast(c) else null;
            state_ptr.permit.acquire(1, tok) catch |err| {
                return switch (err) {
                    error.Interrupted => .interrupted,
                    error.InvalidCapacity => .{ .fail = .{ .admission = error.InvalidCapacity } },
                    error.Shutdown => .{ .fail = .{ .admission = error.Shutdown } },
                    error.InvalidRelease => .{ .fail = .{ .admission = error.InvalidRelease } },
                    error.Busy => .{ .fail = .{ .admission = error.Busy } },
                };
            };
            defer state_ptr.permit.release(1) catch {};
            return body(env, active);
        }
    }.ready };
}

/// A query is a compile-time pairing of its evaluator and selected state.
/// It uses the caller's R for all engines, sealed memory, I/O and services.
pub fn refresh(
    comptime A: type,
    comptime E: type,
    comptime R: type,
    comptime select_state: anytype,
    comptime evaluate: fn (*const R) effects.Effect(A, E, R),
) effects.Effect(void, Error(E), R) {
    _ = comptime domainOfStateSelector(A, E, R, select_state, "query.refresh");
    return acquirePermit(A, E, R, select_state, struct {
        fn run(env: *const R, active: *rt.State) outcomes.Exit(void, Error(E)) {
            return runCycle(A, E, R, select_state, evaluate, env, active);
        }
    }.run);
}

/// Retains the previous result while a claimed refresh runs. The injected
/// clock makes expiry deterministic, and the existing scoped permit makes a
/// refresh waiting behind another evaluation cancellable.
pub fn refreshIfStale(
    comptime A: type,
    comptime E: type,
    comptime R: type,
    comptime select_state: anytype,
    comptime select_clock: fn (*const R) services.Clock,
    comptime evaluate: fn (*const R) effects.Effect(A, E, R),
    comptime force: bool,
) effects.Effect(void, Error(E), R) {
    _ = comptime domainOfStateSelector(A, E, R, select_state, "query.refreshIfStale");
    return acquirePermit(A, E, R, select_state, struct {
        fn run(env: *const R, active: *rt.State) outcomes.Exit(void, Error(E)) {
            const claimed = select_state(env).claimRefresh(select_clock(env), force);
            return switch (claimed) {
                .success => |should_run| if (should_run) runCycle(A, E, R, select_state, evaluate, env, active) else .{ .success = {} },
                else => effects.recastFailureExit(void, Error(E), claimed),
            };
        }
    }.run);
}

fn runCycle(
    comptime A: type,
    comptime E: type,
    comptime R: type,
    comptime select_state: anytype,
    comptime evaluate: fn (*const R) effects.Effect(A, E, R),
    env: *const R,
    active: *rt.State,
) outcomes.Exit(void, Error(E)) {
    _ = comptime domainOfStateSelector(A, E, R, select_state, "query.runCycle");
    const Failure = Error(E);
    const state_ptr = select_state(env);
    while (true) {
        if (active.cancelled()) return .interrupted;
        const begun = state_ptr.begin();
        if (begun != .success) return effects.recastFailureExit(void, Failure, begun);
        var source = evaluate(env);
        defer source.deinit();
        const result = source.runWithState(env, active);
        const finished = state_ptr.finish(result);
        switch (finished) {
            .success => |rerun| if (!rerun) return .{ .success = {} },
            else => return effects.recastFailureExit(void, Failure, finished),
        }
    }
}

/// The caller runs this Effect in a scoped fiber and joins it on disposal.
/// Notifications received while evaluating are coalesced by refresh's dirty
/// bit; an event gap forces the same conservative refresh path.
pub fn pump(
    comptime A: type,
    comptime E: type,
    comptime R: type,
    comptime select_state: anytype,
    comptime evaluate: fn (*const R) effects.Effect(A, E, R),
) effects.Effect(void, Error(E), R) {
    _ = comptime domainOfStateSelector(A, E, R, select_state, "query.pump");
    const Failure = Error(E);
    const Out = effects.Effect(void, Failure, R);
    return .{ .ready = struct {
        fn ready(env: *const R, _: Out.Value, active: *rt.State) outcomes.Exit(void, Failure) {
            const state_ptr = select_state(env);
            while (true) {
                if (active.cancelled()) return .interrupted;
                var waiting = state_ptr.watch.next(R);
                defer waiting.deinit();
                const noticed = waiting.runWithState(env, active);
                switch (noticed) {
                    .success => {},
                    .fail => |problem| return .{ .fail = .{ .invalidation = problem } },
                    .die => |defect| return .{ .die = defect },
                    .interrupted => return .interrupted,
                    .finalization_failed => |fin| {
                        var abandoned = fin;
                        abandoned.deinit();
                        return .{ .die = outcomes.Defect.init(.invalid_configuration, "unexpected finalization failure awaiting invalidation") };
                    },
                }
                const marked = state_ptr.markDirty();
                if (marked != .success) return effects.recastFailureExit(void, Failure, marked);
                const refreshed = refresh(A, E, R, select_state, evaluate).runWithState(env, active);
                if (refreshed != .success) return refreshed;
            }
        }
    }.ready };
}
