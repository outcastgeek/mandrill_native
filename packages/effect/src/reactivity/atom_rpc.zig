//! RPC-backed query and mutation composition. Network/session behavior remains
//! with the caller's RPC client; this module only connects typed observations
//! to the scoped atom registry after a successful mutation.
const effects = @import("../core/effect.zig");
const outcomes = @import("../core/outcome.zig");
const rt = @import("../runtime/state.zig");
const diagnostics = @import("../runtime/diagnostics.zig");
const registry = @import("atom_registry.zig");
const query = @import("query.zig");
const services = @import("../services/clock.zig");

/// Specialize the typed mutation report outcome for reactivity operations.
/// Parameters:
/// - `A: comptime type`: Value type produced by a successful computation.
/// Returns (`type`): typed result of a remote atom mutation and its invalidation status.
pub fn MutationReport(comptime A: type) type {
    return struct {
        /// Ownership marker read by `Exit`/`Result` cleanup helpers; this payload implements `deinit`
        /// and must be released after use.
        pub const effect_owned_payload = true;
        reply: A,
        invalidation: outcomes.Exit(@import("invalidation_registry.zig").InvalidateResult, registry.Error),

        /// Release resources owned by this value.
        /// Parameters:
        /// - `self: *@This()`: Mutable borrowed receiver; this method may change or invalidate its state, as specified in the operation contract.
        /// Returns (`void`): no value.
        pub fn deinit(self: *@This()) void {
            outcomes.discardPayload(&self.reply);
            self.invalidation.deinit();
            self.* = undefined;
        }

        /// Duplicate this value; marked owning payloads are cloned, while ordinary
        /// borrowed fields retain their original lifetime.
        /// Parameters:
        /// - `self: *const @This()`: Borrowed receiver; the caller keeps the referenced object alive through this call, and this pointer cannot mutate it.
        /// Returns (`outcomes.CloneError!@This()`): copied value on success; error if owned storage could not be cloned. The source remains valid.
        pub fn clone(self: *const @This()) outcomes.CloneError!@This() {
            var reply = try outcomes.clonePayload(self.reply);
            errdefer outcomes.discardPayload(&reply);
            const copied = self.invalidation.clone();
            if (copied == .die and copied.die.kind == .out_of_memory and
                !(self.invalidation == .die and self.invalidation.die.kind == .out_of_memory))
                return error.OutOfMemory;
            return .{ .reply = reply, .invalidation = copied };
        }
    };
}

/// The query state is registered before its first refresh. Its normal
/// generation and dirty-bit rules reject obsolete RPC completions.
///
/// Parameters:
/// - `Client: comptime type`: Compile-time typed RPC client interface.
/// - `R: comptime type`: Caller-defined environment type that supplies dependencies and runtime capabilities when work executes.
/// - `select_request: comptime fn (*const R) *const Client.Request`: Compile-time typed selector from the current environment; its result must
///   remain valid through use.
/// - `select_state: comptime fn (*const R) *query.State(Client.Success, Client.Failure)`: Compile-time typed selector from the current environment; its result must
///   remain valid through use.
/// Returns (`effects.Effect(void, query.Error(Client.Failure), R)`): atom value fetched over RPC and published locally.
pub fn refresh(
    comptime Client: type,
    comptime R: type,
    comptime select_request: fn (*const R) *const Client.Request,
    comptime select_state: anytype,
) effects.Effect(void, query.Error(Client.Failure), R) {
    return query.refresh(Client.Success, Client.Failure, R, select_state, struct {
        fn evaluate(_: *const R) Client.Result {
            return Client.call(select_request);
        }
    }.evaluate);
}

