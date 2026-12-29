//! Domain-tagged single-producer/multi-consumer latest-value `Watch(T, domain)`
//! channel backed by a separately provisioned retained-version `SlotPool`.
//!
//! `Watch` requires `version_capacity >= 2` so publishing a new value never
//! mutates a version currently borrowed by a `View`. When all retained version
//! slots are held by active `View`s, `Sender.publish(value)` refuses without
//! blocking or growing and returns the original `T` intact.

const std = @import("std");
const mem_types = @import("../memory/types.zig");
const mem_pool = @import("../memory/pool.zig");
const io_types = @import("../io/types.zig");
const outcome = @import("../core/outcome.zig");
const cancellation = @import("../core/cancellation.zig");

/// Error set returned by `Watch.Receiver.changed`.
pub const WatchError = error{
    Closed,
    Canceled,
};

fn checkedAlignForward(offset: usize, alignment: usize) mem_types.MemoryError!usize {
    if (alignment == 0 or !std.math.isPowerOfTwo(alignment)) return error.InvalidLayout;
    const mask = alignment - 1;
    const bumped = std.math.add(usize, offset, mask) catch return error.ArithmeticOverflow;
    return bumped & ~mask;
}

/// Domain-tagged latest-value watch channel with generation-tracked immutable
/// `View` borrows and bounded retained-version `SlotPool` storage.
pub fn Watch(comptime T: type, comptime domain: io_types.IoDomainId) type {
    return struct {
        const Self = @This();

        /// Compile-time I/O domain tag preventing accidental cross-domain mixing.
        pub const io_domain: io_types.IoDomainId = domain;

        /// Private opaque handle preventing callers from constructing or copying state.
        const Storage = opaque {};

        const Version = struct {
            generation: u64,
            value: T,
            initialized: bool,
        };

        const VersionPool = mem_pool.SlotPool(Version);
        const SharedVersion = mem_pool.SharedSlot(Version);

        /// Result of `Sender.publish(value)`. Returns the original `T` if all
        /// retained version slots are held (`refused`) or the watch is `closed`.
        pub const PublishResult = union(enum) {
            published: u64,
            refused: T,
            closed: T,
        };

        /// Escapable, reference-counted immutable view of a published version.
        /// Keeps its underlying version slot pinned until `release()` is called.
        pub const View = struct {
            pub const effect_output_owner_witness = true;
            pub const effect_owned_payload = true;

            slot: SharedVersion,
            version: u64,

            /// Immutable pointer to the retained payload value.
            pub fn valueConstPtr(self: View) *const T {
                return &self.slot.valueConstPtr().value;
            }

            /// Returns a copy of the retained payload value (for copyable `T`).
            pub fn value(self: View) T {
                return self.slot.valueConstPtr().value;
            }

            /// Generation number of this published version.
            pub fn generation(self: View) u64 {
                return self.version;
            }

            /// Increments the retained version reference count without allocating.
            pub fn tryClone(self: View) mem_types.MemoryError!View {
                return .{
                    .slot = try self.slot.tryClone(),
                    .version = self.version,
                };
            }

            /// Releases this borrowed view. When the final view and latest pointer
            /// drop a version, its slot returns to the retained-version `SlotPool`.
            pub fn release(self: *View) void {
                self.slot.release();
            }

            /// Alias for `release` for uniform `outcome.discardPayload` integration.
            pub fn deinit(self: *View) void {
                self.release();
            }
        };

        const InnerLayout = struct {
            io: std.Io,
            mutex: std.Io.Mutex,
            cond: std.Io.Condition,
            versions: VersionPool,
            current_slot: SharedVersion,
            latest_generation: u64,
            max_receivers: usize,
            active_receivers: usize,
            closed: bool,
        };

        /// Sending handle for publishing new immutable versions to a `Watch`.
        pub const Sender = struct {
            pub const io_domain: io_types.IoDomainId = domain;

            inner: *InnerLayout,

            /// Publishes `value` as the next generation and wakes all waiting receivers.
            /// If all retained version slots are currently pinned by live `View`s,
            /// returns `.{ .refused = value }` with the original `T` intact.
            pub fn publish(self: Sender, value: T) PublishResult {
                const inner = self.inner;
                const io = inner.io;
                inner.mutex.lockUncancelable(io);

                if (inner.closed) {
                    inner.mutex.unlock(io);
                    return .{ .closed = value };
                }

                var lease = inner.versions.tryCheckout() catch {
                    inner.mutex.unlock(io);
                    return .{ .refused = value };
                };

                const slot_ptr = lease.valuePtr();
                if (slot_ptr.initialized) {
                    outcome.discardPayload(&slot_ptr.value);
                    slot_ptr.initialized = false;
                }

                const next_gen = inner.latest_generation + 1;
                slot_ptr.* = .{
                    .generation = next_gen,
                    .value = value,
                    .initialized = true,
                };

                const new_shared = lease.share();
                var old_shared = inner.current_slot;
                inner.current_slot = new_shared;
                inner.latest_generation = next_gen;

                inner.cond.broadcast(io);
                inner.mutex.unlock(io);

                old_shared.release();
                return .{ .published = next_gen };
            }

            /// Closes the watch channel and wakes all blocked receivers.
            pub fn close(self: Sender) void {
                const inner = self.inner;
                inner.mutex.lockUncancelable(inner.io);
                defer inner.mutex.unlock(inner.io);

                inner.closed = true;
                inner.cond.broadcast(inner.io);
            }

            /// Returns the generation number of the latest published version.
            pub fn latestGeneration(self: Sender) u64 {
                const inner = self.inner;
                inner.mutex.lockUncancelable(inner.io);
                defer inner.mutex.unlock(inner.io);
                return inner.latest_generation;
            }

            /// Returns utilization counters for the retained-version `SlotPool`.
            pub fn versionUsage(self: Sender) mem_pool.SlotPoolUsage {
                return self.inner.versions.usage();
            }
        };

        /// Subscribed receiver tracking its last seen generation.
        pub const Receiver = struct {
            pub const io_domain: io_types.IoDomainId = domain;

            inner: *InnerLayout,
            seen_generation: u64,
            active: bool,

            /// Borrows an immutable `View` of the latest published version without
            /// advancing this receiver's seen generation.
            pub fn borrowLatest(self: *Receiver) mem_types.MemoryError!View {
                if (!self.active) return error.Closed;

                const inner = self.inner;
                inner.mutex.lockUncancelable(inner.io);
                defer inner.mutex.unlock(inner.io);

                const cloned = try inner.current_slot.tryClone();
                return .{
                    .slot = cloned,
                    .version = inner.latest_generation,
                };
            }

            /// Blocks on the domain's `std.Io` until a newer generation than
            /// `seen_generation` is published, the watch closes, or `cancel` is requested.
            /// Marks the newly observed generation as seen on success.
            pub fn changed(
                self: *Receiver,
                cancel: ?*const cancellation.Cancellation,
            ) WatchError!void {
                if (!self.active) return error.Closed;
                if (cancel) |c| {
                    if (c.isRequested()) return error.Canceled;
                }

                const inner = self.inner;
                inner.mutex.lockUncancelable(inner.io);
                defer inner.mutex.unlock(inner.io);

                while (true) {
                    if (inner.latest_generation != self.seen_generation) {
                        self.seen_generation = inner.latest_generation;
                        return;
                    }
                    if (inner.closed) return error.Closed;
                    if (cancel) |c| {
                        if (c.isRequested()) return error.Canceled;
                    }
                    inner.cond.wait(inner.io, &inner.mutex) catch return error.Canceled;
                }
            }

            /// Marks the current latest generation as seen without blocking.
            pub fn markSeen(self: *Receiver) void {
                if (!self.active) return;

                const inner = self.inner;
                inner.mutex.lockUncancelable(inner.io);
                defer inner.mutex.unlock(inner.io);
                self.seen_generation = inner.latest_generation;
            }

            /// Returns whether a newer generation has been published since last seen.
            pub fn hasChanged(self: *const Receiver) bool {
                if (!self.active) return false;

                const inner = self.inner;
                inner.mutex.lockUncancelable(inner.io);
                defer inner.mutex.unlock(inner.io);
                return inner.latest_generation != self.seen_generation;
            }

            /// Unsubscribes this receiver and decrements the active receiver count. Idempotent.
            pub fn release(self: *Receiver) void {
                if (!self.active) return;
                self.active = false;

                const inner = self.inner;
                inner.mutex.lockUncancelable(inner.io);
                defer inner.mutex.unlock(inner.io);
                std.debug.assert(inner.active_receivers > 0);
                inner.active_receivers -= 1;
            }

            /// Alias for `release`.
            pub fn deinit(self: *Receiver) void {
                self.release();
            }
        };

        handle: *Storage,

        fn layoutPtr(handle: *Storage) *InnerLayout {
            return @ptrCast(@alignCast(handle));
        }

        fn toHandle(inner: *InnerLayout) *Storage {
            return @ptrCast(inner);
        }

        fn deinitVersion(ver: *Version) void {
            if (ver.initialized) {
                outcome.discardPayload(&ver.value);
                ver.initialized = false;
            }
        }

        /// Exact allocation specification for the separately provisioned retained-version
        /// `SlotPool`. Requires `version_capacity >= 2`.
        pub fn versionPoolSpec(comptime version_capacity: usize) mem_types.AllocationSpec {
            if (version_capacity < 2) {
                @compileError("Watch requires version_capacity >= 2");
            }
            return VersionPool.storageSpec(version_capacity);
        }

        /// Exact separate allocation specifications for the `Watch` header and
        /// its retained-version `SlotPool`. Requires `version_capacity >= 2`.
        pub fn totalStorageSpec(comptime version_capacity: usize) [2]mem_types.AllocationSpec {
            if (version_capacity < 2) {
                @compileError("Watch requires version_capacity >= 2");
            }
            return .{
                mem_types.AllocationSpec.of(InnerLayout, 1),
                VersionPool.storageSpec(version_capacity),
            };
        }

        /// Exact combined allocation specification for the `Watch` header and its
        /// separately provisioned retained-version `SlotPool`.
        /// Requires `version_capacity >= 2`.
        pub fn storageSpec(
            comptime version_capacity: usize,
            comptime max_receivers: usize,
        ) mem_types.AllocationSpec {
            return comptime blk: {
                _ = max_receivers;
                if (version_capacity < 2) {
                    @compileError("Watch requires version_capacity >= 2");
                }
                const pool_spec = VersionPool.storageSpec(version_capacity);
                const header_padded = checkedAlignForward(@sizeOf(InnerLayout), pool_spec.alignment) catch {
                    @compileError("Watch.storageSpec overflowed usize");
                };
                const total = std.math.add(usize, header_padded, pool_spec.size) catch {
                    @compileError("Watch.storageSpec overflowed usize");
                };
                break :blk .{
                    .size = total,
                    .alignment = @max(@alignOf(InnerLayout), pool_spec.alignment),
                };
            };
        }

        /// Allocates and initializes a `Watch` with `version_capacity` (>= 2) retained
        /// version slots, `max_receivers` receiver budget, and `initial` value at generation 1.
        pub fn prepare(
            alloc: std.mem.Allocator,
            io: std.Io,
            version_capacity: usize,
            max_receivers: usize,
            initial: T,
        ) mem_types.MemoryError!Self {
            var init_val = initial;
            var init_moved = false;
            errdefer {
                if (!init_moved) {
                    outcome.discardPayload(&init_val);
                }
            }

            if (version_capacity < 2) return error.InvalidLayout;

            const header_align = std.mem.Alignment.fromByteUnits(@alignOf(InnerLayout));
            const raw = alloc.rawAlloc(@sizeOf(InnerLayout), header_align, @returnAddress()) orelse
                return error.CollectionReservationFailed;
            errdefer alloc.rawFree(raw[0..@sizeOf(InnerLayout)], header_align, @returnAddress());

            var versions = try VersionPool.prepareZeroed(alloc, version_capacity);
            errdefer versions.deinit(alloc, deinitVersion);

            var lease = try versions.tryCheckout();
            lease.valuePtr().* = .{
                .generation = 1,
                .value = init_val,
                .initialized = true,
            };
            init_moved = true;
            const current_slot = lease.share();

            const inner: *InnerLayout = @ptrCast(@alignCast(raw));
            inner.* = .{
                .io = io,
                .mutex = .init,
                .cond = .init,
                .versions = versions,
                .current_slot = current_slot,
                .latest_generation = 1,
                .max_receivers = max_receivers,
                .active_receivers = 0,
                .closed = false,
            };

            return .{ .handle = toHandle(inner) };
        }

        /// Returns a `Sender` handle for publishing values to this watch.
        pub fn sender(self: Self) Sender {
            return .{ .inner = layoutPtr(self.handle) };
        }

        /// Subscribes a new `Receiver` starting at the current latest generation.
        /// Fails with `error.NoSlot` if `max_receivers` is reached, or `error.Closed`.
        pub fn subscribe(self: Self) mem_types.MemoryError!Receiver {
            const inner = layoutPtr(self.handle);
            inner.mutex.lockUncancelable(inner.io);
            defer inner.mutex.unlock(inner.io);

            if (inner.closed) return error.Closed;
            if (inner.active_receivers >= inner.max_receivers) return error.NoSlot;

            inner.active_receivers += 1;
            return .{
                .inner = inner,
                .seen_generation = inner.latest_generation,
                .active = true,
            };
        }

        /// Closes the watch channel and wakes all waiting receivers.
        pub fn close(self: Self) void {
            self.sender().close();
        }

        /// Returns utilization counters for the retained-version `SlotPool`.
        pub fn versionUsage(self: Self) mem_pool.SlotPoolUsage {
            return layoutPtr(self.handle).versions.usage();
        }

        /// Releases the retained latest version, tears down the version pool,
        /// frees header storage, and invalidates `self`.
        /// All `Receiver`s and `View`s must have been released before `deinit`.
        pub fn deinit(self: *Self, alloc: std.mem.Allocator) void {
            const inner = layoutPtr(self.handle);
            inner.mutex.lockUncancelable(inner.io);
            std.debug.assert(inner.active_receivers == 0);
            inner.closed = true;
            const io = inner.io;
            inner.mutex.unlock(io);

            inner.current_slot.release();
            inner.versions.close();
            inner.versions.deinit(alloc, deinitVersion);

            const header_align = std.mem.Alignment.fromByteUnits(@alignOf(InnerLayout));
            const raw: [*]u8 = @ptrCast(inner);
            alloc.rawFree(raw[0..@sizeOf(InnerLayout)], header_align, @returnAddress());
            self.handle = undefined;
        }
    };
}

