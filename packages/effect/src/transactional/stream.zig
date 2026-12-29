//! A stream of committed transactional versions. The supplied version comes
//! from an atomic initial read; a commit between that read and this stream's
//! first pull is seen by the transactional retry boundary.
const std = @import("std");
const outcomes = @import("../core/outcome.zig");
const effects = @import("../core/effect.zig");
const core_stream = @import("../core/stream.zig");
const rt = @import("../runtime/state.zig");
const diagnostics = @import("../runtime/diagnostics.zig");
const tx = @import("transaction.zig");
const subscriptions = @import("tx_subscription_ref.zig");
const TxError = @import("transaction_error.zig").Error;

/// Stream committed changes after the selected revision.
/// Parameters:
/// - `T: comptime type`: Value type stored or transported by the returned component.
/// - `R: comptime type`: Caller-defined environment type that supplies dependencies and runtime capabilities when work executes.
/// - `select_capture: comptime fn (*const R) *const subscriptions.SubscriptionRef(T).AwaitCapture`: Compile-time typed selector from the current environment; its result must
///   remain valid through use.
/// - `select_domain: comptime fn (*const R) *tx.Domain`: Compile-time typed selector from the current environment; its result must
///   remain valid through use.
/// Returns (`core_stream.Stream(tx.Observed(T), TxError(void), R)`): A lazy typed Stream; the caller consumes it under its scope and handles terminal Exit.
pub fn changesAfter(
    comptime T: type,
    comptime R: type,
    comptime select_capture: fn (*const R) *const subscriptions.SubscriptionRef(T).AwaitCapture,
    comptime select_domain: fn (*const R) *tx.Domain,
) core_stream.Stream(tx.Observed(T), TxError(void), R) {
    const Observed = tx.Observed(T);
    const Failure = TxError(void);
    const ChunkType = core_stream.Chunk(Observed);
    const Reader = core_stream.StreamReader(Observed, Failure, R);
    const State = struct {
        allocator: std.mem.Allocator,
        io: std.Io,
        mutex: std.Io.Mutex = .init,
        reference: *subscriptions.SubscriptionRef(T),
        version: u64,
        refs: std.atomic.Value(usize) = .init(1),

        fn pull(raw: ?*anyopaque, env: *const R, active: *rt.State) outcomes.Exit(ChunkType, Failure) {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            while (true) {
                if (active.cancelled()) return .interrupted;
                self.mutex.lockUncancelable(self.io);
                const version = self.version;
                self.mutex.unlock(self.io);
                const capture: subscriptions.SubscriptionRef(T).AwaitCapture = .{
                    .reference = self.reference,
                    .version = version,
                };
                var awaiting = subscriptions.SubscriptionRef(T).awaitAfter(R, &capture, select_domain);
                defer awaiting.deinit();
                const awaited = awaiting.runWithState(env, active);
                switch (awaited) {
                    .success => |observed| {
                        self.mutex.lockUncancelable(self.io);
                        if (observed.version <= self.version) {
                            self.mutex.unlock(self.io);
                            continue;
                        }
                        self.version = observed.version;
                        self.mutex.unlock(self.io);
                        return .{ .success = .{ .inline_one = observed } };
                    },
                    else => return effects.recastFailureExit(ChunkType, Failure, awaited),
                }
            }
        }

        fn deinit(raw: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (self.refs.fetchSub(1, .acq_rel) == 1) {
                const allocator = self.allocator;
                self.* = undefined;
                allocator.destroy(self);
            }
        }

        fn clone(raw: ?*anyopaque) outcomes.CloneError!?*anyopaque {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            _ = self.refs.fetchAdd(1, .monotonic);
            return raw;
        }
    };
    const Adapter = struct {
        fn open(_: ?*const anyopaque, env: *const R, active: *rt.State) outcomes.Exit(Reader, Failure) {
            const svcs = rt.services(R, env).inherit(active.services);
            const allocator = effects.resolveWorkAllocator(R, env, svcs) orelse {
                return .{ .die = outcomes.Defect.init(.invalid_configuration, diagnostics.missing_runtime_storage) };
            };
            const io = svcs.io orelse {
                return .{ .die = outcomes.Defect.init(.provider_unavailable, diagnostics.provider_unavailable) };
            };
            const capture = select_capture(env);
            const state = allocator.create(State) catch return .{ .die = outcomes.Defect.out_of_memory(diagnostics.allocation_failed) };
            state.* = .{
                .allocator = allocator,
                .io = io,
                .reference = capture.reference,
                .version = capture.version,
            };
            return .{ .success = .{
                .data = @ptrCast(state),
                .pull_fn = State.pull,
                .deinit_fn = State.deinit,
                .clone_fn = State.clone,
            } };
        }
    };
    return .{
        .ctx = null,
        .open_fn = Adapter.open,
    };
}
