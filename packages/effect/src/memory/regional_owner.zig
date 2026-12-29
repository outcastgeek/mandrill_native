//! Counted shared ownership whose control header and payload reside strictly inside a RegionAllocator.
const std = @import("std");
const types = @import("types.zig");
const storage = @import("storage.zig");

/// Reference-counted immutable ownership allocated strictly inside a `RegionAllocator`.
/// The retained `RegionAllocator` outlives the payload so final teardown frees the exact header.
pub fn RegionalOwner(comptime T: type) type {
    return struct {
        const Self = @This();

        pub const effect_output_owner_witness = true;
        pub const effect_owned_payload = true;

        const Header = struct {
            references: std.atomic.Value(usize),
            region_alloc: storage.RegionAllocator,
            value: T,
        };

        header: ?*Header,

        /// Checked storage requirement for the inline control header and payload.
        pub fn storageSpec() types.AllocationSpec {
            return .{
                .size = @sizeOf(Header),
                .alignment = @alignOf(Header),
            };
        }

        /// Allocate and initialize a counted owner strictly from `region_alloc`.
        pub fn create(region_alloc: storage.RegionAllocator, value: T) types.MemoryError!Self {
            var alloc_copy = region_alloc;
            const std_alloc = alloc_copy.allocator();
            const header = std_alloc.create(Header) catch return error.CollectionReservationFailed;
            alloc_copy.header.retain();
            header.* = .{
                .references = .init(1),
                .region_alloc = alloc_copy,
                .value = value,
            };
            return .{ .header = header };
        }

        /// Retain another counted handle without allocating. Returns `error.OwnerLimit` on saturation.
        pub fn tryClone(self: *const Self) types.MemoryError!Self {
            const header = self.header orelse return error.Closed;
            var current = header.references.load(.monotonic);
            while (true) {
                if (current == 0) return error.Closed;
                if (current >= @as(usize, std.math.maxInt(isize))) return error.OwnerLimit;
                current = header.references.cmpxchgWeak(
                    current,
                    current + 1,
                    .monotonic,
                    .monotonic,
                ) orelse return .{ .header = header };
            }
        }

        /// Borrow the immutable payload while this counted owner remains live.
        pub fn borrow(self: *const Self) *const T {
            return &self.header.?.value;
        }

        /// Borrow the payload mutably only when this handle is the sole remaining owner.
        pub fn borrowMut(self: *Self) ?*T {
            const header = self.header orelse return null;
            if (header.references.load(.acquire) != 1) return null;
            return &header.value;
        }

        /// Report whether both handles retain the exact same control header.
        pub fn sameOwner(self: *const Self, other: *const Self) bool {
            return self.header != null and self.header == other.header;
        }

        /// Release this handle. When the final handle drops, runs `drop_fn` (if provided)
        /// and frees the header back to the original `RegionAllocator`.
        pub fn deinit(self: *Self, comptime drop_fn: ?*const fn (*T) void) void {
            const header = self.header orelse return;
            self.header = null;
            if (header.references.fetchSub(1, .acq_rel) != 1) {
                return;
            }
            // Copy allocator out before destroying payload or freeing header.
            var region_alloc = header.region_alloc;
            if (drop_fn) |f| {
                f(&header.value);
            }
            region_alloc.allocator().destroy(header);
            region_alloc.header.release();
        }
    };
}
