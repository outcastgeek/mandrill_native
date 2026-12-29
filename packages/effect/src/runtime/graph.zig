//! Static/dynamic execution contracts, graph plans, run plans, and leased run results.

const std = @import("std");
const mem = @import("../memory/memory.zig");
const run_arena = @import("../memory/run_arena.zig");
const outcomes = @import("../core/outcome.zig");
const state = @import("state.zig");

/// Resource bounds declared by a concrete future or generated effect graph.
pub const Limits = struct {
    clock_ticks: usize = 0,
    contexts: usize = 0,
    listeners: usize = 0,
    bridges: usize = 0,
};

/// Execution contract classifying how an effect graph interacts with dynamic runtime resources.
pub const DynamicRunContract = union(enum) {
    concrete_future: Limits,
    generated_graph: Limits,
    opaque_effect,

    /// Return declared resource limits when the contract is bounded.
    pub fn limits(self: DynamicRunContract) ?Limits {
        return switch (self) {
            .concrete_future, .generated_graph => |l| l,
            .opaque_effect => null,
        };
    }

    /// Report whether this contract has explicit static resource limits.
    pub fn isBounded(self: DynamicRunContract) bool {
        return self != .opaque_effect;
    }
};

/// Compiled graph execution descriptor pairing a `DynamicRunContract` and
/// static `mem.Demand` with its typed execution entrypoint.
pub fn GraphPlan(comptime A: type, comptime E: type, comptime R: type) type {
    return struct {
        const Self = @This();

        pub const Success = A;
        pub const Error = E;
        pub const Environment = R;
        pub const RunFn = *const fn (*const R, *state.State) outcomes.Exit(A, E);

        contract: DynamicRunContract,
        demand: mem.Demand,
        run_fn: RunFn,

        /// Invoke the graph entrypoint with environment `env` and active `State`.
        pub fn execute(self: Self, env: *const R, active: *state.State) outcomes.Exit(A, E) {
            return self.run_fn(env, active);
        }
    };
}

/// Prepared execution plan binding a `GraphPlan` to its optional role-typed
/// work/cleanup frame pools and scratch run-arena pool.
pub fn RunPlan(comptime A: type, comptime E: type, comptime R: type) type {
    return struct {
        const Self = @This();

        pub const Success = A;
        pub const Error = E;
        pub const Environment = R;

        graph: GraphPlan(A, E, R),
        work_frames: ?mem.FramePool(.work) = null,
        cleanup_frames: ?mem.FramePool(.cleanup) = null,
        run_arenas: ?mem.RunArenaPool = null,

        /// Verify that all pools demanded by `graph.demand` have been provided.
        pub fn validateStorage(self: Self) mem.MemoryError!void {
            if (self.graph.demand.frame_bytes > 0 and self.work_frames == null) {
                return error.MissingRuntimeStorage;
            }
            if (self.graph.demand.cleanup_sites > 0 and self.cleanup_frames == null) {
                return error.MissingRuntimeStorage;
            }
            if (self.graph.demand.scratch_bytes_per_run > 0 and self.run_arenas == null) {
                return error.MissingRuntimeStorage;
            }
        }

        /// Return the static memory demand of the underlying graph plan.
        pub fn demand(self: Self) mem.Demand {
            return self.graph.demand;
        }

        /// Return the dynamic run contract of the underlying graph plan.
        pub fn contract(self: Self) DynamicRunContract {
            return self.graph.contract;
        }
    };
}

/// Owned run result tying an `Exit(A, E)` to its retained descriptions and
/// run-scoped scratch arena lease so the arena is reset strictly after drain.
pub fn LeasedRunResult(comptime A: type, comptime E: type) type {
    return struct {
        const Self = @This();

        pub const effect_output_owner_witness = true;
        pub const effect_owned_payload = true;
        pub const Success = A;
        pub const Error = E;

        exit: outcomes.Exit(A, E),
        arena_lease: ?run_arena.InternalAccess.InternalLease = null,
        retained: ?*state.RetainedDescription = null,
        released: bool = false,

        /// Release owned exit payloads, retained descriptions, and reset the
        /// scratch arena lease back to its pool. Idempotent.
        pub fn deinit(self: *Self) void {
            if (self.released) return;
            self.released = true;

            const ExitT = outcomes.Exit(A, E);
            if (comptime @hasDecl(ExitT, "deinit")) {
                self.exit.deinit();
            }

            if (self.retained) |head| {
                self.retained = null;
                state.RetainedDescription.deinit(head);
            }

            if (self.arena_lease) |*lease| {
                lease.resetAfterDrain();
                self.arena_lease = null;
            }
        }
    };
}

test "DynamicRunContract reports limits for bounded variants and null for opaque" {
    const concrete: DynamicRunContract = .{ .concrete_future = .{
        .clock_ticks = 4,
        .contexts = 2,
        .listeners = 1,
        .bridges = 0,
    } };
    const opaque_c: DynamicRunContract = .opaque_effect;

    try std.testing.expect(concrete.isBounded());
    try std.testing.expectEqual(@as(usize, 4), concrete.limits().?.clock_ticks);
    try std.testing.expect(!opaque_c.isBounded());
    try std.testing.expect(opaque_c.limits() == null);
}
