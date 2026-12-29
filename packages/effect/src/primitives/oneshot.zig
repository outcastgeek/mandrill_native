//! Domain-tagged single-use `Oneshot(T, domain)` channel and fixed-capacity
//! `OneshotPool(T, domain)` backed by `SlotPool`.
//!
//! Sending on a closed receiver returns the original `T` without dropping or
//! copying it. A pooled channel slot is recycled only after BOTH `Sender` and
//! `Receiver` retire.

const std = @import("std");
const mem_types = @import("../memory/types.zig");
const mem_pool = @import("../memory/pool.zig");
const io_types = @import("../io/types.zig");
const outcome = @import("../core/outcome.zig");
const cancellation = @import("../core/cancellation.zig");

/// Domain-tagged single-use channel types (`Sender`, `Receiver`, `Pair`,
/// `SendResult`, `RecvError`) paired with `OneshotPool(T, domain)`.
pub fn Oneshot(comptime T: type, comptime domain: io_types.IoDomainId) type {
    return struct {
        /// Compile-time I/O domain tag preventing accidental cross-domain mixing.
        pub const io_domain: io_types.IoDomainId = domain;

        /// Result of a single-use `Sender.send`: returns the original `T` if
        /// the receiver already closed.
        pub const SendResult = union(enum) {
            sent,
            closed: T,
        };

        /// Error set returned by `Receiver.tryRecv` and `Receiver.recv`.
        pub const RecvError = error{
            Empty,
            Closed,
            Canceled,
        };

        const ChannelSlot = struct {
            io: std.Io,
            mutex: std.Io.Mutex,
            cond: std.Io.Condition,
            value: ?T,
            has_value: bool,
            sender_retired: bool,
            receiver_retired: bool,
        };

        const PoolType = mem_pool.SlotPool(ChannelSlot);
        const LeaseType = PoolType.Lease;

        /// Single-use sending half of a pooled oneshot channel.
        pub const Sender = struct {
            pub const io_domain: io_types.IoDomainId = domain;

            lease: LeaseType,
            active: bool,

            /// Sends `value` to the paired receiver and retires this sender.
            /// If the receiver has already closed, returns `.{ .closed = value }`
            /// with the original `T` intact and recycles the channel slot.
            pub fn send(self: *Sender, value: T) SendResult {
                if (!self.active) return .{ .closed = value };
                self.active = false;

                const slot = self.lease.valuePtr();
                const io = slot.io;
                slot.mutex.lockUncancelable(io);

                if (slot.receiver_retired) {
                    slot.sender_retired = true;
                    slot.mutex.unlock(io);
                    self.lease.release();
                    return .{ .closed = value };
                }

                slot.value = value;
                slot.has_value = true;
                slot.sender_retired = true;
                slot.cond.signal(io);
                slot.mutex.unlock(io);

                // Receiver is still active and will recycle the slot upon retiring.
                self.lease.inner = null;
                return .sent;
            }

            /// Closes the sender without sending a value, waking any blocked receiver.
            /// Recycles the channel slot if the receiver has already retired. Idempotent.
            pub fn close(self: *Sender) void {
                if (!self.active) return;
                self.active = false;

                const slot = self.lease.valuePtr();
                const io = slot.io;
                slot.mutex.lockUncancelable(io);

                slot.sender_retired = true;
                const both_retired = slot.receiver_retired;
                slot.cond.signal(io);
                slot.mutex.unlock(io);

                if (both_retired) {
                    self.lease.release();
                } else {
                    self.lease.inner = null;
                }
            }

            /// Alias for `close`.
            pub fn deinit(self: *Sender) void {
                self.close();
            }
        };

        /// Single-use receiving half of a pooled oneshot channel.
        pub const Receiver = struct {
            pub const io_domain: io_types.IoDomainId = domain;

            lease: LeaseType,
            active: bool,

            /// Attempts to receive the sent value without blocking.
            /// Retires this receiver (and recycles the slot if the sender also retired)
            /// upon receiving a value or observing `error.Closed`.
            pub fn tryRecv(self: *Receiver) RecvError!T {
                if (!self.active) return error.Closed;

                const slot = self.lease.valuePtr();
                const io = slot.io;
                slot.mutex.lockUncancelable(io);

                if (slot.has_value) {
                    const value = slot.value.?;
                    slot.value = null;
                    slot.has_value = false;
                    slot.receiver_retired = true;
                    const both_retired = slot.sender_retired;
                    slot.mutex.unlock(io);

                    self.active = false;
                    if (both_retired) {
                        self.lease.release();
                    } else {
                        self.lease.inner = null;
                    }
                    return value;
                }

                if (slot.sender_retired) {
                    slot.receiver_retired = true;
                    slot.mutex.unlock(io);

                    self.active = false;
                    self.lease.release();
                    return error.Closed;
                }

                slot.mutex.unlock(io);
                return error.Empty;
            }

            /// Blocks on the domain's `std.Io` until a value arrives, the sender closes,
            /// or `cancel` is requested.
            pub fn recv(
                self: *Receiver,
                cancel: ?*const cancellation.Cancellation,
            ) RecvError!T {
                if (!self.active) return error.Closed;
                if (cancel) |c| {
                    if (c.isRequested()) return error.Canceled;
                }

                const slot = self.lease.valuePtr();
                const io = slot.io;
                slot.mutex.lockUncancelable(io);

                while (true) {
                    if (slot.has_value) {
                        const value = slot.value.?;
                        slot.value = null;
                        slot.has_value = false;
                        slot.receiver_retired = true;
                        const both_retired = slot.sender_retired;
                        slot.mutex.unlock(io);

                        self.active = false;
                        if (both_retired) {
                            self.lease.release();
                        } else {
                            self.lease.inner = null;
                        }
                        return value;
                    }

                    if (slot.sender_retired) {
                        slot.receiver_retired = true;
                        slot.mutex.unlock(io);

                        self.active = false;
                        self.lease.release();
                        return error.Closed;
                    }

                    if (cancel) |c| {
                        if (c.isRequested()) {
                            slot.mutex.unlock(io);
                            return error.Canceled;
                        }
                    }

                    slot.cond.wait(io, &slot.mutex) catch {
                        slot.mutex.unlock(io);
                        return error.Canceled;
                    };
                }
            }

            /// Closes the receiver, discarding any unread value, and recycles the
            /// channel slot if the sender has already retired. Idempotent.
            pub fn close(self: *Receiver) void {
                if (!self.active) return;
                self.active = false;

                const slot = self.lease.valuePtr();
                const io = slot.io;
                slot.mutex.lockUncancelable(io);

                if (slot.has_value) {
                    if (slot.value) |*val| {
                        outcome.discardPayload(val);
                    }
                    slot.value = null;
                    slot.has_value = false;
                }
                slot.receiver_retired = true;
                const both_retired = slot.sender_retired;
                slot.mutex.unlock(io);

                if (both_retired) {
                    self.lease.release();
                } else {
                    self.lease.inner = null;
                }
            }

            /// Alias for `close`.
            pub fn deinit(self: *Receiver) void {
                self.close();
            }
        };

        /// Paired sender and receiver acquired from `OneshotPool.tryAcquire`.
        pub const Pair = struct {
            sender: Sender,
            receiver: Receiver,
        };
    };
}

