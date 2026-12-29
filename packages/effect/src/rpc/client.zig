//! Transport-independent typed unary RPC client. The application supplies
//! session, correlation registry, policy, metadata, and execution through R.
const std = @import("std");
const outcomes = @import("../core/outcome.zig");
const effects = @import("../core/effect.zig");
const diagnostics = @import("../runtime/diagnostics.zig");
const envelope = @import("envelope.zig");
const framing = @import("framing.zig");
const transport = @import("session.zig");
const registry_module = @import("internal/session.zig");
const defect_wire = @import("internal/defect_wire.zig");
const protocol = @import("protocol.zig");
const errors = @import("rpc_error.zig");
const wire = @import("wire_codec.zig");
const Issue = @import("../schema/schema_issue.zig").Issue;

/// Specialize a typed rpc client from its definition.
/// Parameters:
/// - `operation: comptime anytype`: Compile-time statically inferred input checked when this operation is
///   instantiated.
/// - `R: comptime type`: Caller-defined environment type that supplies dependencies and runtime capabilities when work executes.
/// - `ProviderError: comptime type`: Failure type reported by the selected provider and retained in the typed error channel.
/// - `MiddlewareError: comptime type`: Compile-time typed failure introduced by middleware.
/// - `request_wire: comptime wire.WireCodec(@TypeOf(operation).Request, R)`: Wire codec for the operation’s request type and environment.
/// - `success_wire: comptime wire.WireCodec(@TypeOf(operation).Success, R)`: Wire codec for the operation’s success channel.
/// - `failure_wire: comptime wire.WireCodec(@TypeOf(operation).DomainError, R)`: Wire codec for the operation’s typed failure channel.
/// - `select_session: comptime fn (*const R) *const transport.Session(R, ProviderError)`: Compile-time typed selector from the current environment; its result must
///   remain valid through use.
/// - `select_registry: comptime fn (*const R) *registry_module.Registry(R)`: Compile-time typed selector from the current environment; its result must
///   remain valid through use.
/// - `select_policy: comptime fn (*const R) transport.Policy`: Compile-time typed selector from the current environment; its result must
///   remain valid through use.
/// - `select_correlation: comptime fn (*const R, *const @TypeOf(operation).Request) envelope.Correlation`: Compile-time typed selector from the current environment; its result
///   must remain valid through use.
/// - `select_metadata: comptime fn (*const R, *const @TypeOf(operation).Request) []const envelope.View.Entry`: Compile-time typed selector from the current environment; its result must
///   remain valid through use.
/// Returns (`type`): typed unary RPC client derived from a completed operation.
pub fn UnaryClient(
    comptime operation: anytype,
    comptime R: type,
    comptime ProviderError: type,
    comptime MiddlewareError: type,
    comptime request_wire: wire.WireCodec(@TypeOf(operation).Request, R),
    comptime success_wire: wire.WireCodec(@TypeOf(operation).Success, R),
    comptime failure_wire: wire.WireCodec(@TypeOf(operation).DomainError, R),
    comptime select_session: fn (*const R) *const transport.Session(R, ProviderError),
    comptime select_registry: fn (*const R) *registry_module.Registry(R),
    comptime select_policy: fn (*const R) transport.Policy,
    comptime select_correlation: fn (*const R, *const @TypeOf(operation).Request) envelope.Correlation,
    comptime select_metadata: fn (*const R, *const @TypeOf(operation).Request) []const envelope.View.Entry,
) type {
    const Op = @TypeOf(operation);
    comptime {
        if (!@hasDecl(Op, "Success") or !@hasDecl(Op, "DomainError"))
            @compileError("UnaryClient requires a unary RPC operation");
        if (@hasField(R, "allocator"))
            @compileError(diagnostics.allocator_removed);
        if (!effects.hasMemoryCapability(R))
            @compileError(diagnostics.memory_field);
        if (!@hasField(R, "io"))
            @compileError(diagnostics.io_field);
    }
    return struct {
        const Self = @This();
        /// Typed request payload or request record for this operation.
        pub const Request = Op.Request;
        /// Value type carried by the successful channel.
        pub const Success = Op.Success;
        /// Domain-specific error type carried by the operation.
        pub const DomainError = Op.DomainError;
        /// Typed session error variant or error channel described by `transport.Error(ProviderError)`.
        pub const SessionError = transport.Error(ProviderError);
        /// Typed failure channel combining domain and provider errors.
        pub const Failure = errors.Error(DomainError, MiddlewareError, SessionError);
        /// Lazy Effect for result; success, error, and environment types are fixed by
        /// `effects.Effect(Success, Failure, R)`.
        pub const Result = effects.Effect(Success, Failure, R);
        const Registry = registry_module.Registry(R);
        const Pending = Registry.Pending;
        const Bytes = outcomes.OwnedSlice(u8);
        const Lease = struct { pending: *Pending, registry: *Registry, request: *const Request, policy: transport.Policy };
        const SendCapture = struct {
            /// Ownership marker read by `Exit`/`Result` cleanup helpers; this payload implements
            /// `deinit` and must be released after use.
            pub const effect_owned_payload = true;
            lease: Lease,
            frame: Bytes,

            /// Release resources owned by this value.
            /// Parameters:
            /// - `self: *@This()`: Mutable borrowed receiver; this method may change or invalidate its state, as specified in the operation contract.
            /// Returns (`void`): no value.
            pub fn deinit(self: *@This()) void {
                self.frame.deinit();
                self.* = undefined;
            }

            /// Duplicate this value; marked owning payloads are cloned, while ordinary
            /// borrowed fields retain their original lifetime.
            /// Parameters:
            /// - `self: *const @This()`: Borrowed receiver; the caller keeps the referenced object alive through this call, and this pointer cannot mutate it.
            /// Returns (`error{OutOfMemory}!@This()`): copied value on success; `OutOfMemory` if owned storage could not be cloned. The source remains valid.
            pub fn clone(self: *const @This()) error{OutOfMemory}!@This() {
                return .{ .lease = self.lease, .frame = try self.frame.clone() };
            }
        };
        const ReplyOwner = struct {
            /// Ownership marker read by `Exit`/`Result` cleanup helpers; this payload implements
            /// `deinit` and must be released after use.
            pub const effect_owned_payload = true;
            value: *envelope.Envelope,
            allocator: std.mem.Allocator,

            /// Release resources owned by this value.
            /// Parameters:
            /// - `self: *@This()`: Mutable borrowed receiver; this method may change or invalidate its state, as specified in the operation contract.
            /// Returns (`void`): no value.
            pub fn deinit(self: *@This()) void {
                self.value.deinit();
                self.allocator.destroy(self.value);
                self.* = undefined;
            }

            /// Duplicate this value; marked owning payloads are cloned, while ordinary
            /// borrowed fields retain their original lifetime.
            /// Parameters:
            /// - `self: *const @This()`: Borrowed receiver; the caller keeps the referenced object alive through this call, and this pointer cannot mutate it.
            /// Returns (`error{OutOfMemory}!@This()`): copied value on success; `OutOfMemory` if owned storage could not be cloned. The source remains valid.
            pub fn clone(self: *const @This()) error{OutOfMemory}!@This() {
                const target = try self.allocator.create(envelope.Envelope);
                errdefer self.allocator.destroy(target);
                target.* = try self.value.clone();
                return .{ .value = target, .allocator = self.allocator };
            }
        };

        fn serialization(problem: Issue) Failure {
            return .{ .serialization = problem };
        }

        fn sessionFailure(problem: SessionError) Failure {
            return .{ .session = problem };
        }

        fn protocolFailure(problem: errors.Protocol) Failure {
            return .{ .protocol = problem };
        }

        fn registryFailure(problem: registry_module.Error) Failure {
            return switch (problem) {
                .closed => .{ .session = .disconnected },
                .capacity_exhausted => .{ .session = .capacity_exhausted },
                .correlation_conflict => .{ .protocol = .correlation_conflict },
                .unexpected_response => .{ .protocol = .malformed_envelope },
            };
        }

        fn frameRequest(env: *const R, lease: Lease, payload: []const u8) outcomes.Exit(Bytes, Failure) {
            const alloc = effects.resolveWorkAllocator(R, env, .{}) orelse
                return .{ .die = outcomes.Defect.out_of_memory(diagnostics.missing_runtime_storage) };
            const application = select_metadata(env, lease.request);
            const idempotency = switch (operation.key(lease.request)) {
                .ok => |key| key,
                .err => |problem| return .{ .fail = .{ .protocol = problem } },
            };
            for (application) |entry| {
                if (std.mem.eql(u8, entry.key, protocol.idempotency_metadata_key))
                    return .{ .fail = .{ .protocol = .malformed_envelope } };
            }
            var metadata: ?[]envelope.View.Entry = null;
            defer if (metadata) |items| alloc.free(items);
            const entries: []const envelope.View.Entry = if (idempotency) |key| blk: {
                const count = std.math.add(usize, application.len, 1) catch
                    return .{ .fail = .{ .protocol = .frame_too_large } };
                const items = alloc.alloc(envelope.View.Entry, count) catch
                    return .{ .die = outcomes.Defect.out_of_memory(diagnostics.allocation_failed) };
                std.mem.copyForwards(envelope.View.Entry, items[0..application.len], application);
                items[application.len] = .{ .key = protocol.idempotency_metadata_key, .value = key };
                metadata = items;
                break :blk items;
            } else application;
            const view: envelope.View = .{
                .version = operation.version,
                .kind = .request,
                .correlation = lease.pending.correlation,
                .operation = operation.name,
                .metadata = entries,
                .payload = payload,
            };
            const encoded = envelope.encode(alloc, view, lease.policy.envelope_limits);
            var bytes = switch (encoded) {
                .success => |value| value,
                .fail => |problem| return .{ .fail = .{ .protocol = problem } },
                else => return outcomes.mapError(Failure, outcomes.castFailure(Bytes, encoded), alloc, protocolFailure),
            };
            defer bytes.deinit();
            const framed = framing.encodeOne(alloc, bytes.items, lease.policy.frame_limits);
            return switch (framed) {
                .success => |value| .{ .success = value },
                .fail => |problem| .{ .fail = .{ .protocol = problem } },
                else => outcomes.mapError(Failure, outcomes.castFailure(Bytes, framed), alloc, protocolFailure),
            };
        }

        fn decodeReply(reply: envelope.Envelope, env: *const R) Result {
            var owned = reply;
            const alloc = effects.resolveWorkAllocator(R, env, .{}) orelse {
                owned.deinit();
                return Result.die(outcomes.Defect.out_of_memory(diagnostics.missing_runtime_storage));
            };
            switch (owned.kind) {
                .response_defect => {
                    const decoded = defect_wire.decode(alloc, owned.payload.items);
                    owned.deinit();
                    return switch (decoded) {
                        .success => |value| Result.fromOwnedOutcome(env, .{ .fail = .{ .remote_defect = value } }),
                        .fail => |problem| Result.fromOwnedOutcome(env, .{ .fail = .{ .protocol = problem } }),
                        else => Result.fromOwnedOutcome(env, outcomes.mapError(Failure, outcomes.castFailure(Success, decoded), alloc, protocolFailure)),
                    };
                },
                .response_interrupted => {
                    owned.deinit();
                    return Result.fromOwnedOutcome(env, .{ .fail = .remote_interrupted });
                },
                .response, .response_failure => {},
                else => {
                    owned.deinit();
                    return Result.fromOwnedOutcome(env, .{ .fail = .{ .protocol = .malformed_envelope } });
                },
            }
            const holder = alloc.create(envelope.Envelope) catch {
                owned.deinit();
                return Result.die(outcomes.Defect.out_of_memory(diagnostics.allocation_failed));
            };
            holder.* = owned;
            const capture: ReplyOwner = .{ .value = holder, .allocator = alloc };
            if (holder.kind == .response) {
                var decoded = success_wire.decode(&holder.payload);
                var mapped = decoded.mapErrorOwned(env, serialization);
                return mapped.flatMapCapturedOwned(env, Success, capture, struct {
                    fn done(_: *const ReplyOwner, value: Success, supplied: *const R) Result {
                        return Result.fromOwnedSuccess(supplied, value);
                    }
                }.done);
            }
            var decoded = failure_wire.decode(&holder.payload);
            var mapped = decoded.mapErrorOwned(env, serialization);
            return mapped.flatMapCapturedOwned(env, Success, capture, struct {
                fn done(_: *const ReplyOwner, value: DomainError, supplied: *const R) Result {
                    return Result.fromOwnedOutcome(supplied, .{ .fail = .{ .domain = value } });
                }
            }.done);
        }

        fn awaitReply(lease: Lease, env: *const R) Result {
            var awaited = lease.pending.awaitResponse();
            var mapped = awaited.mapErrorOwned(env, registryFailure);
            return mapped.flatMapOwned(env, decodeReply);
        }

        fn afterSend(capture: *const SendCapture, _: transport.SendAcknowledgement, env: *const R) Result {
            return awaitReply(capture.lease, env);
        }

        fn afterEncode(lease: *const Lease, payload: Bytes, env: *const R) Result {
            var owned = payload;
            defer owned.deinit();
            const framed = frameRequest(env, lease.*, owned.items);
            const frame = switch (framed) {
                .success => |value| value,
                else => return Result.fromOwnedOutcome(env, outcomes.castFailure(Success, framed)),
            };
            const session = select_session(env);
            var sent = session.vtable.send(session.userdata, env, frame.items);
            var mapped = sent.mapErrorOwned(env, sessionFailure);
            return mapped.flatMapCapturedOwned(env, Success, SendCapture{ .lease = lease.*, .frame = frame }, afterSend);
        }

        fn use(lease: Lease, env: *const R) Result {
            var encoded = request_wire.encode(lease.request);
            var mapped = encoded.mapErrorOwned(env, serialization);
            return mapped.flatMapCapturedOwned(env, Success, lease, afterEncode);
        }

        fn release(lease: Lease, _: outcomes.PrimaryOutcome(Failure), _: *const R) effects.Effect(void, Failure, R) {
            lease.registry.unregister(lease.pending);
            return effects.Effect(void, Failure, R).succeed({});
        }

        /// The selected request remains borrowed until this Effect joins.
        /// Registration precedes encoding so an early response is not orphaned.
        ///
        /// Parameters:
        /// - `select_request: comptime fn (*const R) *const Request`: Compile-time typed selector from the current environment; its
        ///   result must remain valid through use.
        /// Returns (`Result`): The typed operation result or description selected by this API.
        pub fn call(comptime select_request: fn (*const R) *const Request) Result {
            const Acquire = effects.Effect(Lease, Failure, R);
            const acquisition = Acquire.fromOutcome(struct {
                fn register(env: *const R) outcomes.Exit(Lease, Failure) {
                    const policy = select_policy(env);
                    if (!policy.valid()) return .{ .fail = .{ .session = .invalid_configuration } };
                    const request = select_request(env);
                    const registry = select_registry(env);
                    const correlation = select_correlation(env, request);
                    const registered = registry.register(correlation, operation.name, operation.version);
                    return switch (registered) {
                        .success => |pending| .{ .success = .{ .pending = pending, .registry = registry, .request = request, .policy = policy } },
                        .fail => |problem| .{ .fail = registryFailure(problem) },
                        else => blk: {
                            const alloc = effects.resolveWorkAllocator(R, env, .{}) orelse
                                break :blk .{ .die = outcomes.Defect.out_of_memory(diagnostics.missing_runtime_storage) };
                            break :blk outcomes.mapError(Failure, outcomes.castFailure(Lease, registered), alloc, registryFailure);
                        },
                    };
                }
            }.register);
            return acquisition.acquireRelease(use, release);
        }
    };
}
