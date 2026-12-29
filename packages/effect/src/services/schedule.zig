//! Concrete, zero-allocation retry and repetition schedule state machines.
//!
//! Every schedule conforms to `core/combinators.zig`'s `Effect.retry` /
//! `Effect.repeat` contract (`Output`, `uses_random`, and `step`).

const std = @import("std");
const outcomes = @import("../core/outcome.zig");

/// Outcome produced by advancing a schedule by one observation.
pub fn Decision(comptime Out: type) type {
    return union(enum) {
        stop: Out,
        continue_with: Continuation,
        invalid: outcomes.Defect,

        pub const Continuation = struct {
            output: Out,
            delay: std.Io.Duration,
        };
    };
}

fn invalidConfig(message: []const u8) outcomes.Defect {
    return outcomes.Defect.init(.invalid_configuration, message);
}

fn checkedAddDuration(a: std.Io.Duration, b: std.Io.Duration) ?std.Io.Duration {
    const sum = std.math.add(i96, a.nanoseconds, b.nanoseconds) catch return null;
    return .{ .nanoseconds = sum };
}

fn scaleDuration(base: std.Io.Duration, factor: f64) ?std.Io.Duration {
    if (base.nanoseconds < 0) return null;
    if (!std.math.isFinite(factor) or factor < 0.0) return null;
    const raw = @as(f64, @floatFromInt(base.nanoseconds)) * factor;
    if (!std.math.isFinite(raw) or raw < 0.0) return null;
    const max_i96_f64: f64 = @floatFromInt(std.math.maxInt(i96));
    if (raw >= max_i96_f64) return null;
    const rounded: i96 = @intFromFloat(raw);
    return .{ .nanoseconds = rounded };
}

/// Schedule stopping after `max_attempts` continuations with zero delay.
pub const Recurs = struct {
    pub const Output = usize;
    pub const uses_random = false;

    remaining: usize,
    completed: usize = 0,

    pub fn step(self: *Recurs, _: anytype, _: std.Io.Duration, _: f64) Decision(Output) {
        if (self.remaining == 0) {
            return .{ .stop = self.completed };
        }
        self.remaining -= 1;
        self.completed += 1;
        return .{ .continue_with = .{ .output = self.completed, .delay = .zero } };
    }
};

/// Schedule continuing indefinitely with a constant `interval` delay.
pub const Spaced = struct {
    pub const Output = usize;
    pub const uses_random = false;

    interval: std.Io.Duration,
    completed: usize = 0,

    pub fn step(self: *Spaced, _: anytype, _: std.Io.Duration, _: f64) Decision(Output) {
        if (self.interval.nanoseconds < 0) {
            return .{ .invalid = invalidConfig("spaced schedule interval must be non-negative") };
        }
        self.completed += 1;
        return .{ .continue_with = .{ .output = self.completed, .delay = self.interval } };
    }
};

/// Schedule continuing with geometrically growing delays: `base * factor^attempt`.
pub const Exponential = struct {
    pub const Output = usize;
    pub const uses_random = false;

    current: std.Io.Duration,
    factor: f64,
    completed: usize = 0,

    pub fn step(self: *Exponential, _: anytype, _: std.Io.Duration, _: f64) Decision(Output) {
        if (self.current.nanoseconds < 0) {
            return .{ .invalid = invalidConfig("exponential schedule base delay must be non-negative") };
        }
        if (!std.math.isFinite(self.factor) or self.factor < 0.0) {
            return .{ .invalid = invalidConfig("exponential schedule factor must be finite and non-negative") };
        }
        const delay = self.current;
        const next_delay = scaleDuration(delay, self.factor) orelse
            return .{ .invalid = invalidConfig("exponential schedule delay overflowed i96") };
        self.current = next_delay;
        self.completed += 1;
        return .{ .continue_with = .{ .output = self.completed, .delay = delay } };
    }
};

/// Combinator capping an inner schedule by total elapsed duration.
pub fn UpTo(comptime Inner: type) type {
    comptime requireSchedule(Inner, "Schedule.upTo");
    return struct {
        const Self = @This();

        pub const Output = Inner.Output;
        pub const uses_random = if (@hasDecl(Inner, "uses_random")) Inner.uses_random else false;

        inner: Inner,
        max_elapsed: std.Io.Duration,

        pub fn step(self: *Self, input: anytype, elapsed: std.Io.Duration, sample: f64) Decision(Output) {
            if (self.max_elapsed.nanoseconds < 0 or elapsed.nanoseconds < 0) {
                return .{ .invalid = invalidConfig("upTo schedule durations must be non-negative") };
            }
            const decision = self.inner.step(input, elapsed, sample);
            return switch (decision) {
                .stop => |out| .{ .stop = out },
                .invalid => |defect| .{ .invalid = defect },
                .continue_with => |next| blk: {
                    const projected = checkedAddDuration(elapsed, next.delay) orelse
                        break :blk .{ .invalid = invalidConfig("upTo schedule elapsed duration overflow") };
                    if (projected.nanoseconds > self.max_elapsed.nanoseconds) {
                        break :blk .{ .stop = next.output };
                    }
                    break :blk .{ .continue_with = next };
                },
            };
        }
    };
}

