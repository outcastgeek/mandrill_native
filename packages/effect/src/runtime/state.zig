//! Runtime execution state, environment service extraction, trampoline steps,
//! delivery sinks, and reference-counted description chains.

const std = @import("std");
const mem = @import("../memory/memory.zig");
const run_arena = @import("../memory/run_arena.zig");
const outcomes = @import("../core/outcome.zig");
const cancel = @import("../core/cancellation.zig");
const diagnostics = @import("diagnostics.zig");

/// Recognized service fields in an Effect environment struct `R`.
/// Intentionally excludes `allocator`: all memory must flow through sealed `Memory`.
pub const EnvironmentField = enum {
    memory,
    io,
    cancellation,
};

/// Delivery phase marker for outcome publication.
pub const Delivery = enum(u8) {
    ordinary,
    terminal,
};

/// Cooperative interruption latch state for an active execution.
pub const Interruption = enum(u8) {
    clear,
    requested,
};

/// Provenance tag for retained description nodes.
pub const ServiceOrigin = enum(u8) {
    effect,
    runtime,
    external,
};

/// Extracted runtime services derived from an Effect environment `R`.
pub const Services = struct {
    memory: ?mem.Memory = null,
    io: ?std.Io = null,
    cancellation: ?*const cancel.Cancellation = null,
    work_region: ?mem.RegionId = null,
    cleanup_region: ?mem.RegionId = null,

    /// Fill any unset fields in `self` from an enclosing `Services` context.
    pub fn inherit(self: Services, enclosing: Services) Services {
        return .{
            .memory = self.memory orelse enclosing.memory,
            .io = self.io orelse enclosing.io,
            .cancellation = self.cancellation orelse enclosing.cancellation,
            .work_region = self.work_region orelse enclosing.work_region,
            .cleanup_region = self.cleanup_region orelse enclosing.cleanup_region,
        };
    }

    /// Return the execution `std.mem.Allocator` for `work_region` when both
    /// sealed `memory` and `work_region` are configured.
    pub fn workAllocator(self: Services) ?std.mem.Allocator {
        const memory = self.memory orelse return null;
        const region = self.work_region orelse return null;
        return memory.allocator(region) catch null;
    }

    /// Return the execution `std.mem.Allocator` for `cleanup_region` when both
    /// sealed `memory` and `cleanup_region` are configured.
    pub fn cleanupAllocator(self: Services) ?std.mem.Allocator {
        const memory = self.memory orelse return null;
        const region = self.cleanup_region orelse return null;
        return memory.allocator(region) catch null;
    }
};

/// Mutable per-run execution state threaded through trampoline steps.
pub const State = struct {
    services: Services = .{},
    origin_cancellation: ?*const cancel.Cancellation = null,
    branch_cancellation: ?*const cancel.Cancellation = null,
    interruption: Interruption = .clear,
    protection: usize = 0,
    span: ?u64 = null,
    fiber: bool = false,
    protected_failure: bool = false,
    committed_delivery: bool = false,
    ignore_environment_cancellation: bool = false,
    yield_budget: usize = 0,
    yields_remaining: usize = 0,
    scratch: ?run_arena.ScratchView = null,

    /// Return true when no interruption, protection, protected failure, terminal
    /// delivery, or environment-cancellation override is active.
    pub fn isPristine(self: *const State) bool {
        return self.interruption == .clear and
            self.protection == 0 and
            !self.protected_failure and
            !self.committed_delivery and
            !self.ignore_environment_cancellation;
    }

    /// Evaluate whether this execution is currently cancelled, honoring
    /// uninterruptible `protection` depth and `ignore_environment_cancellation`.
    pub inline fn cancelled(self: *const State) bool {
        if (self.protection > 0) return false;
        if (self.interruption == .requested) return true;
        if (self.branch_cancellation) |token| {
            if (token.isRequested()) return true;
        }
        if (self.origin_cancellation) |token| {
            if (token.isRequested()) return true;
        }
        if (!self.ignore_environment_cancellation) {
            if (self.services.cancellation) |token| {
                if (token.isRequested()) return true;
            }
            if (self.services.io) |io| {
                io.checkCancel() catch return true;
            }
        }
        return false;
    }

    /// Record outcome delivery; `.terminal` commits delivery for the run.
    pub fn publish(self: *State, value: Delivery) void {
        if (value == .terminal) {
            self.committed_delivery = true;
        }
    }

    /// Consume one step from the cooperative yield budget.
    /// Returns `true` when `yield_budget > 0` and no steps remain in the current slice.
    pub fn consumeYield(self: *State) bool {
        if (self.yield_budget == 0) return false;
        if (self.yields_remaining > 0) {
            self.yields_remaining -= 1;
            return false;
        }
        return true;
    }

    /// Restore `yields_remaining` to `yield_budget` after a cooperative suspension.
    pub fn resetYieldBudget(self: *State) void {
        self.yields_remaining = self.yield_budget;
    }
};

/// Single non-recursive continuation step driven by `trampoline.drive`.
pub const Step = struct {
    data: ?*anyopaque = null,
    advance: ?*const fn (*State, ?*anyopaque) Step = null,
    suspended: ?*const fn (*State, ?*anyopaque) Step = null,

    pub const done: Step = .{
        .data = null,
        .advance = null,
        .suspended = null,
    };

    pub fn isDone(self: Step) bool {
        return self.advance == null and self.suspended == null;
    }
};

