//! Domain-tagged resource finalization scopes and fixed-capacity `ScopePool`.
//!
//! `Scope(E, domain)` executes registered finalizers in strict LIFO order during
//! `drain()`. If a per-run scratch arena is attached via `attachRunArena`, the
//! arena is reset via `resetAfterDrain()` strictly AFTER every finalizer has
//! completed so finalizers may safely read scratch-allocated state during teardown.

const std = @import("std");
const mem_types = @import("../memory/types.zig");
const pool = @import("../memory/pool.zig");
const run_arena = @import("../memory/run_arena.zig");
const io_types = @import("../io/types.zig");
const outcome = @import("outcome.zig");
const cleanup_failures = @import("cleanup_failures.zig");

/// Result of attempting to admit a scope into its closing phase.
pub const CloseAdmission = enum(u8) {
    admitted,
    already_closing,
    closed,
};

/// Errors returned when registering a finalizer on a `Scope`.
pub const RegisterError = error{
    ScopeClosing,
    ScopeClosed,
    CapacityExceeded,
    OutOfMemory,
};

/// Domain-tagged LIFO finalization scope with optional post-drain `RunArena` reset.
pub fn Scope(comptime E: type, comptime domain: io_types.IoDomainId) type {
    return struct {
        const Self = @This();

        pub const io_domain: io_types.IoDomainId = domain;
        pub const Error = E;

        /// Type-erased finalizer action invoked during `drain()`.
        pub const Finalizer = struct {
            data: *anyopaque,
            run: *const fn (*anyopaque) outcome.Exit(void, E),
        };

        const State = enum(u8) {
            open,
            closing,
            closed,
        };

        allocator: ?std.mem.Allocator,
        io: std.Io,
        mutex: std.Io.Mutex,
        finalizers: []Finalizer,
        len: usize,
        owns_buffer: bool,
        state: State,
        run_arena: ?run_arena.InternalAccess.InternalLease,

        /// Initialize an open scope backed by `alloc` for finalizer table growth.
        pub fn init(alloc: std.mem.Allocator, io_instance: std.Io) Self {
            return .{
                .allocator = alloc,
                .io = io_instance,
                .mutex = .init,
                .finalizers = &.{},
                .len = 0,
                .owns_buffer = true,
                .state = .open,
                .run_arena = null,
            };
        }

        /// Initialize an open scope backed by a fixed pre-allocated finalizer slice
        /// (zero runtime allocation).
        pub fn initFixed(io_instance: std.Io, buffer: []Finalizer) Self {
            return .{
                .allocator = null,
                .io = io_instance,
                .mutex = .init,
                .finalizers = buffer,
                .len = 0,
                .owns_buffer = false,
                .state = .open,
                .run_arena = null,
            };
        }

        /// Package-internal hook attaching the run's scratch arena lease to this scope.
        /// `drain()` guarantees `resetAfterDrain()` runs strictly AFTER all finalizers finish.
        pub fn attachRunArena(self: *Self, lease: run_arena.InternalAccess.InternalLease) void {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            std.debug.assert(self.run_arena == null);
            self.run_arena = lease;
        }

        /// Register a finalizer to be run in LIFO order when the scope drains.
        pub fn register(self: *Self, finalizer: Finalizer) RegisterError!void {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);

            switch (self.state) {
                .open => {},
                .closing => return error.ScopeClosing,
                .closed => return error.ScopeClosed,
            }

            if (self.len == self.finalizers.len) {
                if (!self.owns_buffer) {
                    return error.CapacityExceeded;
                }
                const alloc = self.allocator orelse return error.CapacityExceeded;
                const next_cap = if (self.finalizers.len == 0)
                    4
                else
                    std.math.mul(usize, self.finalizers.len, 2) catch return error.OutOfMemory;
                const grown = alloc.alloc(Finalizer, next_cap) catch return error.OutOfMemory;
                if (self.len > 0) {
                    @memcpy(grown[0..self.len], self.finalizers[0..self.len]);
                }
                if (self.finalizers.len > 0) {
                    alloc.free(self.finalizers);
                }
                self.finalizers = grown;
            }

            self.finalizers[self.len] = finalizer;
            self.len += 1;
        }

        /// Atomically attempt to transition the scope from `.open` to `.closing`.
        pub fn admitClose(self: *Self) CloseAdmission {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);

            return switch (self.state) {
                .open => {
                    self.state = .closing;
                    return .admitted;
                },
                .closing => .already_closing,
                .closed => .closed,
            };
        }

        /// Convenience wrapper returning `true` iff this call won close admission.
        pub fn beginClose(self: *Self) bool {
            return self.admitClose() == .admitted;
        }

        /// Drain all registered finalizers in strict LIFO order into `storage`,
        /// mark the scope closed, and reset any attached `RunArena` strictly AFTER
        /// all finalizers have completed.
        pub fn drain(self: *Self, storage: *outcome.CleanupStorage(E)) void {
            self.mutex.lockUncancelable(self.io);
            if (self.state == .closed) {
                self.mutex.unlock(self.io);
                return;
            }
            if (self.state == .open) {
                self.state = .closing;
            }
            const count = self.len;
            self.len = 0;
            self.mutex.unlock(self.io);

            var idx = count;
            while (idx > 0) {
                idx -= 1;
                const fin = self.finalizers[idx];
                var exit_val = fin.run(fin.data);
                storage.appendExit(void, &exit_val);
            }

            self.mutex.lockUncancelable(self.io);
            self.state = .closed;
            const attached_arena = self.run_arena;
            self.run_arena = null;
            self.mutex.unlock(self.io);

            // Reset the run scratch arena strictly AFTER all finalizers have finished.
            if (attached_arena) |lease_val| {
                var lease = lease_val;
                lease.resetAfterDrain();
            }
        }

        /// Drain all registered finalizers in strict LIFO order into a fixed-capacity
        /// `CleanupBuffer(E, retained)` with zero runtime allocation, preserving the
        /// dedicated `.cleanup_overflow` sentinel on saturation, and resetting any
        /// attached `RunArena` strictly AFTER all finalizers have completed.
        pub fn drainIntoBuffer(
            self: *Self,
            comptime retained: usize,
            buf: *cleanup_failures.CleanupBuffer(E, retained),
        ) void {
            self.mutex.lockUncancelable(self.io);
            if (self.state == .closed) {
                self.mutex.unlock(self.io);
                return;
            }
            if (self.state == .open) {
                self.state = .closing;
            }
            const count = self.len;
            self.len = 0;
            self.mutex.unlock(self.io);

            var idx = count;
            while (idx > 0) {
                idx -= 1;
                const fin = self.finalizers[idx];
                var exit_val = fin.run(fin.data);
                switch (exit_val) {
                    .success => |*v| outcome.discardPayload(v),
                    .fail => |e| buf.push(.{ .release_failure = e }),
                    .die => |d| buf.push(.{ .release_defect = d }),
                    .interrupted => buf.push(.release_interrupted),
                    .finalization_failed => |*f| {
                        switch (f.primary) {
                            .succeeded => {},
                            .failed => |e| buf.push(.{ .release_failure = e }),
                            .defected => |d| buf.push(.{ .release_defect = d }),
                            .was_interrupted => buf.push(.release_interrupted),
                        }
                        buf.push(f.first);
                        var node = f.rest;
                        while (node) |n| {
                            const next = n.next;
                            buf.push(n.failure);
                            if (f.allocator) |alloc| {
                                alloc.destroy(n);
                            }
                            node = next;
                        }
                        f.rest = null;
                        f.tail = null;
                        var rem = f.omitted;
                        while (rem > 0) : (rem -= 1) {
                            buf.push(.{ .release_defect = outcome.Defect.cleanup_overflow(
                                "nested cleanup failure omitted",
                            ) });
                        }
                    },
                }
            }

            self.mutex.lockUncancelable(self.io);
            self.state = .closed;
            const attached_arena = self.run_arena;
            self.run_arena = null;
            self.mutex.unlock(self.io);

            if (attached_arena) |lease_val| {
                var lease = lease_val;
                lease.resetAfterDrain();
            }
        }

        /// Reset a fixed-buffer scope slot back to `.open` for reuse inside `ScopePool`.
        fn resetForReuse(self: *Self) void {
            if (self.run_arena) |*lease| {
                lease.resetAfterDrain();
                self.run_arena = null;
            }
            self.len = 0;
            self.state = .open;
        }

        /// Release owned finalizer storage and any un-drained `RunArena` lease.
        pub fn deinit(self: *Self) void {
            if (self.run_arena) |*lease| {
                lease.resetAfterDrain();
                self.run_arena = null;
            }
            if (self.owns_buffer and self.finalizers.len > 0) {
                if (self.allocator) |alloc| {
                    alloc.free(self.finalizers);
                }
            }
            self.finalizers = &.{};
            self.len = 0;
            self.state = .closed;
        }
    };
}