test "Watch publish, version pinning refusal returning original T, changed, and markSeen" {
    const dom = comptime io_types.IoDomainId.named("watch_test");
    const W = Watch(u64, dom);
    try std.testing.expectEqual(dom, W.io_domain);

    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const spec = W.storageSpec(2, 2);
    var backing: [spec.size + spec.alignment]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&backing);

    var w = try W.prepare(fba.allocator(), io, 2, 2, 100);
    defer w.deinit(fba.allocator());

    const tx = w.sender();
    var rx1 = try w.subscribe();
    defer rx1.release();
    var rx2 = try w.subscribe();
    defer rx2.release();
    try std.testing.expectError(error.NoSlot, w.subscribe());

    // Pin initial version (slot 0).
    var v1 = try rx1.borrowLatest();
    try std.testing.expectEqual(@as(u64, 100), v1.value());
    try std.testing.expectEqual(@as(u64, 1), v1.generation());

    // Publish generation 2 (uses slot 1; slot 0 stays pinned by v1).
    switch (tx.publish(200)) {
        .published => |gen| try std.testing.expectEqual(@as(u64, 2), gen),
        else => return error.TestUnexpectedResult,
    }

    // Both version slots are now occupied (slot 0 by v1, slot 1 by latest):
    // publishing must refuse and return original T = 300.
    switch (tx.publish(300)) {
        .refused => |returned| try std.testing.expectEqual(@as(u64, 300), returned),
        else => return error.TestUnexpectedResult,
    }

    // rx1 sees change immediately; rx2 marks seen without blocking.
    try std.testing.expect(rx1.hasChanged());
    try rx1.changed(null);
    try std.testing.expect(!rx1.hasChanged());

    rx2.markSeen();
    try std.testing.expect(!rx2.hasChanged());

    // Releasing v1 frees slot 0, allowing generation 3 to publish.
    v1.release();
    switch (tx.publish(300)) {
        .published => |gen| try std.testing.expectEqual(@as(u64, 3), gen),
        else => return error.TestUnexpectedResult,
    }

    var v3 = try rx2.borrowLatest();
    defer v3.release();
    try std.testing.expectEqual(@as(u64, 300), v3.value());
    try std.testing.expectEqual(@as(u64, 3), v3.generation());

    var cancel = cancellation.Cancellation.init();
    cancel.request();
    rx1.markSeen();
    try std.testing.expectError(error.Canceled, rx1.changed(&cancel));
}
