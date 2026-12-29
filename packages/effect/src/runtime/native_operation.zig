//! Single-owner native async operation adapter bridging `std.Io.Future` and
//! `Cancellation.Registration` without double-joining or ambient allocation.

const std = @import("std");
const outcomes = @import("../core/outcome.zig");
const cancellation = @import("../core/cancellation.zig");

/// Single-owner handle wrapping an in-flight `std.Io.Future(outcomes.Exit(A, E))`
/// with optional cooperative cancellation registration.
pub fn NativeOperation(comptime A: type, comptime E: type) type {
    return struct {
        const Self = @This();

        pub const Success = A;
        pub const Error = E;
        pub const Result = outcomes.Exit(A, E);

        io: std.Io,
        future: std.Io.Future(Result),
        registration: cancellation.Cancellation.Registration = .{
            .data = undefined,
            .forward = onCancel,
        },
        registered: bool = false,
        joined: bool = false,
        canceled: std.atomic.Value(bool) = .init(false),

        fn onCancel(raw: *anyopaque) void {
            const self: *Self = @ptrCast(@alignCast(raw));
            self.canceled.store(true, .release);
        }

        /// Spawn `func` with `args` asynchronously on `io` and return its single-owner handle.
        pub fn start(io: std.Io, comptime func: anytype, args: anytype) Self {
            return .{
                .io = io,
                .future = io.async(func, args),
            };
        }

        /// Attach cooperative cancellation observation to `token`.
        /// The owner must keep `self` pinned in memory until `detachCancellation`,
        /// `await`, `cancel`, or `deinit` completes.
        pub fn attachCancellation(self: *Self, token: *const cancellation.Cancellation) void {
            if (self.registered or self.joined) return;
            self.registered = true;
            @constCast(token).register(&self.registration, @ptrCast(self), onCancel);
        }

        /// Detach any active cancellation registration. Idempotent.
        pub fn detachCancellation(self: *Self) void {
            if (!self.registered) return;
            self.registered = false;
            self.registration.unregister();
        }

        /// Wait for completion (or propagate cooperative cancellation if signaled)
        /// and return the `Exit(A, E)` result. Must be called at most once by the owner.
        pub fn await(self: *Self) Result {
            std.debug.assert(!self.joined);
            self.detachCancellation();
            self.joined = true;
            if (self.canceled.load(.acquire)) {
                return self.future.cancel(self.io);
            }
            return self.future.await(self.io);
        }

        /// Request cancellation of the underlying `std.Io.Future`, join it, and
        /// return its `Exit(A, E)` result. Must be called at most once by the owner.
        pub fn cancel(self: *Self) Result {
            std.debug.assert(!self.joined);
            self.canceled.store(true, .release);
            self.detachCancellation();
            self.joined = true;
            return self.future.cancel(self.io);
        }

        /// Report whether cancellation has been signaled for this operation.
        pub fn isCancelled(self: *const Self) bool {
            return self.canceled.load(.acquire);
        }

        /// Report whether the underlying future has already been joined.
        pub fn isJoined(self: *const Self) bool {
            return self.joined;
        }

        /// Ensure the cancellation registration is detached and any unjoined
        /// future is cancelled and joined before destruction. Idempotent.
        pub fn deinit(self: *Self) void {
            self.detachCancellation();
            if (!self.joined) {
                self.canceled.store(true, .release);
                self.joined = true;
                var result = self.future.cancel(self.io);
                if (comptime @hasDecl(Result, "deinit")) {
                    result.deinit();
                }
            }
        }
    };
}

test "NativeOperation exposes expected type members" {
    const Op = NativeOperation(u64, error{Boom});
    try std.testing.expectEqual(u64, Op.Success);
    try std.testing.expectEqual(error{Boom}, Op.Error);
}
