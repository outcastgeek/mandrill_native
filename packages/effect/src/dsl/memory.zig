//! Comptime DSL helpers for budgeted regional memory primitives:
//! `lease`, `fixedVec`, `writeText`, `dropGuard`, `graph`, `plan`, and `scopePool`.

const std = @import("std");
const mem = @import("../memory/memory.zig");
const io_types = @import("../io/types.zig");
const graph_rt = @import("../runtime/graph.zig");
const effects = @import("../core/effect.zig");
const outcomes = @import("../core/outcome.zig");
const scope_mod = @import("../core/scope.zig");

/// Validate and return a comptime `MemoryPlan` specification.
pub fn plan(comptime N: usize, comptime spec: mem.PlanSpec(N)) mem.PlanSpec(N) {
    return mem.comptimePlan(N, spec);
}

/// Build an Effect that checks out an exclusive lease from `pool` (via `env.<pool_field>`),
/// mapping exhaustion errors strictly to `on_capacity`.
pub fn lease(
    comptime E: type,
    comptime R: type,
    comptime pool_field: []const u8,
    on_capacity: E,
) effects.Effect(
    @typeInfo(@TypeOf(@as(@FieldType(R, pool_field), undefined).tryCheckout())).error_union.payload,
    E,
    R,
) {
    comptime {
        if (R == void or @typeInfo(R) != .@"struct" or !@hasField(R, pool_field)) {
            @compileError("dsl.memory.lease: environment " ++ @typeName(R) ++ " has no field '" ++ pool_field ++ "'");
        }
    }
    const PoolT = @FieldType(R, pool_field);
    const LeaseT = @typeInfo(@TypeOf(@as(PoolT, undefined).tryCheckout())).error_union.payload;
    return effects.Effect(LeaseT, E, R).fromBorrowed(E, &on_capacity, struct {
        fn checkout(cap_err: *const E, env: *const R) outcomes.Exit(LeaseT, E) {
            const val = @field(env.*, pool_field).tryCheckout() catch {
                return .{ .fail = cap_err.* };
            };
            return .{ .success = val };
        }
    }.checkout);
}

/// Construct a fixed-capacity `FixedVector(T)` inside `region` of `env.memory`.
pub fn fixedVec(
    comptime T: type,
    mem_handle: mem.Memory,
    region: mem.RegionId,
    cap: usize,
) mem.MemoryError!mem.FixedVector(T) {
    const alloc = try mem_handle.allocator(region);
    return mem.FixedVector(T).init(alloc, cap);
}

/// Format text directly into a leased `mem.TextLease` without allocating.
pub fn writeText(
    target: *mem.TextLease,
    comptime fmt: []const u8,
    args: anytype,
) mem.TextFormatError!void {
    return target.writeFmt(fmt, args);
}

/// Lightweight scope-exit release guard for manual regional leases inside callbacks.
pub fn DropGuard(comptime T: type) type {
    return struct {
        ptr: ?*T,

        pub fn init(ptr: *T) @This() {
            return .{ .ptr = ptr };
        }

        pub fn disarm(self: *@This()) void {
            self.ptr = null;
        }

        pub fn deinit(self: *@This()) void {
            if (self.ptr) |p| {
                self.ptr = null;
                outcomes.discardPayload(p);
            }
        }
    };
}

/// Wrap a mutable lease pointer in a `DropGuard` for deterministic `defer` release.
pub fn dropGuard(ptr: anytype) DropGuard(@typeInfo(@TypeOf(ptr)).pointer.child) {
    return DropGuard(@typeInfo(@TypeOf(ptr)).pointer.child).init(ptr);
}

/// Construct a typed `GraphPlan(A, E, R)` pairing contract, exact `mem.Demand`, and entrypoint.
pub fn graph(
    comptime A: type,
    comptime E: type,
    comptime R: type,
    contract: graph_rt.DynamicRunContract,
    demand: mem.Demand,
    run_fn: graph_rt.GraphPlan(A, E, R).RunFn,
) graph_rt.GraphPlan(A, E, R) {
    return .{
        .contract = contract,
        .demand = demand,
        .run_fn = run_fn,
    };
}

/// Prepare a domain-tagged fixed-capacity `ScopePool(E, domain)` inside `preparing`'s `region`.
pub fn scopePool(
    comptime E: type,
    comptime domain: io_types.IoDomainId,
    preparing: *const mem.PreparingMemory,
    region: mem.RegionId,
    io_instance: std.Io,
    scope_count: usize,
    finalizers_per_scope: usize,
) mem.MemoryError!scope_mod.ScopePool(E, domain) {
    const alloc = try preparing.allocator(region);
    return scope_mod.ScopePool(E, domain).prepare(alloc, io_instance, scope_count, finalizers_per_scope);
}
