//! Multi-resource atomic admission control separating ordinary work capacity
//! from reserved control/cleanup capacity.
//!
//! All reservations are atomic all-or-nothing under a spin gate. Once closed,
//! `reserve` refuses new work while `reserveControl` continues to succeed so
//! shutdown and cleanup paths can always claim their reserved control budget.

const std = @import("std");
const types = @import("types.zig");
const memory = @import("memory.zig");

/// Semantic unit of an admitted resource dimension.
pub const CapacityUnit = enum {
    bytes,
    slots,
    frames,
    finalizers,
    children,
    output_frames,
    connections,
    streams,
    dependency_slots,
};

/// Configured capacity split between ordinary work and reserved control/cleanup budget.
pub const ResourceCapacity = struct {
    unit: CapacityUnit,
    work: usize,
    control: usize,
};

/// Per-resource active and high-water utilization snapshot.
pub const ResourceUsage = struct {
    unit: CapacityUnit,
    work_capacity: usize,
    work_active: usize,
    work_high_water: usize,
    control_capacity: usize,
    control_active: usize,
    control_high_water: usize,
};

/// Snapshot of admission state across all `N` resource dimensions.
pub fn AdmissionUsage(comptime N: usize) type {
    return struct {
        resources: [N]ResourceUsage,
        closed: bool,
        attempts: usize,
        refusals: usize,
    };
}