/// Fixed-capacity pool of `Scope(E, domain)` backed by `SlotPool` and a
/// contiguous finalizer table slab behind a private opaque handle.
pub fn ScopePool(comptime E: type, comptime domain: io_types.IoDomainId) type {
    return struct {
        const Self = @This();
        pub const io_domain: io_types.IoDomainId = domain;
        pub const ScopeType = Scope(E, domain);
        const Finalizer = ScopeType.Finalizer;
        const BackingPool = pool.SlotPool(ScopeType);

        const Inner = opaque {};

        const ControlSlabLayout = struct {
            finalizers_offset: usize,
            total_bytes: usize,
            slab_align: usize,
        };

        const InnerLayout = struct {
            slot_pool: BackingPool,
            finalizers_offset: usize,
            total_bytes: usize,
            slab_align: usize,
            finalizers_per_scope: usize,
            scope_count: usize,

            fn basePtr(self: *InnerLayout) [*]u8 {
                return @ptrCast(self);
            }

            fn finalizerSliceAt(self: *InnerLayout, index: usize) []Finalizer {
                if (self.finalizers_per_scope == 0) return &.{};
                const raw = self.basePtr() + self.finalizers_offset;
                const ptr: [*]Finalizer = @ptrCast(@alignCast(raw));
                const start = index * self.finalizers_per_scope;
                return ptr[start .. start + self.finalizers_per_scope];
            }
        };

        handle: *Inner,

        fn layoutPtr(handle: *Inner) *InnerLayout {
            return @ptrCast(@alignCast(handle));
        }

        fn toHandle(layout: *InnerLayout) *Inner {
            return @ptrCast(layout);
        }

        fn checkedAlignForward(offset: usize, alignment: usize) mem_types.MemoryError!usize {
            if (alignment == 0 or !std.math.isPowerOfTwo(alignment)) return error.InvalidLayout;
            const mask = alignment - 1;
            const bumped = std.math.add(usize, offset, mask) catch return error.ArithmeticOverflow;
            return bumped & ~mask;
        }

        fn computeControlSlabLayout(
            scope_count: usize,
            finalizers_per_scope: usize,
        ) mem_types.MemoryError!ControlSlabLayout {
            const slab_align = @max(@alignOf(InnerLayout), @alignOf(Finalizer));
            const finalizers_offset = try checkedAlignForward(@sizeOf(InnerLayout), @alignOf(Finalizer));
            const total_finalizers = std.math.mul(usize, scope_count, finalizers_per_scope) catch
                return error.ArithmeticOverflow;
            const finalizers_bytes = std.math.mul(usize, total_finalizers, @sizeOf(Finalizer)) catch
                return error.ArithmeticOverflow;
            const total_bytes = std.math.add(usize, finalizers_offset, finalizers_bytes) catch
                return error.ArithmeticOverflow;
            return .{
                .finalizers_offset = finalizers_offset,
                .total_bytes = total_bytes,
                .slab_align = slab_align,
            };
        }

        /// Exclusive checked-out lease over a pooled `Scope(E, domain)`.
        pub const Lease = struct {
            pub const effect_output_owner_witness = true;
            pub const effect_owned_payload = true;

            inner: BackingPool.Lease,

            pub fn scope(self: Lease) *ScopeType {
                return self.inner.valuePtr();
            }

            /// Reset the scope slot and return it to the pool. Safe to call more than once.
            pub fn release(self: *Lease) void {
                if (self.inner.inner == null) return;
                self.inner.valuePtr().resetForReuse();
                self.inner.release();
            }

            pub fn deinit(self: *Lease) void {
                self.release();
            }
        };

        /// Exact allocation specifications required for `scope_count` scopes with
        /// `finalizers_per_scope` fixed finalizer slots each.
        pub fn storageSpec(
            comptime scope_count: usize,
            comptime finalizers_per_scope: usize,
        ) [2]mem_types.AllocationSpec {
            return comptime blk: {
                const ctrl = computeControlSlabLayout(scope_count, finalizers_per_scope) catch {
                    @compileError("ScopePool.storageSpec overflowed usize");
                };
                break :blk .{
                    .{
                        .size = ctrl.total_bytes,
                        .alignment = ctrl.slab_align,
                    },
                    BackingPool.storageSpec(scope_count),
                };
            };
        }

        /// Prepare `scope_count` fixed-capacity scopes in pre-allocated storage.
        pub fn prepare(
            alloc: std.mem.Allocator,
            io_instance: std.Io,
            scope_count: usize,
            finalizers_per_scope: usize,
        ) mem_types.MemoryError!Self {
            const ctrl_layout = try computeControlSlabLayout(scope_count, finalizers_per_scope);
            const alignment = std.mem.Alignment.fromByteUnits(ctrl_layout.slab_align);
            const raw = alloc.rawAlloc(ctrl_layout.total_bytes, alignment, @returnAddress()) orelse
                return error.CollectionReservationFailed;
            const slab = raw[0..ctrl_layout.total_bytes];
            errdefer alloc.rawFree(slab, alignment, @returnAddress());

            const ctrl: *InnerLayout = @ptrCast(@alignCast(raw));
            ctrl.* = .{
                .slot_pool = undefined,
                .finalizers_offset = ctrl_layout.finalizers_offset,
                .total_bytes = ctrl_layout.total_bytes,
                .slab_align = ctrl_layout.slab_align,
                .finalizers_per_scope = finalizers_per_scope,
                .scope_count = scope_count,
            };

            const InitCtx = struct {
                layout: *InnerLayout,
                io: std.Io,
            };
            const initFn = struct {
                fn call(ctx: InitCtx, idx: usize) mem_types.MemoryError!ScopeType {
                    return ScopeType.initFixed(ctx.io, ctx.layout.finalizerSliceAt(idx));
                }
            }.call;

            ctrl.slot_pool = try BackingPool.prepare(
                alloc,
                scope_count,
                InitCtx{ .layout = ctrl, .io = io_instance },
                initFn,
            );

            return .{ .handle = toHandle(ctrl) };
        }

        /// Check out an open, reset `Scope(E, domain)` lease without allocating.
        pub fn tryCheckout(self: Self) mem_types.MemoryError!Lease {
            const lease = try layoutPtr(self.handle).slot_pool.tryCheckout();
            lease.valuePtr().resetForReuse();
            return .{ .inner = lease };
        }

        /// Close the pool to new checkouts while allowing active leases to release cleanly.
        pub fn close(self: Self) void {
            layoutPtr(self.handle).slot_pool.close();
        }

        /// Snapshot pool utilization and admission counters.
        pub fn usage(self: Self) pool.SlotPoolUsage {
            return layoutPtr(self.handle).slot_pool.usage();
        }

        /// Tear down the backing slot pool and free the contiguous finalizer slab.
        pub fn deinit(self: *Self, alloc: std.mem.Allocator) void {
            const ctrl = layoutPtr(self.handle);
            ctrl.slot_pool.deinit(alloc, ScopeType.deinit);
            const total_bytes = ctrl.total_bytes;
            const alignment = std.mem.Alignment.fromByteUnits(ctrl.slab_align);
            const raw: [*]u8 = @ptrCast(ctrl);
            alloc.rawFree(raw[0..total_bytes], alignment, @returnAddress());
            self.handle = undefined;
        }
    };
}