/// Refresh only when the atom or query is stale.
/// Parameters:
/// - `Client: comptime type`: Compile-time typed RPC client interface.
/// - `R: comptime type`: Caller-defined environment type that supplies dependencies and runtime capabilities when work executes.
/// - `select_request: comptime fn (*const R) *const Client.Request`: Compile-time typed selector from the current environment; its result must
///   remain valid through use.
/// - `select_state: comptime fn (*const R) *query.State(Client.Success, Client.Failure)`: Compile-time typed selector from the current environment; its result must
///   remain valid through use.
/// - `select_clock: comptime fn (*const R) services.Clock`: Compile-time typed selector from the current environment; its result must
///   remain valid through use.
/// - `force: comptime bool`: Compile-time choice to bypass normal freshness or reuse checks.
/// Returns (`effects.Effect(void, query.Error(Client.Failure), R)`): atom refresh performed only when local state is stale.
pub fn refreshIfStale(
    comptime Client: type,
    comptime R: type,
    comptime select_request: fn (*const R) *const Client.Request,
    comptime select_state: anytype,
    comptime select_clock: fn (*const R) services.Clock,
    comptime force: bool,
) effects.Effect(void, query.Error(Client.Failure), R) {
    return query.refreshIfStale(Client.Success, Client.Failure, R, select_state, select_clock, struct {
        fn evaluate(_: *const R) Client.Result {
            return Client.call(select_request);
        }
    }.evaluate, force);
}

/// `StreamRun` cases: `completed`, `refresh_required`.
pub const StreamRun = enum { completed, refresh_required };

/// Scoped RPC events publish through the query's generation gate. A change
/// received during the stream closes the stream and asks its owner to rerun.
///
/// Parameters:
/// - `Client: comptime type`: Compile-time typed RPC client interface.
/// - `R: comptime type`: Caller-defined environment type that supplies dependencies and runtime capabilities when work executes.
/// - `select_request: comptime fn (*const R) *const Client.Request`: Compile-time typed selector from the current environment; its result must
///   remain valid through use.
/// - `select_state: comptime fn (*const R) *query.State(Client.Event, Client.Failure)`: Compile-time typed selector from the current environment; its result must
///   remain valid through use.
/// Returns (`effects.Effect(StreamRun, query.Error(Client.Failure), R)`): query state updated from the remote atom stream.
pub fn streamIntoQuery(
    comptime Client: type,
    comptime R: type,
    comptime select_request: fn (*const R) *const Client.Request,
    comptime select_state: anytype,
) effects.Effect(StreamRun, query.Error(Client.Failure), R) {
    comptime _ = query.domainOfStateSelector(Client.Event, Client.Failure, R, select_state, "atom_rpc.streamIntoQuery");
    const Failure = query.Error(Client.Failure);
    const Out = effects.Effect(StreamRun, Failure, R);
    return .{ .ready = struct {
        fn ready(env: *const R, _: Out.Value, active: *rt.State) outcomes.Exit(StreamRun, Failure) {
            const state_ptr = select_state(env);
            const begun = state_ptr.beginStream();
            if (begun != .success) return effects.recastFailureExit(StreamRun, Failure, begun);
            const source = Client.stream(select_request);
            var reader = switch (source.openDirect(env, active)) {
                .success => |r| r,
                .fail => |problem| {
                    const copy = outcomes.clonePayload(problem) catch
                        return .{ .die = outcomes.Defect.out_of_memory(diagnostics.allocation_failed) };
                    var recorded = state_ptr.acceptStreamEvent(.{ .fail = copy });
                    recorded.deinit();
                    return .{ .fail = .{ .evaluation = problem } };
                },
                .die => |defect| {
                    var recorded = state_ptr.acceptStreamEvent(.{ .die = defect });
                    recorded.deinit();
                    return .{ .die = defect };
                },
                .interrupted => {
                    var recorded = state_ptr.acceptStreamEvent(.interrupted);
                    recorded.deinit();
                    return .interrupted;
                },
                .finalization_failed => |fin| return .{ .die = outcomes.Defect.init(.invalid_configuration, blk: {
                    var abandoned = fin;
                    abandoned.deinit();
                    break :blk "unexpected finalization failure opening rpc stream";
                }) },
            };
            defer reader.deinit();

            while (true) {
                if (active.cancelled()) {
                    var recorded = state_ptr.acceptStreamEvent(.interrupted);
                    recorded.deinit();
                    return .interrupted;
                }
                var pull_exit = reader.pullDirect(env, active);
                switch (pull_exit) {
                    .success => |*chunk| {
                        defer chunk.deinit();
                        if (chunk.isEnd()) return .{ .success = .completed };
                        for (chunk.slice()) |item| {
                            if (active.cancelled()) {
                                var recorded = state_ptr.acceptStreamEvent(.interrupted);
                                recorded.deinit();
                                return .interrupted;
                            }
                            const copy = outcomes.clonePayload(item) catch
                                return .{ .die = outcomes.Defect.out_of_memory(diagnostics.allocation_failed) };
                            const published = state_ptr.acceptStreamEvent(.{ .success = copy });
                            switch (published) {
                                .success => |obsolete| if (obsolete) return .{ .success = .refresh_required },
                                else => return effects.recastFailureExit(StreamRun, Failure, published),
                            }
                        }
                    },
                    .fail => |problem| {
                        const copy = outcomes.clonePayload(problem) catch
                            return .{ .die = outcomes.Defect.out_of_memory(diagnostics.allocation_failed) };
                        var recorded = state_ptr.acceptStreamEvent(.{ .fail = copy });
                        recorded.deinit();
                        return .{ .fail = .{ .evaluation = problem } };
                    },
                    .die => |defect| {
                        var recorded = state_ptr.acceptStreamEvent(.{ .die = defect });
                        recorded.deinit();
                        return .{ .die = defect };
                    },
                    .interrupted => {
                        var recorded = state_ptr.acceptStreamEvent(.interrupted);
                        recorded.deinit();
                        return .interrupted;
                    },
                    .finalization_failed => |fin| {
                        var abandoned = fin;
                        abandoned.deinit();
                        return .{ .die = outcomes.Defect.init(.invalid_configuration, "unexpected finalization failure pulling rpc stream") };
                    },
                }
            }
        }
    }.ready };
}