/// Multi-dimensional atomic admission controller behind a private opaque handle.
pub fn Admission(comptime N: usize) type {
    return struct {
        const Self = @This();

        /// Private opaque handle so callers cannot construct or copy admission state by value.
        const Storage = opaque {};

        const StorageLayout = struct {
            gate: std.atomic.Value(bool),
            closed: bool,
            attempts: usize,
            refusals: usize,
            capacities: [N]ResourceCapacity,
            work_active: [N]usize,
            work_high_water: [N]usize,
            control_active: [N]usize,
            control_high_water: [N]usize,

            fn lock(self: *StorageLayout) void {
                while (self.gate.cmpxchgWeak(false, true, .acquire, .monotonic) != null) {
                    std.atomic.spinLoopHint();
                }
            }

            fn unlock(self: *StorageLayout) void {
                self.gate.store(false, .release);
            }
        };

        handle: *Storage,

        fn layoutPtr(handle: *Storage) *StorageLayout {
            return @ptrCast(@alignCast(handle));
        }

        fn toHandle(layout: *StorageLayout) *Storage {
            return @ptrCast(layout);
        }

        /// Exact storage footprint and alignment for the admission controller.
        pub fn storageSpec() types.AllocationSpec {
            return .{
                .size = @sizeOf(StorageLayout),
                .alignment = @alignOf(StorageLayout),
            };
        }

        /// Prepare an admission controller for `N` resource dimensions from `alloc`.
        pub fn prepare(
            alloc: std.mem.Allocator,
            capacities: [N]ResourceCapacity,
        ) types.MemoryError!Self {
            const ctrl = alloc.create(StorageLayout) catch return error.CollectionReservationFailed;
            ctrl.* = .{
                .gate = .init(false),
                .closed = false,
                .attempts = 0,
                .refusals = 0,
                .capacities = capacities,
                .work_active = @splat(0),
                .work_high_water = @splat(0),
                .control_active = @splat(0),
                .control_high_water = @splat(0),
            };
            return .{ .handle = toHandle(ctrl) };
        }

        /// Prepare an admission controller for `N` resource dimensions inside `preparing`'s `region`.
        pub fn prepareIn(
            preparing: *const memory.PreparingMemory,
            region: types.RegionId,
            capacities: [N]ResourceCapacity,
        ) types.MemoryError!Self {
            const alloc = try preparing.allocator(region);
            return prepare(alloc, capacities);
        }

        /// Atomically reserve both work and control capacity across all `N` dimensions.
        /// Fails with `error.Closed` after `close()` or `error.CapacityExceeded` if any
        /// dimension lacks available capacity (leaving all dimensions unchanged).
        pub fn reserve(
            self: Self,
            work: [N]usize,
            control: [N]usize,
        ) types.MemoryError!Bundle {
            const ctrl = layoutPtr(self.handle);
            ctrl.lock();
            defer ctrl.unlock();

            ctrl.attempts += 1;

            if (ctrl.closed) {
                ctrl.refusals += 1;
                return error.Closed;
            }

            for (0..N) |i| {
                const avail_work = ctrl.capacities[i].work - ctrl.work_active[i];
                if (work[i] > avail_work) {
                    ctrl.refusals += 1;
                    return error.CapacityExceeded;
                }
                const avail_control = ctrl.capacities[i].control - ctrl.control_active[i];
                if (control[i] > avail_control) {
                    ctrl.refusals += 1;
                    return error.CapacityExceeded;
                }
            }

            for (0..N) |i| {
                ctrl.work_active[i] += work[i];
                if (ctrl.work_active[i] > ctrl.work_high_water[i]) {
                    ctrl.work_high_water[i] = ctrl.work_active[i];
                }
                ctrl.control_active[i] += control[i];
                if (ctrl.control_active[i] > ctrl.control_high_water[i]) {
                    ctrl.control_high_water[i] = ctrl.control_active[i];
                }
            }

            return .{
                .storage = ctrl,
                .work = work,
                .control = control,
            };
        }

        /// Atomically reserve control/cleanup capacity across all `N` dimensions.
        /// Continues to succeed even after `close()` so shutdown paths remain progressable.
        pub fn reserveControl(
            self: Self,
            control: [N]usize,
        ) types.MemoryError!Bundle {
            const ctrl = layoutPtr(self.handle);
            ctrl.lock();
            defer ctrl.unlock();

            ctrl.attempts += 1;

            for (0..N) |i| {
                const avail_control = ctrl.capacities[i].control - ctrl.control_active[i];
                if (control[i] > avail_control) {
                    ctrl.refusals += 1;
                    return error.CapacityExceeded;
                }
            }

            for (0..N) |i| {
                ctrl.control_active[i] += control[i];
                if (ctrl.control_active[i] > ctrl.control_high_water[i]) {
                    ctrl.control_high_water[i] = ctrl.control_active[i];
                }
            }

            return .{
                .storage = ctrl,
                .work = @splat(0),
                .control = control,
            };
        }

        /// Close admission to new work reservations while keeping `reserveControl` open.
        pub fn close(self: Self) void {
            const ctrl = layoutPtr(self.handle);
            ctrl.lock();
            defer ctrl.unlock();
            ctrl.closed = true;
        }

        /// Snapshot current utilization and counters across all `N` resource dimensions.
        pub fn usage(self: Self) AdmissionUsage(N) {
            const ctrl = layoutPtr(self.handle);
            ctrl.lock();
            defer ctrl.unlock();

            var resources: [N]ResourceUsage = undefined;
            for (0..N) |i| {
                resources[i] = .{
                    .unit = ctrl.capacities[i].unit,
                    .work_capacity = ctrl.capacities[i].work,
                    .work_active = ctrl.work_active[i],
                    .work_high_water = ctrl.work_high_water[i],
                    .control_capacity = ctrl.capacities[i].control,
                    .control_active = ctrl.control_active[i],
                    .control_high_water = ctrl.control_high_water[i],
                };
            }

            return .{
                .resources = resources,
                .closed = ctrl.closed,
                .attempts = ctrl.attempts,
                .refusals = ctrl.refusals,
            };
        }

        /// Free the admission controller storage. All bundles must have been released first.
        pub fn deinit(self: *Self, alloc: std.mem.Allocator) void {
            const ctrl = layoutPtr(self.handle);
            for (0..N) |i| {
                std.debug.assert(ctrl.work_active[i] == 0);
                std.debug.assert(ctrl.control_active[i] == 0);
            }
            alloc.destroy(ctrl);
            self.handle = undefined;
        }

        /// Affine reservation bundle holding admitted work and control units.
        pub const Bundle = struct {
            storage: ?*StorageLayout,
            work: [N]usize,
            control: [N]usize,

            /// Return only the work units held by this bundle while retaining its control units.
            pub fn releaseWork(self: *Bundle) void {
                const ctrl = self.storage orelse return;
                var has_work = false;
                for (self.work) |w| {
                    if (w > 0) {
                        has_work = true;
                        break;
                    }
                }
                if (!has_work) return;

                ctrl.lock();
                defer ctrl.unlock();

                for (0..N) |i| {
                    std.debug.assert(ctrl.work_active[i] >= self.work[i]);
                    ctrl.work_active[i] -= self.work[i];
                    self.work[i] = 0;
                }
            }

            /// Carve a sub-bundle out of this bundle without touching the shared spin gate.
            /// Atomic all-or-nothing: if any requested dimension exceeds this bundle's holdings,
            /// returns `error.CapacityExceeded` and leaves this bundle unchanged.
            pub fn split(
                self: *Bundle,
                work: [N]usize,
                control: [N]usize,
            ) types.MemoryError!Bundle {
                const ctrl = self.storage orelse return error.Closed;

                for (0..N) |i| {
                    if (work[i] > self.work[i] or control[i] > self.control[i]) {
                        return error.CapacityExceeded;
                    }
                }

                for (0..N) |i| {
                    self.work[i] -= work[i];
                    self.control[i] -= control[i];
                }

                return .{
                    .storage = ctrl,
                    .work = work,
                    .control = control,
                };
            }

            /// Return all remaining work and control units held by this bundle.
            /// Safe to call more than once.
            pub fn deinit(self: *Bundle) void {
                const ctrl = self.storage orelse return;
                self.storage = null;

                ctrl.lock();
                defer ctrl.unlock();

                for (0..N) |i| {
                    std.debug.assert(ctrl.work_active[i] >= self.work[i]);
                    std.debug.assert(ctrl.control_active[i] >= self.control[i]);
                    ctrl.work_active[i] -= self.work[i];
                    ctrl.control_active[i] -= self.control[i];
                    self.work[i] = 0;
                    self.control[i] = 0;
                }
            }
        };
    };
}

