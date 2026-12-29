//! Non-recursive iterative trampoline driving `state.Step` continuations with
//! cooperative yield budgeting.

const std = @import("std");
const state = @import("state.zig");

/// Execute `initial` iteratively until `Step.done` is reached.
///
/// Honors `active.consumeYield()`: when the cooperative yield budget is
/// exhausted and the current step provides a `suspended` continuation, the
/// trampoline resets the yield budget and transitions through `suspended`.
/// Performs zero recursion.
pub fn drive(initial: state.Step, active: *state.State) void {
    var current = initial;
    while (true) {
        if (current.advance) |advance_fn| {
            if (active.consumeYield()) {
                if (current.suspended) |suspended_fn| {
                    active.resetYieldBudget();
                    current = suspended_fn(active, current.data);
                    continue;
                }
            }
            current = advance_fn(active, current.data);
            continue;
        }
        if (current.suspended) |suspended_fn| {
            active.resetYieldBudget();
            current = suspended_fn(active, current.data);
            continue;
        }
        return;
    }
}

test "trampoline.drive executes iterative chain and honors yield_budget" {
    const Counter = struct {
        steps: usize = 0,
        suspensions: usize = 0,
        target: usize = 5,

        fn advance(active: *state.State, raw: ?*anyopaque) state.Step {
            _ = active;
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.steps += 1;
            if (self.steps >= self.target) return state.Step.done;
            return .{
                .data = raw,
                .advance = advance,
                .suspended = onSuspend,
            };
        }

        fn onSuspend(active: *state.State, raw: ?*anyopaque) state.Step {
            _ = active;
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.suspensions += 1;
            return .{
                .data = raw,
                .advance = advance,
                .suspended = onSuspend,
            };
        }
    };

    var counter: Counter = .{ .target = 5 };
    var active: state.State = .{
        .yield_budget = 2,
        .yields_remaining = 2,
    };

    drive(.{
        .data = @ptrCast(&counter),
        .advance = Counter.advance,
        .suspended = Counter.onSuspend,
    }, &active);

    try std.testing.expectEqual(@as(usize, 5), counter.steps);
    try std.testing.expectEqual(@as(usize, 2), counter.suspensions);
}
