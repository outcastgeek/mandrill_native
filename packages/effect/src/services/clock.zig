//! Injected monotonic clock, wall-clock, and random-sampling capabilities.
//!
//! Zero ambient clocks or entropy sources are accessed here: every clock and
//! random provider is explicitly injected through the caller's environment.

const std = @import("std");
const deadline = @import("deadline.zig");
const duration = @import("duration.zig");
const cancellation = @import("../core/cancellation.zig");
const outcomes = @import("../core/outcome.zig");

/// Re-exported wall-clock deadline types and capability from `deadline.zig`.
pub const WallClock = deadline.WallClock;
pub const WallInstant = deadline.WallInstant;
pub const Deadline = deadline.Deadline;
pub const TimeError = deadline.TimeError;
pub const Duration = duration.Duration;

/// Errors returned by `Clock.sleep`.
pub const ClockError = error{
    Canceled,
    NegativeDuration,
    Overflow,
    Closed,
    Exhausted,
};

/// Monotonic clock and sleeping capability backed by an explicit provider (e.g., `std.Io`
/// or `ManualClock`).
pub const Clock = struct {
    userdata: ?*anyopaque,
    vtable: *const VTable,

    /// Typed callback table implemented by concrete monotonic clock providers.
    pub const VTable = struct {
        now: *const fn (?*anyopaque) std.Io.Timestamp,
        sleep: *const fn (?*anyopaque, std.Io.Duration, ?*const cancellation.Cancellation) outcomes.Result(void, ClockError),
    };

    /// Wrap a caller-supplied monotonic clock provider.
    pub fn fromProvider(data: ?*anyopaque, vtable: *const VTable) Clock {
        return .{
            .userdata = data,
            .vtable = vtable,
        };
    }

    /// Read the current monotonic timestamp from this clock capability.
    pub fn now(self: Clock) std.Io.Timestamp {
        return self.vtable.now(self.userdata);
    }

    /// Sleep for `delay`, observing optional cooperative `token`.
    pub fn sleep(
        self: Clock,
        delay: std.Io.Duration,
        token: ?*const cancellation.Cancellation,
    ) outcomes.Result(void, ClockError) {
        return self.vtable.sleep(self.userdata, delay, token);
    }
};

/// Monotonic `Clock` adapter backed by an injected `std.Io` handle (`.awake` clock).
pub const IoClock = struct {
    io: std.Io,

    const vtable: Clock.VTable = .{
        .now = nowImpl,
        .sleep = sleepImpl,
    };

    /// Construct an `IoClock` over the caller-supplied `std.Io`.
    pub fn init(io: std.Io) IoClock {
        return .{ .io = io };
    }

    /// Expose this `IoClock` as a `Clock` capability.
    /// Caller keeps `self` alive while the capability is used.
    pub fn clock(self: *const IoClock) Clock {
        return Clock.fromProvider(@ptrCast(@constCast(self)), &vtable);
    }

    fn nowImpl(raw: ?*anyopaque) std.Io.Timestamp {
        const self: *const IoClock = @ptrCast(@alignCast(raw.?));
        return std.Io.Clock.awake.now(self.io);
    }

    fn sleepImpl(
        raw: ?*anyopaque,
        delay: std.Io.Duration,
        token: ?*const cancellation.Cancellation,
    ) outcomes.Result(void, ClockError) {
        const self: *const IoClock = @ptrCast(@alignCast(raw.?));
        if (delay.nanoseconds < 0) return .{ .err = error.NegativeDuration };
        if (token) |tok| {
            if (tok.isRequested()) return .{ .err = error.Canceled };
        }
        if (delay.nanoseconds == 0) return .{ .ok = {} };
        self.io.sleep(delay, .awake) catch return .{ .err = error.Canceled };
        if (token) |tok| {
            if (tok.isRequested()) return .{ .err = error.Canceled };
        }
        return .{ .ok = {} };
    }
};

/// `WallClock` adapter backed by an injected `std.Io` handle (`.real` clock).
pub const IoWallClock = struct {
    io: std.Io,

    const vtable: WallClock.VTable = .{
        .now = nowImpl,
    };

    /// Construct an `IoWallClock` over the caller-supplied `std.Io`.
    pub fn init(io: std.Io) IoWallClock {
        return .{ .io = io };
    }

    /// Expose this `IoWallClock` as a `deadline.WallClock` capability.
    /// Caller keeps `self` alive while the capability is used.
    pub fn wallClock(self: *const IoWallClock) WallClock {
        return WallClock.fromProvider(@ptrCast(@constCast(self)), &vtable);
    }

    fn nowImpl(raw: ?*anyopaque) WallInstant {
        const self: *const IoWallClock = @ptrCast(@alignCast(raw.?));
        const ts = std.Io.Clock.real.now(self.io);
        return .{ .unix_nanoseconds = @as(i128, ts.nanoseconds) };
    }
};

/// Injected random-sampling capability returning floating-point samples in `[0.0, 1.0]`.
pub const Random = struct {
    userdata: ?*anyopaque,
    sample_fn: *const fn (?*anyopaque) f64,

    /// Wrap a caller-supplied sampling callback and borrowed context pointer.
    pub fn fromProvider(
        data: ?*anyopaque,
        sample_fn: *const fn (?*anyopaque) f64,
    ) Random {
        return .{
            .userdata = data,
            .sample_fn = sample_fn,
        };
    }

    /// Draw the next sample from the injected random provider.
    pub fn nextFloat(self: Random) f64 {
        return self.sample_fn(self.userdata);
    }

    /// Alias matching `core/combinators.zig`'s `R.random.next()` contract.
    pub fn next(self: Random) f64 {
        return self.nextFloat();
    }
};
