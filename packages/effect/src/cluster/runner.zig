//! Provider-neutral, fenced local delivery of accepted Cluster messages.
//! Bounded batches use Effect's injected concurrent traversal; this runner
//! owns no scheduler, thread pool or network host.
const outcomes = @import("../core/outcome.zig");
const effects = @import("../core/effect.zig");
const store_module = @import("message_store.zig");
const types = @import("cluster_types.zig");

/// Specialize the typed cluster error channel from its compile-time error type.
/// Parameters:
/// - `StoreError: comptime type`: Compile-time typed store failure.
/// - `CodecError: comptime type`: Failure type returned by the selected encoder or decoder.
/// Returns (`type`): typed cluster-runner failure union retaining its domain error channel.
pub fn Error(comptime StoreError: type, comptime CodecError: type) type {
    return union(enum) {
        const Self = @This();
        /// Ownership marker read by `Exit`/`Result` cleanup helpers; this payload implements `deinit`
        /// and must be released after use.
        pub const effect_owned_payload = outcomes.ownsPayload(StoreError) or outcomes.ownsPayload(CodecError);
        store: StoreError,
        codec: CodecError,
        invalid_claim,

        /// Release resources owned by this value.
        /// Parameters:
        /// - `self: *Self`: Mutable borrowed receiver; this method may change or invalidate its state, as specified in the operation contract.
        /// Returns (`void`): no value.
        pub fn deinit(self: *Self) void {
            switch (self.*) {
                .store => outcomes.discardPayload(&self.store),
                .codec => outcomes.discardPayload(&self.codec),
                .invalid_claim => {},
            }
            self.* = undefined;
        }

        /// Duplicate this value; marked owning payloads are cloned, while ordinary
        /// borrowed fields retain their original lifetime.
        /// Parameters:
        /// - `self: *const Self`: Borrowed receiver; the caller keeps the referenced object alive through this call, and this pointer cannot mutate it.
        /// Returns (`error{OutOfMemory}!Self`): copied value on success; `OutOfMemory` if owned storage could not be cloned. The source remains valid.
        pub fn clone(self: *const Self) error{OutOfMemory}!Self {
            return switch (self.*) {
                .store => |value| .{ .store = try outcomes.clonePayload(value) },
                .codec => |value| .{ .codec = try outcomes.clonePayload(value) },
                .invalid_claim => .invalid_claim,
            };
        }
    };
}

/// Number of processed messages and reason a bounded processing batch stopped.
pub const BatchProgress = struct {
    completed: usize,
    stopped: enum { drained, ownership_lost, stale_claim, uncertain },
};