test "Admission atomic reserve, split, releaseWork, and reserveControl after close" {
    const Adm = Admission(2);
    const spec = Adm.storageSpec();
    var backing: [spec.size + spec.alignment]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&backing);

    var adm = try Adm.prepare(fba.allocator(), .{
        .{ .unit = .frames, .work = 10, .control = 4 },
        .{ .unit = .finalizers, .work = 5, .control = 3 },
    });
    defer adm.deinit(fba.allocator());

    // Atomic all-or-nothing: second dimension overflows, first must remain untouched.
    try std.testing.expectError(error.CapacityExceeded, adm.reserve(.{ 8, 6 }, .{ 1, 0 }));
    try std.testing.expectEqual(@as(usize, 0), adm.usage().resources[0].work_active);
    try std.testing.expectEqual(@as(usize, 1), adm.usage().refusals);

    var b0 = try adm.reserve(.{ 6, 3 }, .{ 2, 1 });
    var b1 = try b0.split(.{ 2, 1 }, .{ 1, 0 });

    // Split exceeding remaining holdings fails atomically.
    try std.testing.expectError(error.CapacityExceeded, b0.split(.{ 5, 0 }, .{ 0, 0 }));

    b0.releaseWork();
    const u_mid = adm.usage();
    try std.testing.expectEqual(@as(usize, 2), u_mid.resources[0].work_active);
    try std.testing.expectEqual(@as(usize, 2), u_mid.resources[0].control_active);

    // Close blocks work reserve, but reserveControl still succeeds.
    adm.close();
    try std.testing.expectError(error.Closed, adm.reserve(.{ 1, 0 }, .{ 0, 0 }));

    var ctrl_bundle = try adm.reserveControl(.{ 2, 2 });
    try std.testing.expectEqual(@as(usize, 4), adm.usage().resources[0].control_active);
    try std.testing.expectError(error.CapacityExceeded, adm.reserveControl(.{ 1, 0 }));

    ctrl_bundle.deinit();
    b1.deinit();
    b0.deinit();
    b0.deinit(); // idempotent

    const u_end = adm.usage();
    try std.testing.expectEqual(@as(usize, 0), u_end.resources[0].work_active);
    try std.testing.expectEqual(@as(usize, 0), u_end.resources[0].control_active);
    try std.testing.expectEqual(@as(usize, 6), u_end.resources[0].work_high_water);
    try std.testing.expectEqual(@as(usize, 4), u_end.resources[0].control_high_water);
}
