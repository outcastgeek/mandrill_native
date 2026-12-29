//! Observe committed transactional versions and publish a registry-local
//! invalidation hint outside the transaction commit gate.
const outcomes = @import("../core/outcome.zig");
const effects = @import("../core/effect.zig");
const rt = @import("../runtime/state.zig");
const tx = @import("transaction.zig");
const tx_ref = @import("tx_subscription_ref.zig");
const tx_error = @import("transaction_error.zig");
const registry = @import("../reactivity/atom_registry.zig");

/// Typed cause of a transaction change notification or resynchronization.
pub const ObservationCause = union(enum) {
    failure: registry.Error,
    defect: outcomes.Defect,
    interrupted,
};

/// Specialize the typed transactional error channel from its compile-time error type.
/// Parameters:
/// - `T: comptime type`: Value type stored or transported by the returned component.
/// Returns (`type`): typed failure union for observing committed transaction changes.
pub fn Error(comptime T: type) type {
    return union(enum) {
        transaction: tx_error.Error(void),
        observation: struct { committed: tx.Observed(T), cause: ObservationCause },
    };
}

/// The committed version remains available even if local notification fails.
/// Repeating from the last observed version repairs a missed notification.
///
/// Parameters:
/// - `T: comptime type`: Value type stored or transported by the returned component.
/// - `R: comptime type`: Caller-defined environment type that supplies dependencies and runtime capabilities when work executes.
/// - `select_capture: comptime fn (*const R) *const tx_ref.SubscriptionRef(T).AwaitCapture`: Compile-time typed selector from the current environment; its result must
///   remain valid through use.
/// - `select_domain: comptime fn (*const R) *tx.Domain`: Compile-time typed selector from the current environment; its result must
///   remain valid through use.
/// - `select_registry: comptime fn (*const R) *registry.Registry`: Compile-time typed selector from the current environment; its result must
///   remain valid through use.
/// - `select_key: comptime fn (*const R) []const u8`: Compile-time typed selector from the current environment; its result must
///   remain valid through use.
/// Returns (`effects.Effect(tx.Observed(T), Error(T), R)`): observed committed revision followed by reactive invalidation.
pub fn awaitAndInvalidate(
    comptime T: type,
    comptime R: type,
    comptime select_capture: fn (*const R) *const tx_ref.SubscriptionRef(T).AwaitCapture,
    comptime select_domain: fn (*const R) *tx.Domain,
    comptime select_registry: anytype,
    comptime select_key: fn (*const R) []const u8,
) effects.Effect(tx.Observed(T), Error(T), R) {
    comptime _ = registry.domainOfSelector(R, select_registry, "transactional.observation.awaitAndInvalidate");
    const Observed = tx.Observed(T);
    const Out = effects.Effect(Observed, Error(T), R);
    const Adapter = struct {
        fn ready(env: *const R, _: Out.Value, active: *rt.State) outcomes.Exit(Observed, Error(T)) {
            var awaiting = tx_ref.SubscriptionRef(T).awaitAfter(R, select_capture(env), select_domain);
            defer awaiting.deinit();
            const awaited = awaiting.runWithState(env, active);
            const value: Observed = switch (awaited) {
                .success => |v| v,
                .fail => |problem| return .{ .fail = .{ .transaction = problem } },
                .die => |defect| return .{ .die = defect },
                .interrupted => return .interrupted,
                .finalization_failed => |fin| {
                    var abandoned = fin;
                    abandoned.deinit();
                    return .{ .die = outcomes.Defect.init(.invalid_configuration, "unexpected finalization failure awaiting transaction") };
                },
            };
            return switch (select_registry(env).invalidate(select_key(env))) {
                .success => .{ .success = value },
                .fail => |cause| .{ .fail = .{
                    .observation = .{ .committed = value, .cause = .{ .failure = cause } },
                } },
                .die => |defect| .{ .fail = .{
                    .observation = .{ .committed = value, .cause = .{ .defect = defect } },
                } },
                .interrupted => .{ .fail = .{
                    .observation = .{ .committed = value, .cause = .interrupted },
                } },
                .finalization_failed => unreachable,
            };
        }
    };
    return .{ .ready = Adapter.ready };
}