test "Scope LIFO drain runs finalizers strictly before RunArena resetAfterDrain" {
    const control_domain = comptime io_types.IoDomainId.named("control");
    const S = Scope(u32, control_domain);
    const SP = ScopePool(u32, control_domain);

    var threaded = std.Io.Threaded.init_single_threaded;
    const io = threaded.io();

    const arena_spec = comptime run_arena.RunArenaPool.storageSpec(1, 256);
    var arena_backing: [arena_spec.size + arena_spec.alignment]u8 = undefined;
    var arena_fba = std.heap.FixedBufferAllocator.init(&arena_backing);
    var arena_pool = try run_arena.RunArenaPool.prepare(arena_fba.allocator(), 1, 256);
    defer arena_pool.deinit(arena_fba.allocator());

    const sp_specs = comptime SP.storageSpec(1, 2);
    var sp_backing: [sp_specs[0].size + sp_specs[0].alignment + sp_specs[1].size + sp_specs[1].alignment]u8 = undefined;
    var sp_fba = std.heap.FixedBufferAllocator.init(&sp_backing);
    var scope_pool = try SP.prepare(sp_fba.allocator(), io, 1, 2);
    defer scope_pool.deinit(sp_fba.allocator());

    var lease = try scope_pool.tryCheckout();
    const sc = lease.scope();

    const arena_lease = try run_arena.InternalAccess.checkout(arena_pool);
    const scratch_slice = try arena_lease.view().allocator().alloc(u8, 4);
    @memcpy(scratch_slice, "live");
    sc.attachRunArena(arena_lease);

    const Log = struct {
        order: [2]u8 = .{ 0, 0 },
        len: usize = 0,
        scratch: []const u8,
        saw_live_scratch: bool = false,
    };
    const Step = struct {
        log: *Log,
        tag: u8,
        fail_code: ?u32 = null,
        fn run(ptr: *anyopaque) outcome.Exit(void, u32) {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.log.order[self.log.len] = self.tag;
            self.log.len += 1;
            if (std.mem.eql(u8, self.log.scratch, "live")) {
                self.log.saw_live_scratch = true;
            }
            if (self.fail_code) |code| {
                return .{ .fail = code };
            }
            return .{ .success = {} };
        }
    };

    var log: Log = .{ .scratch = scratch_slice };
    var first: Step = .{ .log = &log, .tag = 1 };
    var second: Step = .{ .log = &log, .tag = 2, .fail_code = 77 };

    try sc.register(.{ .data = @ptrCast(&first), .run = Step.run });
    try sc.register(.{ .data = @ptrCast(&second), .run = Step.run });
    try std.testing.expectError(error.CapacityExceeded, sc.register(.{ .data = @ptrCast(&first), .run = Step.run }));

    try std.testing.expectEqual(CloseAdmission.admitted, sc.admitClose());
    try std.testing.expectEqual(CloseAdmission.already_closing, sc.admitClose());

    var cleanup_storage = outcome.CleanupStorage(u32).init(null);
    defer cleanup_storage.deinit();
    sc.drain(&cleanup_storage);

    // LIFO order: second (2) ran before first (1), and arena was still live during finalizers.
    try std.testing.expectEqual(@as(usize, 2), log.len);
    try std.testing.expectEqual(@as(u8, 2), log.order[0]);
    try std.testing.expectEqual(@as(u8, 1), log.order[1]);
    try std.testing.expect(log.saw_live_scratch);
    try std.testing.expectEqual(@as(usize, 1), cleanup_storage.retained());

    // After drain completes, the RunArena has been reset and returned to the pool.
    try std.testing.expectEqual(@as(usize, 0), arena_pool.usage().active);
    try std.testing.expectEqual(CloseAdmission.closed, sc.admitClose());
    try std.testing.expectEqual(control_domain, S.io_domain);

    lease.release();
}