/// Fixed-capacity pool of domain-tagged `Oneshot(T, domain)` channels backed by
/// a single contiguous `SlotPool` slab.
pub fn OneshotPool(comptime T: type, comptime domain: io_types.IoDomainId) type {
    const Channel = Oneshot(T, domain);
    const Slot = Channel.ChannelSlot;
    const BackingPool = mem_pool.SlotPool(Slot);

    return struct {
        const Self = @This();

        /// Compile-time I/O domain tag preventing accidental cross-domain mixing.
        pub const io_domain: io_types.IoDomainId = domain;

        pub const Sender = Channel.Sender;
        pub const Receiver = Channel.Receiver;
        pub const Pair = Channel.Pair;
        pub const SendResult = Channel.SendResult;
        pub const RecvError = Channel.RecvError;

        pool: BackingPool,
        io: std.Io,

        fn initSlot(io: std.Io, _: usize) mem_types.MemoryError!Slot {
            return .{
                .io = io,
                .mutex = .init,
                .cond = .init,
                .value = null,
                .has_value = false,
                .sender_retired = false,
                .receiver_retired = false,
            };
        }

        fn deinitSlot(slot: *Slot) void {
            if (slot.has_value) {
                if (slot.value) |*val| {
                    outcome.discardPayload(val);
                }
                slot.value = null;
                slot.has_value = false;
            }
        }

        /// Exact single-allocation specification for `count` pooled oneshot channels.
        pub fn storageSpec(comptime count: usize) mem_types.AllocationSpec {
            return BackingPool.storageSpec(count);
        }

        /// Allocates and initializes a fixed-capacity pool of `count` oneshot channels.
        pub fn prepare(
            alloc: std.mem.Allocator,
            io: std.Io,
            count: usize,
        ) mem_types.MemoryError!Self {
            const pool = try BackingPool.prepare(alloc, count, io, initSlot);
            return .{
                .pool = pool,
                .io = io,
            };
        }

        /// Acquires a fresh `(Sender, Receiver)` pair without allocating.
        pub fn tryAcquire(self: Self) mem_types.MemoryError!Pair {
            const lease = try self.pool.tryCheckout();
            const slot = lease.valuePtr();
            slot.* = .{
                .io = self.io,
                .mutex = .init,
                .cond = .init,
                .value = null,
                .has_value = false,
                .sender_retired = false,
                .receiver_retired = false,
            };
            return .{
                .sender = .{
                    .lease = lease,
                    .active = true,
                },
                .receiver = .{
                    .lease = lease,
                    .active = true,
                },
            };
        }

        /// Closes the pool to new acquisitions while allowing active channels to retire.
        pub fn close(self: Self) void {
            self.pool.close();
        }

        /// Returns a snapshot of pool capacity, utilization, and admission counters.
        pub fn usage(self: Self) mem_pool.SlotPoolUsage {
            return self.pool.usage();
        }

        /// Frees the backing slab. All acquired senders and receivers must have retired.
        pub fn deinit(self: *Self, alloc: std.mem.Allocator) void {
            self.pool.deinit(alloc, deinitSlot);
        }
    };
}