/// Claim at most the caller's policy limit, run each accepted request, and
/// stop at a fenced or uncertain completion. The claimed page is retained by
/// structured acquisition until every handler and store operation has joined.
/// Use `serveClaims` when a caller wants bounded parallel execution of a page.
///
/// Parameters:
/// - `A: comptime type`: Value type produced by a successful computation.
/// - `E: comptime type`: Expected application-failure type; defects and interruption remain separate outcomes.
/// - `R: comptime type`: Caller-defined environment type that supplies dependencies and runtime capabilities when work executes.
/// - `ProviderError: comptime type`: Failure type reported by the selected provider and retained in the typed error channel.
/// - `CodecError: comptime type`: Failure type returned by the selected encoder or decoder.
/// - `guarantee: comptime store_module.Guarantee`: Compile-time volatility or recoverability promised by this provider; durable compositions check it before compiling.
/// - `select_store: comptime fn (*const R) *const store_module.MessageStore(R, ProviderError, guarantee)`: Compile-time typed selector from the current environment; its result must
///   remain valid through use.
/// - `select_address: comptime fn (*const R) types.EntityAddress`: Compile-time typed selector from the current environment; its result must
///   remain valid through use.
/// - `select_owner: comptime fn (*const R) types.Ownership`: Compile-time typed selector from the current environment; its result must
///   remain valid through use.
/// - `select_policy: comptime fn (*const R) store_module.ClaimPolicy`: Compile-time typed selector from the current environment; its result must
///   remain valid through use.
/// - `handler: comptime fn (*const store_module.ClaimedMessage, *const R) effects.Effect(A, E, R)`: Compile-time typed callback; its signature is checked at comptime where static.
/// - `encode_exit: comptime fn (*const outcomes.Exit(A, E), *const R) outcomes.Exit(outcomes.OwnedSlice(u8), CodecError)`: Compile-time typed function selected at comptime; no runtime callback lookup
///   is required.
/// Returns (`effects.Effect(BatchProgress, Error(store_module.MessageStore(R, ProviderError, guarantee).Failure, CodecError), R)`): progress after claiming and processing a bounded batch under a valid ownership lease.
pub fn claimAndServe(
    comptime A: type,
    comptime E: type,
    comptime R: type,
    comptime ProviderError: type,
    comptime CodecError: type,
    comptime guarantee: store_module.Guarantee,
    comptime select_store: fn (*const R) *const store_module.MessageStore(R, ProviderError, guarantee),
    comptime select_address: fn (*const R) types.EntityAddress,
    comptime select_owner: fn (*const R) types.Ownership,
    comptime select_policy: fn (*const R) store_module.ClaimPolicy,
    comptime handler: fn (*const store_module.ClaimedMessage, *const R) effects.Effect(A, E, R),
    comptime encode_exit: fn (*const outcomes.Exit(A, E), *const R) outcomes.Exit(outcomes.OwnedSlice(u8), CodecError),
) effects.Effect(BatchProgress, Error(store_module.MessageStore(R, ProviderError, guarantee).Failure, CodecError), R) {
    const Store = store_module.MessageStore(R, ProviderError, guarantee);
    const Failure = Error(Store.Failure, CodecError);
    const Out = effects.Effect(BatchProgress, Failure, R);
    const Unit = effects.Effect(void, Failure, R);
    const Adapter = struct {
        fn storeError(problem: Store.Failure) Failure {
            return .{ .store = problem };
        }

        fn step(items: []const store_module.ClaimedMessage, index: usize, env: *const R) Out {
            if (index == items.len) return Out.succeed(.{ .completed = index, .stopped = .drained });
            const Position = struct { items: []const store_module.ClaimedMessage, index: usize };
            var serving = serveAt(A, E, R, ProviderError, CodecError, guarantee, select_store, handler, encode_exit, &items[index], env);
            return serving.flatMapCapturedOwned(env, BatchProgress, Position{ .items = items, .index = index }, struct {
                fn next(position: *const Position, completion: store_module.Completion, supplied: *const R) Out {
                    return switch (completion) {
                        .committed, .already_committed => step(position.items, position.index + 1, supplied),
                        .stale_claim => Out.succeed(.{ .completed = position.index, .stopped = .stale_claim }),
                        .possibly_committed => Out.succeed(.{ .completed = position.index, .stopped = .uncertain }),
                    };
                }
            }.next);
        }

        fn use(result: store_module.ClaimResult, env: *const R) Out {
            return switch (result) {
                .claimed => |batch| step(batch.items, 0, env),
                .none_available => Out.succeed(.{ .completed = 0, .stopped = .drained }),
                .ownership_lost => Out.succeed(.{ .completed = 0, .stopped = .ownership_lost }),
            };
        }

        fn release(result: store_module.ClaimResult, _: outcomes.PrimaryOutcome(Failure)) Unit {
            var owned = result;
            owned.deinit();
            return Unit.succeed({});
        }
    };
    const acquire = comptime Store.claim(select_store, select_address, select_owner, select_policy).mapError(Adapter.storeError);
    return acquire.acquireRelease(Adapter.use, Adapter.release);
}