/// Typed output sink writing an `Exit(A, E)` and returning the next trampoline step.
pub fn Sink(comptime A: type, comptime E: type) type {
    return struct {
        const Self = @This();

        output: *outcomes.Exit(A, E),
        next_step: Step = Step.done,

        pub fn deliver(self: Self, value: outcomes.Exit(A, E)) Step {
            self.output.* = value;
            return self.next_step;
        }
    };
}

/// Intrusive reference-counted node in a description ownership chain.
pub const DescriptionNode = struct {
    concurrent_safe: bool = true,
    previous: ?*DescriptionNode = null,
    allocator: std.mem.Allocator,
    destroy: *const fn (*DescriptionNode) void,
    origin: ServiceOrigin = .effect,
    references: std.atomic.Value(usize) = .init(1),

    /// Increment the reference count of this node.
    pub fn retain(self: *DescriptionNode) void {
        _ = self.references.fetchAdd(1, .monotonic);
    }

    /// Iteratively release a chain of description nodes starting at `head`.
    /// Stops traversing as soon as a node still has live references.
    pub fn deinit(head: ?*DescriptionNode) void {
        var current = head;
        while (current) |node| {
            const prev = node.previous;
            if (node.references.fetchSub(1, .acq_rel) != 1) return;
            node.destroy(node);
            current = prev;
        }
    }
};

/// Singly-linked list of retained `DescriptionNode` handles allocated from
/// each owner node's explicit regional allocator.
pub const RetainedDescription = struct {
    owner: *DescriptionNode,
    next: ?*RetainedDescription = null,

    /// Retain `owner` and prepend a new list entry allocated from `owner.allocator`.
    pub fn create(
        owner: *DescriptionNode,
        next: ?*RetainedDescription,
    ) error{OutOfMemory}!*RetainedDescription {
        const entry = try owner.allocator.create(RetainedDescription);
        owner.retain();
        entry.* = .{
            .owner = owner,
            .next = next,
        };
        return entry;
    }

    /// Iteratively free all list entries and release their retained description nodes.
    pub fn deinit(head: ?*RetainedDescription) void {
        var current = head;
        while (current) |entry| {
            const next = entry.next;
            const owner = entry.owner;
            const alloc = owner.allocator;
            alloc.destroy(entry);
            DescriptionNode.deinit(owner);
            current = next;
        }
    }
};

fn isControlIoProvider(comptime T: type) bool {
    if (@typeInfo(T) != .@"struct") return false;
    if (!@hasDecl(T, "controlIo")) return false;
    return @TypeOf(T.controlIo) == fn (T) std.Io;
}

/// Extract and statically validate runtime services from environment `R`.
/// Rejects legacy `R.allocator` fields at compile time.
pub fn services(comptime R: type, env: *const R) Services {
    if (R == void) return .{};

    if (@typeInfo(R) != .@"struct") {
        @compileError(diagnostics.environment_mismatch);
    }

    if (@hasField(R, "allocator")) {
        @compileError(diagnostics.allocator_removed);
    }

    var result: Services = .{};

    if (@hasField(R, "memory")) {
        const MemoryField = @FieldType(R, "memory");
        if (MemoryField != mem.Memory) {
            @compileError(diagnostics.memory_field);
        }
        result.memory = env.memory;
    }

    if (@hasField(R, "io")) {
        const IoField = @FieldType(R, "io");
        if (IoField == std.Io) {
            result.io = env.io;
        } else if (comptime isControlIoProvider(IoField)) {
            result.io = env.io.controlIo();
        } else {
            @compileError(diagnostics.io_field);
        }
    }

    if (@hasField(R, "cancellation")) {
        const CancelField = @FieldType(R, "cancellation");
        if (CancelField == *cancel.Cancellation or CancelField == *const cancel.Cancellation) {
            result.cancellation = env.cancellation;
        } else {
            @compileError(diagnostics.cancellation_field);
        }
    }

    if (@hasField(R, "work_region")) {
        const WorkRegionField = @FieldType(R, "work_region");
        if (WorkRegionField == mem.RegionId) {
            result.work_region = env.work_region;
        }
    }

    if (@hasField(R, "cleanup_region")) {
        const CleanupRegionField = @FieldType(R, "cleanup_region");
        if (CleanupRegionField == mem.RegionId) {
            result.cleanup_region = env.cleanup_region;
        }
    }

    return result;
}

test "State pristine, publish, and cooperative yield budget" {
    var st: State = .{
        .yield_budget = 2,
        .yields_remaining = 2,
    };
    try std.testing.expect(st.isPristine());
    try std.testing.expect(!st.consumeYield());
    try std.testing.expect(!st.consumeYield());
    try std.testing.expect(st.consumeYield());

    st.resetYieldBudget();
    try std.testing.expect(!st.consumeYield());

    st.publish(.ordinary);
    try std.testing.expect(st.isPristine());
    st.publish(.terminal);
    try std.testing.expect(!st.isPristine());
    try std.testing.expect(st.committed_delivery);
}

test "Services.inherit preserves local overrides and falls back to enclosing" {
    const work_a = comptime mem.RegionId.named("work_a");
    const work_b = comptime mem.RegionId.named("work_b");
    const cleanup_b = comptime mem.RegionId.named("cleanup_b");

    const local: Services = .{ .work_region = work_a };
    const enclosing: Services = .{
        .work_region = work_b,
        .cleanup_region = cleanup_b,
    };

    const merged = local.inherit(enclosing);
    try std.testing.expectEqual(work_a, merged.work_region.?);
    try std.testing.expectEqual(cleanup_b, merged.cleanup_region.?);
}
