//! Explicit cross-domain I/O bridge with bounded zero-per-send-allocation
//! handoff channels backed by a declared `PreparingMemory` region.

const std = @import("std");
const mem_types = @import("../memory/types.zig");
const memory = @import("../memory/memory.zig");
const io_types = @import("types.zig");

/// Helper that extracts a `std.mem.Allocator` from `PreparingMemory` whether
/// `preparing.allocator(region)` returns `std.mem.Allocator` or
/// `MemoryError!std.mem.Allocator`.
fn regionAllocator(
    preparing: *const memory.PreparingMemory,
    region: mem_types.RegionId,
) mem_types.MemoryError!std.mem.Allocator {
    const raw = preparing.allocator(region);
    return switch (@typeInfo(@TypeOf(raw))) {
        .error_union => try raw,
        else => raw,
    };
}

/// Directed cross-domain I/O handoff bridge from `from` to `to`.
///
/// Constructing `IoBridge(d, d)` where `from == to` is rejected at compile time.
pub fn IoBridge(
    comptime from: io_types.IoDomainId,
    comptime to: io_types.IoDomainId,
) type {
    if (from == to) {
        @compileError("IoBridge requires distinct source and target IoDomainId values");
    }

    return struct {
        pub const source_domain: io_types.IoDomainId = from;
        pub const target_domain: io_types.IoDomainId = to;

        /// Bounded multi-producer/multi-consumer ring channel bridging values
        /// of type `T` from `source_domain` to `target_domain`.
        ///
        /// All backing storage is allocated once at `init` from the consumer's
        /// `PreparingMemory` in the declared `RegionId`. Zero heap allocation
        /// occurs on `send`, `trySend`, `recv`, or `tryRecv`.
        pub fn Channel(comptime T: type) type {
            const Slot = struct {
                sequence: std.atomic.Value(usize),
                value: T,
            };

            const StorageLayout = struct {
                allocator: std.mem.Allocator,
                slots: []Slot,
                enqueue_pos: std.atomic.Value(usize),
                dequeue_pos: std.atomic.Value(usize),
                closed: std.atomic.Value(bool),
                not_full_epoch: std.atomic.Value(u32),
                not_empty_epoch: std.atomic.Value(u32),
                waiter_lock: std.atomic.Value(bool),
                sender_io: ?std.Io,
                receiver_io: ?std.Io,

                fn lockWaiters(self: *@This()) void {
                    while (self.waiter_lock.cmpxchgWeak(false, true, .acquire, .monotonic) != null) {
                        std.atomic.spinLoopHint();
                    }
                }

                fn unlockWaiters(self: *@This()) void {
                    self.waiter_lock.store(false, .release);
                }

                fn registerSenderIo(self: *@This(), io: std.Io) void {
                    self.lockWaiters();
                    defer self.unlockWaiters();
                    self.sender_io = io;
                }

                fn registerReceiverIo(self: *@This(), io: std.Io) void {
                    self.lockWaiters();
                    defer self.unlockWaiters();
                    self.receiver_io = io;
                }

                fn wakeSenders(self: *@This(), max_waiters: u32) void {
                    _ = self.not_full_epoch.fetchAdd(1, .release);
                    self.lockWaiters();
                    const maybe_io = self.sender_io;
                    self.unlockWaiters();
                    if (maybe_io) |io| {
                        io.futexWake(u32, &self.not_full_epoch.raw, max_waiters);
                    }
                }

                fn wakeReceivers(self: *@This(), max_waiters: u32) void {
                    _ = self.not_empty_epoch.fetchAdd(1, .release);
                    self.lockWaiters();
                    const maybe_io = self.receiver_io;
                    self.unlockWaiters();
                    if (maybe_io) |io| {
                        io.futexWake(u32, &self.not_empty_epoch.raw, max_waiters);
                    }
                }
            };

            return struct {
                const Self = @This();
                const Storage = opaque {};

                handle: *Storage,

                /// Exact allocation specifications required in `region` for a
                /// channel of `cap` elements.
                pub fn allocationSpecs(cap: usize) [2]mem_types.AllocationSpec {
                    return .{
                        mem_types.AllocationSpec.of(StorageLayout, 1),
                        mem_types.AllocationSpec.slice(Slot, cap, 1),
                    };
                }

                /// Initializes a bounded handoff channel of `cap` slots backed
                /// strictly by `preparing`'s `region`.
                pub fn init(
                    preparing: *const memory.PreparingMemory,
                    region: mem_types.RegionId,
                    cap: usize,
                ) (mem_types.MemoryError || io_types.IoError)!Self {
                    if (cap == 0) return error.InvalidConfiguration;
                    const alloc = try regionAllocator(preparing, region);

                    const layout = alloc.create(StorageLayout) catch return error.BudgetExceeded;
                    errdefer alloc.destroy(layout);

                    const slots = alloc.alloc(Slot, cap) catch return error.BudgetExceeded;
                    errdefer alloc.free(slots);

                    for (slots, 0..) |*slot, i| {
                        slot.* = .{
                            .sequence = .init(i),
                            .value = undefined,
                        };
                    }

                    layout.* = .{
                        .allocator = alloc,
                        .slots = slots,
                        .enqueue_pos = .init(0),
                        .dequeue_pos = .init(0),
                        .closed = .init(false),
                        .not_full_epoch = .init(0),
                        .not_empty_epoch = .init(0),
                        .waiter_lock = .init(false),
                        .sender_io = null,
                        .receiver_io = null,
                    };

                    return .{ .handle = @ptrCast(layout) };
                }

                fn storage(self: Self) *StorageLayout {
                    return @ptrCast(@alignCast(self.handle));
                }

                /// Returns the fixed capacity of this channel.
                pub fn capacity(self: Self) usize {
                    return self.storage().slots.len;
                }

                /// Returns true once `close()` has been called.
                pub fn isClosed(self: Self) bool {
                    return self.storage().closed.load(.acquire);
                }

                /// Attempts to enqueue `value` without blocking.
                /// Returns `error.Closed` if closed or `error.CapacityExhausted` if full.
                pub fn trySend(self: *Self, value: T) io_types.IoError!void {
                    const st = self.storage();
                    var pos = st.enqueue_pos.load(.monotonic);
                    while (true) {
                        if (st.closed.load(.acquire)) return error.Closed;
                        const slot = &st.slots[pos % st.slots.len];
                        const seq = slot.sequence.load(.acquire);
                        const diff: isize = @as(isize, @bitCast(seq)) -% @as(isize, @bitCast(pos));
                        if (diff == 0) {
                            if (st.enqueue_pos.cmpxchgWeak(pos, pos +% 1, .monotonic, .monotonic)) |actual| {
                                pos = actual;
                            } else {
                                slot.value = value;
                                slot.sequence.store(pos +% 1, .release);
                                st.wakeReceivers(1);
                                return;
                            }
                        } else if (diff < 0) {
                            return error.CapacityExhausted;
                        } else {
                            pos = st.enqueue_pos.load(.monotonic);
                        }
                    }
                }

                /// Enqueues `value`, parking on `source_io` if the ring is full
                /// until space becomes available or the channel is closed.
                pub fn send(self: *Self, source_io: std.Io, value: T) io_types.IoError!void {
                    const st = self.storage();
                    st.registerSenderIo(source_io);
                    while (true) {
                        if (self.trySend(value)) |_| {
                            return;
                        } else |err| switch (err) {
                            error.CapacityExhausted => {},
                            else => return err,
                        }
                        const epoch = st.not_full_epoch.load(.acquire);
                        if (self.trySend(value)) |_| {
                            return;
                        } else |err| switch (err) {
                            error.CapacityExhausted => {
                                source_io.futexWait(u32, &st.not_full_epoch.raw, epoch) catch return error.Closed;
                            },
                            else => return err,
                        }
                    }
                }

                /// Attempts to dequeue the next value without blocking.
                /// Returns `null` if the ring is currently empty.
                pub fn tryRecv(self: *Self) ?T {
                    const st = self.storage();
                    var pos = st.dequeue_pos.load(.monotonic);
                    while (true) {
                        const slot = &st.slots[pos % st.slots.len];
                        const seq = slot.sequence.load(.acquire);
                        const diff: isize = @as(isize, @bitCast(seq)) -% @as(isize, @bitCast(pos +% 1));
                        if (diff == 0) {
                            if (st.dequeue_pos.cmpxchgWeak(pos, pos +% 1, .monotonic, .monotonic)) |actual| {
                                pos = actual;
                            } else {
                                const value = slot.value;
                                slot.sequence.store(pos +% st.slots.len, .release);
                                st.wakeSenders(1);
                                return value;
                            }
                        } else if (diff < 0) {
                            return null;
                        } else {
                            pos = st.dequeue_pos.load(.monotonic);
                        }
                    }
                }

                /// Dequeues the next value, parking on `target_io` if the ring
                /// is empty until an item arrives or the channel is closed and drained.
                pub fn recv(self: *Self, target_io: std.Io) io_types.IoError!T {
                    const st = self.storage();
                    st.registerReceiverIo(target_io);
                    while (true) {
                        if (self.tryRecv()) |value| return value;
                        if (st.closed.load(.acquire)) {
                            return self.tryRecv() orelse error.Closed;
                        }
                        const epoch = st.not_empty_epoch.load(.acquire);
                        if (self.tryRecv()) |value| return value;
                        if (st.closed.load(.acquire)) {
                            return self.tryRecv() orelse error.Closed;
                        }
                        target_io.futexWait(u32, &st.not_empty_epoch.raw, epoch) catch return error.Closed;
                    }
                }

                /// Closes the channel and wakes all blocked senders and receivers.
                pub fn close(self: *Self) void {
                    const st = self.storage();
                    st.closed.store(true, .release);
                    st.wakeSenders(std.math.maxInt(u32));
                    st.wakeReceivers(std.math.maxInt(u32));
                }

                /// Closes the channel, frees its backing storage back to its
                /// `PreparingMemory` region, and invalidates `self`.
                pub fn deinit(self: *Self) void {
                    self.close();
                    const st = self.storage();
                    const alloc = st.allocator;
                    alloc.free(st.slots);
                    alloc.destroy(st);
                    self.* = undefined;
                }
            };
        }
    };
}

test "IoBridge defines distinct directed domains and allocation specs" {
    const net_id = comptime io_types.IoDomainId.named("net");
    const cpu_id = comptime io_types.IoDomainId.named("cpu");
    const Bridge = IoBridge(net_id, cpu_id);
    try std.testing.expectEqual(net_id, Bridge.source_domain);
    try std.testing.expectEqual(cpu_id, Bridge.target_domain);

    const Ch = Bridge.Channel(u64);
    const specs = Ch.allocationSpecs(16);
    try std.testing.expect(specs[0].size > 0);
    try std.testing.expect(specs[1].size >= @sizeOf(u64) * 16);
}