/// Run a typed handler and save its full Exit under the claim's ownership
/// fence. A stale or uncertain completion remains an explicit store result.
/// The claim selected from R must remain alive until this Effect completes.
///
/// Parameters:
/// - `A: comptime type`: Value type produced by a successful computation.
/// - `E: comptime type`: Expected application-failure type; defects and interruption remain separate outcomes.
/// - `R: comptime type`: Caller-defined environment type that supplies dependencies and runtime capabilities when work executes.
/// - `ProviderError: comptime type`: Failure type reported by the selected provider and retained in the typed error channel.
/// - `CodecError: comptime type`: Failure type returned by the selected encoder or decoder.
/// - `guarantee: comptime store_module.Guarantee`: Compile-time volatility or recoverability promised by this provider; durable compositions check it before compiling.
/// - `select_store: comptime fn (*const R) *const store_module.MessageStore(R, ProviderError, guarantee)`: Compile-time typed selector from the current environment; its result must
///   remain valid through use.
/// - `select_claim: comptime fn (*const R) *const store_module.ClaimedMessage`: Compile-time typed selector from the current environment; its result must
///   remain valid through use.
/// - `handler: comptime fn (*const store_module.ClaimedMessage, *const R) effects.Effect(A, E, R)`: Compile-time typed callback; its signature is checked at comptime where static.
/// - `encode_exit: comptime fn (*const outcomes.Exit(A, E), *const R) outcomes.Exit(outcomes.OwnedSlice(u8), CodecError)`: Compile-time typed function selected at comptime; no runtime callback lookup
///   is required.
/// Returns (`effects.Effect(store_module.Completion, Error(store_module.MessageStore(R, ProviderError, guarantee).Failure, CodecError), R)`): result of handling one claimed message and committing its reply under the claim fence.
pub fn serveClaim(
    comptime A: type,
    comptime E: type,
    comptime R: type,
    comptime ProviderError: type,
    comptime CodecError: type,
    comptime guarantee: store_module.Guarantee,
    comptime select_store: fn (*const R) *const store_module.MessageStore(R, ProviderError, guarantee),
    comptime select_claim: fn (*const R) *const store_module.ClaimedMessage,
    comptime handler: fn (*const store_module.ClaimedMessage, *const R) effects.Effect(A, E, R),
    comptime encode_exit: fn (*const outcomes.Exit(A, E), *const R) outcomes.Exit(outcomes.OwnedSlice(u8), CodecError),
) effects.Effect(store_module.Completion, Error(store_module.MessageStore(R, ProviderError, guarantee).Failure, CodecError), R) {
    const Out = effects.Effect(store_module.Completion, Error(store_module.MessageStore(R, ProviderError, guarantee).Failure, CodecError), R);
    return Out.deferEffect(struct {
        fn start(env: *const R) Out {
            return serveAt(A, E, R, ProviderError, CodecError, guarantee, select_store, handler, encode_exit, select_claim(env), env);
        }
    }.start);
}

/// The caller retains the claimed batch and pointer array until the returned
/// Effect and all its children have joined. Concurrency is supplied by the
/// caller and admitted through Effect's selected execution capabilities.
/// Each output corresponds to the same input position, including stale and
/// uncertain fenced completions.
///
/// Parameters:
/// - `A: comptime type`: Value type produced by a successful computation.
/// - `E: comptime type`: Expected application-failure type; defects and interruption remain separate outcomes.
/// - `R: comptime type`: Caller-defined environment type that supplies dependencies and runtime capabilities when work executes.
/// - `ProviderError: comptime type`: Failure type reported by the selected provider and retained in the typed error channel.
/// - `CodecError: comptime type`: Failure type returned by the selected encoder or decoder.
/// - `guarantee: comptime store_module.Guarantee`: Compile-time volatility or recoverability promised by this provider; durable compositions check it before compiling.
/// - `concurrency: usize`: Maximum number of operations permitted to run at once.
/// - `claims: []const *const store_module.ClaimedMessage`: Borrowed claims processed together in this batch.
/// - `select_store: comptime fn (*const R) *const store_module.MessageStore(R, ProviderError, guarantee)`: Compile-time typed selector from the current environment; its result must
///   remain valid through use.
/// - `handler: comptime fn (*const store_module.ClaimedMessage, *const R) effects.Effect(A, E, R)`: Compile-time typed callback; its signature is checked at comptime where static.
/// - `encode_exit: comptime fn (*const outcomes.Exit(A, E), *const R) outcomes.Exit(outcomes.OwnedSlice(u8), CodecError)`: Compile-time typed function selected at comptime; no runtime callback lookup
///   is required.
/// Returns (`effects.Effect(outcomes.OwnedSlice(store_module.Completion), Error(store_module.MessageStore(R, ProviderError, guarantee).Failure, CodecError), R)`): progress after serving the supplied claimed messages in order.
pub fn serveClaims(
    comptime A: type,
    comptime E: type,
    comptime R: type,
    comptime ProviderError: type,
    comptime CodecError: type,
    comptime guarantee: store_module.Guarantee,
    concurrency: usize,
    claims: []const *const store_module.ClaimedMessage,
    comptime select_store: fn (*const R) *const store_module.MessageStore(R, ProviderError, guarantee),
    comptime handler: fn (*const store_module.ClaimedMessage, *const R) effects.Effect(A, E, R),
    comptime encode_exit: fn (*const outcomes.Exit(A, E), *const R) outcomes.Exit(outcomes.OwnedSlice(u8), CodecError),
) effects.Effect(outcomes.OwnedSlice(store_module.Completion), Error(store_module.MessageStore(R, ProviderError, guarantee).Failure, CodecError), R) {
    const Failure = Error(store_module.MessageStore(R, ProviderError, guarantee).Failure, CodecError);
    const One = effects.Effect(store_module.Completion, Failure, R);
    return One.forEachConcurrent(*const store_module.ClaimedMessage, concurrency, claims, struct {
        fn run(claim: *const store_module.ClaimedMessage) One {
            return One.deferBorrowed(store_module.ClaimedMessage, claim, struct {
                fn start(selected: *const store_module.ClaimedMessage, env: *const R) One {
                    return serveAt(A, E, R, ProviderError, CodecError, guarantee, select_store, handler, encode_exit, selected, env);
                }
            }.start);
        }
    }.run);
}

