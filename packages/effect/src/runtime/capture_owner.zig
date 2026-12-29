//! Reference-counted capture ownership backed strictly by an explicit
//! `std.mem.Allocator` drawn from sealed `R.memory`.

const std = @import("std");
const outcomes = @import("../core/outcome.zig");

/// Reference-counted owner retaining a value of type `C` inside an explicit
/// `std.mem.Allocator` (drawn from `R.memory`).
pub fn Owner(comptime C: type) type {
    return struct {
        const Self = @This();

        pub const effect_output_owner_witness = true;
        pub const effect_owned_payload = true;
        pub const Value = C;

        const Control = struct {
            references: std.atomic.Value(usize),
            alloc: std.mem.Allocator,
            value: C,
        };

        control: ?*Control = null,

        /// Allocate and initialize a counted owner strictly inside `alloc`.
        pub fn create(alloc: std.mem.Allocator, value: C) error{OutOfMemory}!Self {
            const ctrl = alloc.create(Control) catch |err| {
                var abandoned = value;
                outcomes.discardPayload(&abandoned);
                return err;
            };
            ctrl.* = .{
                .references = .init(1),
                .alloc = alloc,
                .value = value,
            };
            return .{ .control = ctrl };
        }

        /// Increment the reference count of this owner in place.
        pub fn retain(self: *const Self) void {
            const ctrl = self.control orelse return;
            _ = ctrl.references.fetchAdd(1, .monotonic);
        }

        /// Increment the reference count and return a handle sharing ownership.
        pub fn retainClone(self: *const Self) Self {
            self.retain();
            return self.*;
        }

        /// Value of type `T` keeping this capture `Owner(C)` alive until released.
        pub fn Held(comptime T: type) type {
            return struct {
                pub const effect_output_owner_witness = true;
                pub const effect_owned_payload = true;
                pub const Value = T;
                pub const CaptureOwner = Self;

                owner: Self,
                value: T,

                pub fn clone(self: *const @This()) error{OutOfMemory}!@This() {
                    var copied_owner = try self.owner.clone();
                    errdefer copied_owner.deinit();
                    const copied_value = outcomes.clonePayload(self.value) catch return error.OutOfMemory;
                    return .{ .owner = copied_owner, .value = copied_value };
                }

                pub fn deinit(self: *@This()) void {
                    outcomes.discardPayload(&self.value);
                    self.owner.deinit();
                }
            };
        }

        /// Retain this owner alongside `value`, returning `Self.Held(@TypeOf(value))`.
        pub fn keep(self: *const Self, value: anytype) Self.Held(@TypeOf(value)) {
            return .{ .owner = self.retainClone(), .value = value };
        }

        /// Produce a new counted handle sharing ownership of the underlying value.
        pub fn clone(self: *const Self) error{OutOfMemory}!Self {
            const ctrl = self.control orelse return .{ .control = null };
            var current = ctrl.references.load(.monotonic);
            while (true) {
                if (current == 0 or current >= @as(usize, std.math.maxInt(isize))) {
                    return error.OutOfMemory;
                }
                current = ctrl.references.cmpxchgWeak(
                    current,
                    current + 1,
                    .monotonic,
                    .monotonic,
                ) orelse return .{ .control = ctrl };
            }
        }

        /// Borrow the immutable payload while this owner handle remains live.
        pub fn borrow(self: *const Self) *const C {
            return &self.control.?.value;
        }

        /// Return the explicit `std.mem.Allocator` backing this owner.
        pub fn allocator(self: *const Self) std.mem.Allocator {
            return self.control.?.alloc;
        }

        /// Release one reference. When the final reference drops, destroys the
        /// payload (if it defines `deinit(*C) void`) and frees the control block.
        /// Idempotent.
        pub fn deinit(self: *Self) void {
            const ctrl = self.control orelse return;
            self.control = null;
            if (ctrl.references.fetchSub(1, .acq_rel) != 1) return;
            const alloc = ctrl.alloc;
            outcomes.discardPayload(&ctrl.value);
            alloc.destroy(ctrl);
        }
    };
}

/// Owned payload wrapper retaining a value of type `T` via `Owner(T)`.
pub fn Held(comptime T: type) type {
    return struct {
        const Self = @This();

        pub const effect_output_owner_witness = true;
        pub const effect_owned_payload = true;
        pub const Value = T;

        owner: Owner(T),

        pub fn create(alloc: std.mem.Allocator, value: T) error{OutOfMemory}!Self {
            return .{ .owner = try Owner(T).create(alloc, value) };
        }

        pub fn fromOwner(owner: Owner(T)) Self {
            return .{ .owner = owner };
        }

        pub fn retain(self: *const Self) void {
            self.owner.retain();
        }

        pub fn clone(self: *const Self) error{OutOfMemory}!Self {
            return .{ .owner = try self.owner.clone() };
        }

        pub fn borrow(self: *const Self) *const T {
            return self.owner.borrow();
        }

        pub fn allocator(self: *const Self) std.mem.Allocator {
            return self.owner.allocator();
        }

        pub fn deinit(self: *Self) void {
            self.owner.deinit();
        }
    };
}

test "Owner and Held manage refcounted lifetime inside FixedBufferAllocator" {
    const Payload = struct {
        dropped: *usize,
        value: u64,

        pub fn deinit(self: *@This()) void {
            self.dropped.* += 1;
        }
    };

    var backing: [512]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&backing);
    var drops: usize = 0;

    var held = try Held(Payload).create(fba.allocator(), .{
        .dropped = &drops,
        .value = 99,
    });
    var cloned = try held.clone();

    try std.testing.expectEqual(@as(u64, 99), held.borrow().value);
    try std.testing.expectEqual(@as(u64, 99), cloned.borrow().value);

    held.deinit();
    try std.testing.expectEqual(@as(usize, 0), drops);

    cloned.deinit();
    try std.testing.expectEqual(@as(usize, 1), drops);
}