/// A successful remote reply is kept even if local invalidation fails. The
/// caller can inspect the nested Exit and reconcile from authoritative data.
///
/// Parameters:
/// - `Client: comptime type`: Compile-time typed RPC client interface.
/// - `R: comptime type`: Caller-defined environment type that supplies dependencies and runtime capabilities when work executes.
/// - `select_request: comptime fn (*const R) *const Client.Request`: Compile-time typed selector from the current environment; its result must
///   remain valid through use.
/// - `select_registry: comptime fn (*const R) *registry.Registry`: Compile-time typed selector from the current environment; its result must
///   remain valid through use.
/// - `select_key: comptime fn (*const R) []const u8`: Compile-time typed selector from the current environment; its result must
///   remain valid through use.
/// Returns (`effects.Effect(MutationReport(Client.Success), Client.Failure, R)`): remote atom mutation acknowledgement and local invalidation status.
pub fn mutate(
    comptime Client: type,
    comptime R: type,
    comptime select_request: fn (*const R) *const Client.Request,
    comptime select_registry: anytype,
    comptime select_key: fn (*const R) []const u8,
) effects.Effect(MutationReport(Client.Success), Client.Failure, R) {
    comptime _ = registry.domainOfSelector(R, select_registry, "atom_rpc.mutate");
    const Report = MutationReport(Client.Success);
    const Out = effects.Effect(Report, Client.Failure, R);
    return .{ .ready = struct {
        fn ready(env: *const R, _: Out.Value, active: *rt.State) outcomes.Exit(Report, Client.Failure) {
            var called = Client.call(select_request);
            defer called.deinit();
            const res = called.runWithState(env, active);
            return switch (res) {
                .success => |reply| .{ .success = .{
                    .reply = reply,
                    .invalidation = select_registry(env).invalidate(select_key(env)),
                } },
                else => effects.recastFailureExit(Report, Client.Failure, res),
            };
        }
    }.ready };
}