fn serveAt(
    comptime A: type,
    comptime E: type,
    comptime R: type,
    comptime ProviderError: type,
    comptime CodecError: type,
    comptime guarantee: store_module.Guarantee,
    comptime select_store: fn (*const R) *const store_module.MessageStore(R, ProviderError, guarantee),
    comptime handler: fn (*const store_module.ClaimedMessage, *const R) effects.Effect(A, E, R),
    comptime encode_exit: fn (*const outcomes.Exit(A, E), *const R) outcomes.Exit(outcomes.OwnedSlice(u8), CodecError),
    selected_claim: *const store_module.ClaimedMessage,
    initial_env: *const R,
) effects.Effect(store_module.Completion, Error(store_module.MessageStore(R, ProviderError, guarantee).Failure, CodecError), R) {
    const Store = store_module.MessageStore(R, ProviderError, guarantee);
    const Failure = Error(Store.Failure, CodecError);
    const Out = effects.Effect(store_module.Completion, Failure, R);
    const Encoded = outcomes.OwnedSlice(u8);
    const Owner = struct {
        /// Ownership marker read by `Exit`/`Result` cleanup helpers; this payload implements `deinit`
        /// and must be released after use.
        pub const effect_owned_payload = true;
        claim: *const store_module.ClaimedMessage,
        bytes: Encoded,

        /// Release resources owned by this value.
        /// Parameters:
        /// - `self: *@This()`: Mutable borrowed receiver; this method may change or invalidate its state, as specified in the operation contract.
        /// Returns (`void`): no value.
        pub fn deinit(self: *@This()) void {
            self.bytes.deinit();
            self.* = undefined;
        }

        /// Duplicate this value; marked owning payloads are cloned, while ordinary
        /// borrowed fields retain their original lifetime.
        /// Parameters:
        /// - `self: *const @This()`: Borrowed receiver; the caller keeps the referenced object alive through this call, and this pointer cannot mutate it.
        /// Returns (`error{OutOfMemory}!@This()`): copied value on success; `OutOfMemory` if owned storage could not be cloned. The source remains valid.
        pub fn clone(self: *const @This()) error{OutOfMemory}!@This() {
            return .{ .claim = self.claim, .bytes = try self.bytes.clone() };
        }
    };
    const Adapter = struct {
        fn storeError(problem: Store.Failure) Failure {
            return .{ .store = problem };
        }
        fn codecError(problem: CodecError) Failure {
            return .{ .codec = problem };
        }
        fn impossible(_: void) Failure {
            unreachable;
        }

        fn committed(_: *const Owner, value: store_module.Completion, env: *const R) Out {
            return Out.fromOwnedSuccess(env, value);
        }

        fn handled(claim: *const *const store_module.ClaimedMessage, result: outcomes.Exit(A, E), env: *const R) Out {
            var owned = result;
            const encoded = encode_exit(&owned, env);
            owned.deinit();
            const bytes = switch (encoded) {
                .success => |value| value,
                else => return Out.fromOwnedOutcome(env, outcomes.mapError(store_module.Completion, CodecError, Failure, effects.recastFailureExit(store_module.Completion, CodecError, encoded), codecError)),
            };
            const store = select_store(env);
            const capture: Owner = .{ .claim = claim.*, .bytes = bytes };
            var completing = store.vtable.complete(store.userdata, env, claim.*.token(), bytes.items);
            var mapped = completing.mapErrorOwned(env, storeError);
            return mapped.flatMapCapturedOwned(env, store_module.Completion, capture, committed);
        }
    };
    const token = selected_claim.token();
    if ((types.Address{ .group = token.address.group, .entity_key = token.address.entity_key, .request_key = token.request_key }).validate() == .err or
        token.owner_id.len == 0 or token.generation == 0 or token.delivery_attempt == 0 or
        selected_claim.definition_version == 0)
        return Out.fromOwnedOutcome(initial_env, .{ .fail = .invalid_claim });
    var running = handler(selected_claim, initial_env);
    var settled = running.materializeOwned(initial_env);
    var aligned = settled.mapErrorOwned(initial_env, Adapter.impossible);
    return aligned.flatMapCapturedOwned(initial_env, store_module.Completion, selected_claim, Adapter.handled);
}