test "OneshotPool send/recv, closed receiver returns original T, and slot recycling" {
    const dom = comptime io_types.IoDomainId.named("oneshot_test");
    const Pool = OneshotPool(u64, dom);
    try std.testing.expectEqual(dom, Pool.io_domain);

    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const spec = Pool.storageSpec(1);
    var backing: [spec.size + spec.alignment]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&backing);

    var pool = try Pool.prepare(fba.allocator(), io, 1);
    defer pool.deinit(fba.allocator());

    // Normal send then recv: slot stays active until receiver also retires.
    var pair1 = try pool.tryAcquire();
    try std.testing.expectError(error.NoSlot, pool.tryAcquire());
    try std.testing.expectError(error.Empty, pair1.receiver.tryRecv());

    switch (pair1.sender.send(123)) {
        .sent => {},
        .closed => return error.TestUnexpectedResult,
    }
    try std.testing.expectEqual(@as(usize, 1), pool.usage().active);

    const got = try pair1.receiver.recv(null);
    try std.testing.expectEqual(@as(u64, 123), got);
    try std.testing.expectEqual(@as(usize, 0), pool.usage().active);

    // Closed receiver returns original T on send and recycles slot.
    var pair2 = try pool.tryAcquire();
    pair2.receiver.close();
    try std.testing.expectEqual(@as(usize, 1), pool.usage().active);

    switch (pair2.sender.send(999)) {
        .sent => return error.TestUnexpectedResult,
        .closed => |returned| try std.testing.expectEqual(@as(u64, 999), returned),
    }
    try std.testing.expectEqual(@as(usize, 0), pool.usage().active);

    // Closed sender causes receiver to observe error.Closed and recycle slot.
    var pair3 = try pool.tryAcquire();
    pair3.sender.close();
    try std.testing.expectError(error.Closed, pair3.receiver.tryRecv());
    try std.testing.expectEqual(@as(usize, 0), pool.usage().active);

    pool.close();
    try std.testing.expectError(error.Closed, pool.tryAcquire());
}