/// Combinator multiplying an inner schedule's delay by a random factor sampled
/// linearly within `[min_factor, max_factor]` using `sample` in `[0.0, 1.0]`.
pub fn Jitter(comptime Inner: type) type {
    comptime requireSchedule(Inner, "Schedule.jitter");
    return struct {
        const Self = @This();

        pub const Output = Inner.Output;
        pub const uses_random = true;

        inner: Inner,
        min_factor: f64,
        max_factor: f64,

        pub fn step(self: *Self, input: anytype, elapsed: std.Io.Duration, sample: f64) Decision(Output) {
            if (!std.math.isFinite(self.min_factor) or !std.math.isFinite(self.max_factor) or
                self.min_factor < 0.0 or self.min_factor > self.max_factor)
            {
                return .{ .invalid = invalidConfig("jitter schedule bounds must satisfy 0 <= min_factor <= max_factor") };
            }
            if (!std.math.isFinite(sample) or sample < 0.0 or sample > 1.0) {
                return .{ .invalid = invalidConfig("jitter schedule sample must be within [0.0, 1.0]") };
            }
            const decision = self.inner.step(input, elapsed, sample);
            return switch (decision) {
                .stop => |out| .{ .stop = out },
                .invalid => |defect| .{ .invalid = defect },
                .continue_with => |next| blk: {
                    const span = self.max_factor - self.min_factor;
                    const factor = self.min_factor + span * sample;
                    const jittered = scaleDuration(next.delay, factor) orelse
                        break :blk .{ .invalid = invalidConfig("jitter schedule delay overflowed i96") };
                    break :blk .{
                        .continue_with = .{
                            .output = next.output,
                            .delay = jittered,
                        },
                    };
                },
            };
        }
    };
}

/// Combinator intersecting two schedules: continues only when both continue,
/// waiting for the longer of their two delays.
pub fn Intersect(comptime Left: type, comptime Right: type) type {
    comptime requireSchedule(Left, "Schedule.intersect left");
    comptime requireSchedule(Right, "Schedule.intersect right");
    return struct {
        const Self = @This();

        pub const Output = @Tuple(&.{ Left.Output, Right.Output });
        pub const uses_random =
            (if (@hasDecl(Left, "uses_random")) Left.uses_random else false) or
            (if (@hasDecl(Right, "uses_random")) Right.uses_random else false);

        left: Left,
        right: Right,

        pub fn step(self: *Self, input: anytype, elapsed: std.Io.Duration, sample: f64) Decision(Output) {
            const left_dec = self.left.step(input, elapsed, sample);
            if (left_dec == .invalid) return .{ .invalid = left_dec.invalid };

            const right_dec = self.right.step(input, elapsed, sample);
            if (right_dec == .invalid) return .{ .invalid = right_dec.invalid };

            return switch (left_dec) {
                .stop => |lo| switch (right_dec) {
                    .stop => |ro| .{ .stop = .{ lo, ro } },
                    .continue_with => |rc| .{ .stop = .{ lo, rc.output } },
                    .invalid => unreachable,
                },
                .continue_with => |lc| switch (right_dec) {
                    .stop => |ro| .{ .stop = .{ lc.output, ro } },
                    .continue_with => |rc| .{
                        .continue_with = .{
                            .output = .{ lc.output, rc.output },
                            .delay = if (lc.delay.nanoseconds >= rc.delay.nanoseconds) lc.delay else rc.delay,
                        },
                    },
                    .invalid => unreachable,
                },
                .invalid => unreachable,
            };
        }
    };
}

/// Pure state-machine schedule advancing `State` via a comptime transition function.
pub fn Unfold(
    comptime State: type,
    comptime transition: fn (State, std.Io.Duration, f64) Decision(State),
) type {
    return struct {
        const Self = @This();

        pub const Output = State;
        pub const uses_random = false;

        state: State,

        pub fn step(self: *Self, _: anytype, elapsed: std.Io.Duration, sample: f64) Decision(Output) {
            const dec = transition(self.state, elapsed, sample);
            switch (dec) {
                .stop => |next| self.state = next,
                .continue_with => |cont| self.state = cont.output,
                .invalid => {},
            }
            return dec;
        }
    };
}

fn requireSchedule(comptime T: type, comptime op: []const u8) void {
    comptime {
        if (@typeInfo(T) != .@"struct" or !@hasDecl(T, "Output") or !@hasDecl(T, "step")) {
            @compileError(op ++ " requires a Schedule struct exposing Output and step");
        }
    }
}

/// Namespace of zero-allocation schedule constructors and combinators.
pub const Schedule = struct {
    /// Continue up to `max_attempts` times with zero delay.
    pub fn recurs(max_attempts: usize) Recurs {
        return .{ .remaining = max_attempts };
    }

    /// Continue indefinitely with a fixed `interval` delay between steps.
    pub fn spaced(interval: std.Io.Duration) Spaced {
        return .{ .interval = interval };
    }

    /// Continue indefinitely with exponential backoff `base * factor^attempt`.
    pub fn exponential(base: std.Io.Duration, factor: f64) Exponential {
        return .{ .current = base, .factor = factor };
    }

    /// Stop `inner` once elapsed time plus the proposed delay would exceed `max_elapsed`.
    pub fn upTo(inner: anytype, max_elapsed: std.Io.Duration) UpTo(@TypeOf(inner)) {
        return .{
            .inner = inner,
            .max_elapsed = max_elapsed,
        };
    }

    /// Scale `inner`'s proposed delay by a sample mapped onto `[min_factor, max_factor]`.
    pub fn jitter(inner: anytype, min_factor: f64, max_factor: f64) Jitter(@TypeOf(inner)) {
        return .{
            .inner = inner,
            .min_factor = min_factor,
            .max_factor = max_factor,
        };
    }

    /// Run `left` and `right` in lockstep, continuing only while both continue and using the max delay.
    pub fn intersect(left: anytype, right: anytype) Intersect(@TypeOf(left), @TypeOf(right)) {
        return .{
            .left = left,
            .right = right,
        };
    }

    /// Build a custom zero-allocation schedule from an initial `State` and transition function.
    pub fn unfold(
        comptime State: type,
        initial: State,
        comptime transition: fn (State, std.Io.Duration, f64) Decision(State),
    ) Unfold(State, transition) {
        return .{ .state = initial };
    }
};
