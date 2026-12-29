//! Scoped local atom state with an atomic value/subscription boundary.
//! Invalidation follows successful publication; a failed notification is
//! visible as a committed write requiring generation-based reconciliation.
const std = @import("std");
const outcomes = @import("../core/outcome.zig");
const effects = @import("../core/effect.zig");
const rt = @import("../runtime/state.zig");
const diagnostics = @import("../runtime/diagnostics.zig");
const io_types = @import("../io/types.zig");
const keys = @import("../services/primary_key.zig");
const pubsub = @import("../primitives/pubsub.zig");
const subscription_ref = @import("../primitives/refs.zig");
const atom_registry = @import("atom_registry.zig");

/// Typed atom-reference failure during write and notification operations.
pub const Error = union(enum) {
    invalid_key,
    publication: pubsub.PubSubError,
};

/// Typed reason a committed atom update could not notify observers.
pub const InvalidationFailure = union(enum) {
    error_value: atom_registry.Error,
    defect: outcomes.Defect,
    interrupted,
    unchanged,
};

/// Atom write result distinguishing committed delivery from notification loss.
pub const Write = union(enum) {
    committed: u64,
    committed_notification_lost: u64,
    committed_without_invalidation: InvalidationFailure,
};

/// Specialize a reactive atom reference by value type and consumer-chosen `domain`.
/// Parameters:
/// - `T: comptime type`: Value type stored or transported by the returned component.
/// - `domain: comptime io_types.IoDomainId`: Consumer-selected I/O domain tag.
/// Returns (`type`): reactive reference bound to an atom definition and registry.
pub fn AtomRef(comptime T: type, comptime domain: io_types.IoDomainId) type {
    const RegistryType = atom_registry.Registry(domain);
    return struct {
        const Self = @This();
        pub const io_domain: io_types.IoDomainId = domain;
        const Ref = subscription_ref.SubscriptionRef(T, domain);
        /// Subscription handle type emitted by this reference.
        pub const Subscription = Ref.Subscription;

        allocator: std.mem.Allocator,
        values: Ref,
        registry: *RegistryType,
        key: outcomes.OwnedSlice(u8),

        /// Initialize an `AtomRef` using an explicit regional `allocator` and `io`.
        pub fn initWithAllocator(
            allocator: std.mem.Allocator,
            io: std.Io,
            registry: *RegistryType,
            key: []const u8,
            initial: T,
            capacity: usize,
            max_subscribers: usize,
        ) outcomes.Exit(Self, Error) {
            if (keys.inspectEncoded(key) == .err) return .{ .fail = .invalid_key };
            const owned_key = allocator.dupe(u8, key) catch
                return .{ .die = outcomes.Defect.out_of_memory(diagnostics.allocation_failed) };
            const values = Ref.prepare(allocator, io, initial, capacity, max_subscribers, .drop_oldest) catch |err| {
                allocator.free(owned_key);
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
            return .{ .success = .{
                .allocator = allocator,
                .values = values,
                .registry = registry,
                .key = .{ .items = owned_key, .allocator = allocator },
            } };
        }

        /// `initial` is moved into the subscription ref. The key is copied into
        /// sealed `R.memory`'s work allocator.
        ///
        /// Parameters:
        /// - `env: anytype`: Borrowed caller environment supplying sealed `memory`, `io`, and selected
        ///   capabilities.
        /// - `registry: *RegistryType`: Caller-supplied capability or scoped state; no concrete backend is
        ///   selected here.
        /// - `key: []const u8`: Stable identity used for matching, deduplication, or replay.
        /// - `initial: T`: Initial atom value, owned by the created reference.
        /// - `capacity: usize`: buffer capacity for atom change notifications.
        /// - `max_subscribers: usize`: maximum concurrent subscriptions.
        /// Returns (`outcomes.Exit(Self, Error)`): Carries `Self` on `.success` or `Error` on `.fail`; `.die`, `.interrupt`, and `.cleanup` preserve other terminal causes.
        pub fn init(
            env: anytype,
            registry: *RegistryType,
            key: []const u8,
            initial: T,
            capacity: usize,
            max_subscribers: usize,
        ) outcomes.Exit(Self, Error) {
            const R = @typeInfo(@TypeOf(env)).pointer.child;
            comptime {
                effects.requireWorkMemory(R, "AtomRef.init");
                if (!@hasField(R, "io"))
                    @compileError("AtomRef requires caller io in R");
            }
            const svcs = rt.services(R, env);
            const allocator = effects.resolveWorkAllocator(R, env, svcs) orelse
                return .{ .die = outcomes.Defect.init(.invalid_configuration, diagnostics.missing_runtime_storage) };
            const io = svcs.io orelse
                return .{ .die = outcomes.Defect.init(.provider_unavailable, diagnostics.provider_unavailable) };
            return initWithAllocator(allocator, io, registry, key, initial, capacity, max_subscribers);
        }

        /// Look up the selected value.
        /// Parameters:
        /// - `self: *Self`: Mutable borrowed receiver; this method may change or invalidate its state, as specified in the operation contract.
        /// Returns (`outcomes.Exit(T, Error)`): Carries `T` on `.success` or `Error` on `.fail`; `.die`, `.interrupt`, and `.cleanup` preserve other terminal causes.
        pub fn get(self: *Self) outcomes.Exit(T, Error) {
            if (comptime outcomes.ownsPayload(T)) {
                const value = self.values.get() catch
                    return .{ .die = outcomes.Defect.out_of_memory(diagnostics.allocation_failed) };
                return .{ .success = value };
            }
            return .{ .success = self.values.get() };
        }

        /// Subscribe to committed atom value updates.
        pub fn subscribe(self: *Self) outcomes.Exit(Subscription, Error) {
            const sub = self.values.subscribe() catch |problem| return .{ .fail = .{ .publication = problem } };
            return .{ .success = sub };
        }

        /// Unsubscribe a previously opened subscription handle.
        pub fn unsubscribe(self: *Self, sub: Subscription) void {
            self.values.unsubscribe(sub);
        }

        /// Set the atom value immediately and publish the change.
        /// Parameters:
        /// - `self: *Self`: Mutable borrowed receiver; this method may change or invalidate its state, as specified in the operation contract.
        /// - `value: T`: new atom value committed before observer notification.
        /// Returns (`outcomes.Exit(Write, Error)`): Carries `Write` on `.success` or `Error` on `.fail`; `.die`, `.interrupt`, and `.cleanup` preserve other terminal causes.
        pub fn setNow(self: *Self, value: T) outcomes.Exit(Write, Error) {
            const published = self.values.set(value, null) catch |err| {
                return switch (err) {
                    error.Shutdown => .{ .fail = .{ .publication = error.Shutdown } },
                    error.Full => .{ .fail = .{ .publication = error.Full } },
                    error.Busy => .{ .fail = .{ .publication = error.Busy } },
                    error.InvalidCapacity => .{ .fail = .{ .publication = error.InvalidCapacity } },
                    error.InvalidSubscriber => .{ .fail = .{ .publication = error.InvalidSubscriber } },
                    error.Interrupted => .interrupted,
                    else => .{ .die = outcomes.Defect.out_of_memory(diagnostics.allocation_failed) },
                };
            };
            if (!published) return .{ .fail = .{ .publication = error.Full } };
            const changed = self.registry.invalidateBatch(&.{self.key.items});
            return switch (changed) {
                .success => |result| switch (result) {
                    .committed => |generation| .{ .success = .{ .committed = generation } },
                    .committed_notification_lost => |generation| .{ .success = .{ .committed_notification_lost = generation } },
                    .unchanged => .{ .success = .{ .committed_without_invalidation = .unchanged } },
                },
                .fail => |problem| .{ .success = .{ .committed_without_invalidation = .{ .error_value = problem } } },
                .die => |defect| .{ .success = .{ .committed_without_invalidation = .{ .defect = defect } } },
                .interrupted => .{ .success = .{ .committed_without_invalidation = .interrupted } },
                .finalization_failed => unreachable,
            };
        }

        /// Replace the current value.
        /// Parameters:
        /// - `R: comptime type`: Caller-defined environment type supplying the dependencies needed by this operation.
        /// - `select_ref: comptime fn (*const R) *Self`: Compile-time typed selector from the current environment; its result
        ///   must remain valid through use.
        /// - `select_value: comptime fn (*const R) T`: Compile-time typed selector from the current environment; its result
        ///   must remain valid through use.
        /// Returns (`effects.Effect(Write, Error, R)`): committed atom revision with explicit notification-delivery status.
        pub fn set(comptime R: type, comptime select_ref: fn (*const R) *Self, comptime select_value: fn (*const R) T) effects.Effect(Write, Error, R) {
            return effects.Effect(Write, Error, R).fromOutcome(struct {
                fn run(env: *const R) outcomes.Exit(Write, Error) {
                    return select_ref(env).setNow(select_value(env));
                }
            }.run);
        }

        /// Stop the capability and release its retained resources.
        /// Parameters:
        /// - `self: *Self`: Mutable borrowed receiver; this method may change or invalidate its state, as specified in the operation contract.
        /// Returns (`void`): no value.
        pub fn shutdown(self: *Self) void {
            self.values.close();
        }

        /// Release resources owned by this value.
        /// Parameters:
        /// - `self: *Self`: Mutable borrowed receiver; this method may change or invalidate its state, as specified in the operation contract.
        /// Returns (`void`): no value.
        pub fn deinit(self: *Self) void {
            self.values.deinit(self.allocator);
            self.key.deinit();
            self.* = undefined;
        }
    };
}
