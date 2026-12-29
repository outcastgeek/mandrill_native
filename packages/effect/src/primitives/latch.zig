//! Domain-tagged one-shot `Latch(domain)` synchronization gate.
//!
//! Backed by a single allocation behind a private opaque handle. Once opened,
//! all current and future waiters pass immediately without allocation.

const std = @import("std");
const mem_types = @import("../memory/types.zig");
const io_types = @import("../io/types.zig");
const cancellation = @import("../core/cancellation.zig");

/// Domain-tagged one-shot gate synchronized over `domain`'s `std.Io`.
pub fn Latch(comptime domain: io_types.IoDomainId) type {
    return struct {
        const Self = @This();

        /// Compile-time I/O domain tag preventing accidental cross-domain mixing.
        pub const io_domain: io_types.IoDomainId = domain;

        /// Private opaque handle preventing callers from constructing or copying storage.
        const Storage = opaque {};

        const InnerLayout = struct {
            io: std.Io,
            mutex: std.Io.Mutex,
            cond: std.Io.Condition,
            opened: std.atomic.Value(bool),
            waiters: usize,
        };

        handle: *Storage,

        fn layoutPtr(handle: *Storage) *InnerLayout {
            return @ptrCast(@alignCast(handle));
        }

        fn toHandle(inner: *InnerLayout) *Storage {
            return @ptrCast(inner);
        }

        /// Exact single-allocation specification for a `Latch`.
        pub fn storageSpec() mem_types.AllocationSpec {
            return mem_types.AllocationSpec.of(InnerLayout, 1);
        }

        /// Allocates and initializes a closed `Latch` in `alloc`.
        pub fn prepare(alloc: std.mem.Allocator, io: std.Io) mem_types.MemoryError!Self {
            const alignment = std.mem.Alignment.fromByteUnits(@alignOf(InnerLayout));
            const raw = alloc.rawAlloc(@sizeOf(InnerLayout), alignment, @returnAddress()) orelse
                return error.CollectionReservationFailed;

            const inner: *InnerLayout = @ptrCast(@alignCast(raw));
            inner.* = .{
                .io = io,
                .mutex = .init,
                .cond = .init,
                .opened = .init(false),
                .waiters = 0,
            };

            return .{ .handle = toHandle(inner) };
        }

        /// Permanently opens the latch and wakes all blocked waiters. Idempotent.
        pub fn open(self: Self) void {
            const inner = layoutPtr(self.handle);
            inner.mutex.lockUncancelable(inner.io);
            defer inner.mutex.unlock(inner.io);

            if (!inner.opened.load(.monotonic)) {
                inner.opened.store(true, .release);
                inner.cond.broadcast(inner.io);
            }
        }

        /// Returns whether the latch has been opened.
        pub fn isOpen(self: Self) bool {
            return layoutPtr(self.handle).opened.load(.acquire);
        }

        /// Blocks until the latch opens or `cancel` is requested.
        /// Returns `true` if opened, `false` if canceled before opening.
        pub fn wait(
            self: Self,
            cancel: ?*const cancellation.Cancellation,
        ) bool {
            const inner = layoutPtr(self.handle);
            if (inner.opened.load(.acquire)) return true;
            if (cancel) |c| {
                if (c.isRequested()) return false;
            }

            inner.mutex.lockUncancelable(inner.io);
            defer inner.mutex.unlock(inner.io);

            inner.waiters += 1;
            defer inner.waiters -= 1;

            while (!inner.opened.load(.acquire)) {
                if (cancel) |c| {
                    if (c.isRequested()) return false;
                }
                inner.cond.wait(inner.io, &inner.mutex) catch {
                    return inner.opened.load(.acquire);
                };
            }
            return true;
        }

        /// Frees the backing storage and invalidates `self`.
        /// All waiters must have exited before `deinit`.
        pub fn deinit(self: *Self, alloc: std.mem.Allocator) void {
            const inner = layoutPtr(self.handle);
            inner.mutex.lockUncancelable(inner.io);
            std.debug.assert(inner.waiters == 0);
            const io = inner.io;
            inner.mutex.unlock(io);

            const alignment = std.mem.Alignment.fromByteUnits(@alignOf(InnerLayout));
            const raw: [*]u8 = @ptrCast(inner);
            alloc.rawFree(raw[0..@sizeOf(InnerLayout)], alignment, @returnAddress());
            self.handle = undefined;
        }
    };
}

test "Latch open, isOpen, and cancelled wait" {
    const dom = comptime io_types.IoDomainId.named("latch_test");
    const L = Latch(dom);
    try std.testing.expectEqual(dom, L.io_domain);

    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const spec = L.storageSpec();
    var backing: [spec.size + spec.alignment]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&backing);

    var latch = try L.prepare(fba.allocator(), io);
    defer latch.deinit(fba.allocator());

    try std.testing.expect(!latch.isOpen());

    var cancel = cancellation.Cancellation.init();
    cancel.request();
    try std.testing.expect(!latch.wait(&cancel));

    latch.open();
    try std.testing.expect(latch.isOpen());
    try std.testing.expect(latch.wait(null));
    try std.testing.expect(latch.wait(&cancel));
}
