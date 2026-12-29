//! Domain-tagged concurrent reference primitives: `AtomicRef`, `Ref`,
//! `SynchronizedRef`, and `SubscriptionRef`.
//!
//! `Ref.modify`, `SynchronizedRef.modify`, and `SubscriptionRef.modify` infer
//! the returned result type and verify the replacement field type at comptime
//! using Zig 0.17.1 `@typeInfo(T).@"struct".field_names` / `field_types`.

const std = @import("std");
const mem_types = @import("../memory/types.zig");
const io_types = @import("../io/types.zig");
const outcome = @import("../core/outcome.zig");
const cancellation = @import("../core/cancellation.zig");
const pubsub = @import("pubsub.zig");

const ModifyInfo = struct {
    result_type: type,
    replacement_field: []const u8,
    arity: usize,
};

fn inspectModifyFn(comptime T: type, comptime FnType: type) ModifyInfo {
    comptime {
        const fn_info = switch (@typeInfo(FnType)) {
            .@"fn" => |info| info,
            .pointer => |ptr| switch (@typeInfo(ptr.child)) {
                .@"fn" => |info| info,
                else => @compileError("modify expects a function or function pointer, got " ++ @typeName(FnType)),
            },
            else => @compileError("modify expects a function or function pointer, got " ++ @typeName(FnType)),
        };

        if (fn_info.param_types.len != 1 and fn_info.param_types.len != 2) {
            @compileError("modify callback must take (T) or (Ctx, T)");
        }

        const Ret = fn_info.return_type orelse
            @compileError("modify callback must have a concrete return type");
        const ret_info = switch (@typeInfo(Ret)) {
            .@"struct" => |info| info,
            else => @compileError("modify callback must return a struct with 'result' and 'replacement' (or 'next') fields, got " ++ @typeName(Ret)),
        };

        var result_type: ?type = null;
        var replacement_field: ?[]const u8 = null;

        for (ret_info.field_names, ret_info.field_types, ret_info.field_attrs) |name, F, attrs| {
            if (attrs.@"comptime") continue;
            if (std.mem.eql(u8, name, "result")) {
                result_type = F;
            } else if (std.mem.eql(u8, name, "replacement") or std.mem.eql(u8, name, "next")) {
                if (F != T) {
                    @compileError("modify return field '" ++ name ++ "' must have type " ++ @typeName(T) ++ ", got " ++ @typeName(F));
                }
                replacement_field = name;
            }
        }

        if (result_type == null) {
            @compileError("modify return struct " ++ @typeName(Ret) ++ " is missing required 'result' field");
        }
        if (replacement_field == null) {
            @compileError("modify return struct " ++ @typeName(Ret) ++ " is missing required 'replacement' (or 'next') field of type " ++ @typeName(T));
        }

        return .{
            .result_type = result_type.?,
            .replacement_field = replacement_field.?,
            .arity = fn_info.param_types.len,
        };
    }
}

fn inspectUpdateArity(comptime FnType: type) usize {
    comptime {
        const fn_info = switch (@typeInfo(FnType)) {
            .@"fn" => |info| info,
            .pointer => |ptr| switch (@typeInfo(ptr.child)) {
                .@"fn" => |info| info,
                else => @compileError("update expects a function or function pointer, got " ++ @typeName(FnType)),
            },
            else => @compileError("update expects a function or function pointer, got " ++ @typeName(FnType)),
        };
        if (fn_info.param_types.len != 1 and fn_info.param_types.len != 2) {
            @compileError("update callback must take (T) or (Ctx, T)");
        }
        return fn_info.params.len;
    }
}

/// Lock-free atomic wrapper for copyable, non-owning values of type `T`.
pub fn AtomicRef(comptime T: type) type {
    comptime {
        if (outcome.ownsPayload(T)) {
            @compileError("AtomicRef cannot store owning payload type " ++ @typeName(T) ++ "; use Ref or SynchronizedRef");
        }
    }

    return struct {
        const Self = @This();

        raw: std.atomic.Value(T),

        pub fn init(initial: T) Self {
            return .{ .raw = .init(initial) };
        }

        pub fn get(self: *const Self) T {
            return self.raw.load(.acquire);
        }

        pub fn set(self: *Self, next: T) void {
            self.raw.store(next, .release);
        }

        pub fn swap(self: *Self, next: T) T {
            return self.raw.swap(next, .acq_rel);
        }

        /// Atomically replace `expected` with `replacement`.
        /// Returns `null` on success, or the observed current value on mismatch.
        pub fn compareAndSwap(self: *Self, expected: T, replacement: T) ?T {
            return self.raw.cmpxchgStrong(expected, replacement, .acq_rel, .acquire);
        }
    };
}

/// Domain-tagged mutex-protected mutable reference with comptime-checked `modify`.
pub fn Ref(comptime T: type, comptime domain: io_types.IoDomainId) type {
    const GetReturn = if (outcome.ownsPayload(T)) outcome.CloneError!T else T;

    return struct {
        const Self = @This();

        pub const io_domain: io_types.IoDomainId = domain;

        io: std.Io,
        mutex: std.Io.Mutex,
        value: T,

        pub fn init(io: std.Io, initial: T) Self {
            return .{
                .io = io,
                .mutex = .init,
                .value = initial,
            };
        }

        pub fn deinit(self: *Self) void {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            outcome.discardPayload(&self.value);
        }

        /// Read the current value (cloning owned payloads when `ownsPayload(T)` is true).
        pub fn get(self: *Self) GetReturn {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (comptime outcome.ownsPayload(T)) {
                return try outcome.clonePayload(self.value);
            }
            return self.value;
        }

        /// Replace the current value, discarding any previously owned payload.
        pub fn set(self: *Self, next: T) void {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            var previous = self.value;
            self.value = next;
            outcome.discardPayload(&previous);
        }

        /// Atomically replace the stored value with `func(current)` or `func(ctx, current)`.
        pub fn update(self: *Self, ctx: anytype, comptime func: anytype) void {
            const arity = comptime inspectUpdateArity(@TypeOf(func));
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            self.value = if (arity == 1) func(self.value) else func(ctx, self.value);
        }

        /// Atomically transform the stored value and return the inferred `.result` field,
        /// verifying at comptime that the callback returns a `.replacement` (or `.next`)
        /// field of exact type `T`.
        pub fn modify(
            self: *Self,
            ctx: anytype,
            comptime func: anytype,
        ) inspectModifyFn(T, @TypeOf(func)).result_type {
            const info = comptime inspectModifyFn(T, @TypeOf(func));
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);

            const out = if (info.arity == 1) func(self.value) else func(ctx, self.value);
            self.value = @field(out, info.replacement_field);
            return out.result;
        }
    };
}

/// Domain-tagged reference with strictly serialized read-modify-write operations.
/// Readers take only a short state lock and never block behind an in-progress
/// serialized `update` or `modify` callback.
pub fn SynchronizedRef(comptime T: type, comptime domain: io_types.IoDomainId) type {
    const GetReturn = if (outcome.ownsPayload(T)) outcome.CloneError!T else T;

    return struct {
        const Self = @This();

        pub const io_domain: io_types.IoDomainId = domain;

        io: std.Io,
        update_mutex: std.Io.Mutex,
        state_mutex: std.Io.Mutex,
        value: T,

        pub fn init(io: std.Io, initial: T) Self {
            return .{
                .io = io,
                .update_mutex = .init,
                .state_mutex = .init,
                .value = initial,
            };
        }

        pub fn deinit(self: *Self) void {
            self.update_mutex.lockUncancelable(self.io);
            defer self.update_mutex.unlock(self.io);
            self.state_mutex.lockUncancelable(self.io);
            defer self.state_mutex.unlock(self.io);
            outcome.discardPayload(&self.value);
        }

        pub fn get(self: *Self) GetReturn {
            self.state_mutex.lockUncancelable(self.io);
            defer self.state_mutex.unlock(self.io);
            if (comptime outcome.ownsPayload(T)) {
                return try outcome.clonePayload(self.value);
            }
            return self.value;
        }

        pub fn set(self: *Self, next: T) void {
            self.update_mutex.lockUncancelable(self.io);
            defer self.update_mutex.unlock(self.io);

            self.state_mutex.lockUncancelable(self.io);
            var previous = self.value;
            self.value = next;
            self.state_mutex.unlock(self.io);

            outcome.discardPayload(&previous);
        }

        pub fn update(self: *Self, ctx: anytype, comptime func: anytype) void {
            const arity = comptime inspectUpdateArity(@TypeOf(func));
            self.update_mutex.lockUncancelable(self.io);
            defer self.update_mutex.unlock(self.io);

            self.state_mutex.lockUncancelable(self.io);
            const current = self.value;
            self.state_mutex.unlock(self.io);

            const next = if (arity == 1) func(current) else func(ctx, current);

            self.state_mutex.lockUncancelable(self.io);
            self.value = next;
            self.state_mutex.unlock(self.io);
        }

        pub fn modify(
            self: *Self,
            ctx: anytype,
            comptime func: anytype,
        ) inspectModifyFn(T, @TypeOf(func)).result_type {
            const info = comptime inspectModifyFn(T, @TypeOf(func));
            self.update_mutex.lockUncancelable(self.io);
            defer self.update_mutex.unlock(self.io);

            self.state_mutex.lockUncancelable(self.io);
            const current = self.value;
            self.state_mutex.unlock(self.io);

            const out = if (info.arity == 1) func(current) else func(ctx, current);

            self.state_mutex.lockUncancelable(self.io);
            self.value = @field(out, info.replacement_field);
            self.state_mutex.unlock(self.io);

            return out.result;
        }
    };
}

/// Domain-tagged reference that publishes every committed state change in
/// linearizable commit order to a fixed-capacity `PubSub(T, domain)` subscriber ring.
pub fn SubscriptionRef(comptime T: type, comptime domain: io_types.IoDomainId) type {
    const Bus = pubsub.PubSub(T, domain);
    const GetReturn = if (outcome.ownsPayload(T)) outcome.CloneError!T else T;

    return struct {
        const Self = @This();

        pub const io_domain: io_types.IoDomainId = domain;
        pub const Subscription = pubsub.Subscription;
        pub const PublishError = pubsub.PubSubError || outcome.CloneError;

        const Inner = opaque {};

        const InnerLayout = struct {
            io: std.Io,
            update_mutex: std.Io.Mutex,
            state_mutex: std.Io.Mutex,
            value: T,
            bus: Bus,
        };

        handle: *Inner,

        fn layoutPtr(handle: *Inner) *InnerLayout {
            return @ptrCast(@alignCast(handle));
        }

        /// Exact allocation specs for the `SubscriptionRef` header and its fixed subscriber ring.
        pub fn storageSpecs(
            comptime capacity: usize,
            comptime max_subscribers: usize,
        ) [2]mem_types.AllocationSpec {
            return .{
                mem_types.AllocationSpec.of(InnerLayout, 1),
                Bus.storageSpec(capacity, max_subscribers),
            };
        }

        /// Prepare a `SubscriptionRef` backed by a fixed subscriber ring of `capacity`
        /// entries and `max_subscribers` subscriber slots.
        pub fn prepare(
            alloc: std.mem.Allocator,
            io: std.Io,
            initial: T,
            capacity: usize,
            max_subscribers: usize,
            overflow: pubsub.Overflow,
        ) (mem_types.MemoryError || pubsub.PubSubError)!Self {
            const inner = alloc.create(InnerLayout) catch return error.CollectionReservationFailed;
            errdefer alloc.destroy(inner);

            const bus = try Bus.prepare(alloc, io, capacity, max_subscribers, overflow);
            inner.* = .{
                .io = io,
                .update_mutex = .init,
                .state_mutex = .init,
                .value = initial,
                .bus = bus,
            };
            return .{ .handle = @ptrCast(inner) };
        }

        pub fn get(self: Self) GetReturn {
            const inner = layoutPtr(self.handle);
            inner.state_mutex.lockUncancelable(inner.io);
            defer inner.state_mutex.unlock(inner.io);
            if (comptime outcome.ownsPayload(T)) {
                return try outcome.clonePayload(inner.value);
            }
            return inner.value;
        }

        fn publishCommittedLocked(
            inner: *InnerLayout,
            cancel: ?*cancellation.Cancellation,
        ) PublishError!bool {
            inner.state_mutex.lockUncancelable(inner.io);
            const snapshot = outcome.clonePayload(inner.value) catch |err| {
                inner.state_mutex.unlock(inner.io);
                return err;
            };
            inner.state_mutex.unlock(inner.io);
            return try inner.bus.publish(snapshot, cancel);
        }

        /// Commit `next` and publish the committed value to subscribers.
        pub fn set(
            self: Self,
            next: T,
            cancel: ?*cancellation.Cancellation,
        ) PublishError!bool {
            const inner = layoutPtr(self.handle);
            inner.update_mutex.lockUncancelable(inner.io);
            defer inner.update_mutex.unlock(inner.io);

            inner.state_mutex.lockUncancelable(inner.io);
            var previous = inner.value;
            inner.value = next;
            inner.state_mutex.unlock(inner.io);
            outcome.discardPayload(&previous);

            return try publishCommittedLocked(inner, cancel);
        }

        /// Commit `func(current)` (or `func(ctx, current)`) and publish the committed value.
        pub fn update(
            self: Self,
            ctx: anytype,
            comptime func: anytype,
            cancel: ?*cancellation.Cancellation,
        ) PublishError!bool {
            const arity = comptime inspectUpdateArity(@TypeOf(func));
            const inner = layoutPtr(self.handle);
            inner.update_mutex.lockUncancelable(inner.io);
            defer inner.update_mutex.unlock(inner.io);

            inner.state_mutex.lockUncancelable(inner.io);
            const current = inner.value;
            inner.state_mutex.unlock(inner.io);

            const next = if (arity == 1) func(current) else func(ctx, current);

            inner.state_mutex.lockUncancelable(inner.io);
            inner.value = next;
            inner.state_mutex.unlock(inner.io);

            return try publishCommittedLocked(inner, cancel);
        }

        /// Commit the replacement value from `func`, publish it, and return the inferred `.result`.
        pub fn modify(
            self: Self,
            ctx: anytype,
            comptime func: anytype,
            cancel: ?*cancellation.Cancellation,
        ) PublishError!inspectModifyFn(T, @TypeOf(func)).result_type {
            const info = comptime inspectModifyFn(T, @TypeOf(func));
            const inner = layoutPtr(self.handle);
            inner.update_mutex.lockUncancelable(inner.io);
            defer inner.update_mutex.unlock(inner.io);

            inner.state_mutex.lockUncancelable(inner.io);
            const current = inner.value;
            inner.state_mutex.unlock(inner.io);

            const out = if (info.arity == 1) func(current) else func(ctx, current);

            inner.state_mutex.lockUncancelable(inner.io);
            inner.value = @field(out, info.replacement_field);
            inner.state_mutex.unlock(inner.io);

            _ = try publishCommittedLocked(inner, cancel);
            return out.result;
        }

        pub fn subscribe(self: Self) pubsub.PubSubError!Subscription {
            return layoutPtr(self.handle).bus.subscribe();
        }

        pub fn unsubscribe(self: Self, sub: Subscription) void {
            layoutPtr(self.handle).bus.unsubscribe(sub);
        }

        pub fn tryReceive(self: Self, sub: Subscription) pubsub.ReceiveError!?T {
            return layoutPtr(self.handle).bus.tryReceive(sub);
        }

        pub fn receive(
            self: Self,
            sub: Subscription,
            cancel: ?*cancellation.Cancellation,
        ) pubsub.ReceiveError!T {
            return layoutPtr(self.handle).bus.receive(sub, cancel);
        }

        pub fn close(self: Self) void {
            layoutPtr(self.handle).bus.close();
        }

        pub fn deinit(self: *Self, alloc: std.mem.Allocator) void {
            const inner = layoutPtr(self.handle);
            inner.bus.deinit(alloc);
            outcome.discardPayload(&inner.value);
            alloc.destroy(inner);
            self.handle = undefined;
        }
    };
}

test "AtomicRef basic atomic operations" {
    var r = AtomicRef(u64).init(10);
    try std.testing.expectEqual(@as(u64, 10), r.get());
    r.set(20);
    try std.testing.expectEqual(@as(u64, 20), r.swap(30));
    try std.testing.expectEqual(@as(?u64, null), r.compareAndSwap(30, 40));
    try std.testing.expectEqual(@as(?u64, 40), r.compareAndSwap(30, 50));
    try std.testing.expectEqual(@as(u64, 40), r.get());
}

test "Ref and SynchronizedRef modify infers result type and checks replacement field" {
    const dom = comptime io_types.IoDomainId.named("refs_test");
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var ref = Ref(u32, dom).init(io, 5);
    defer ref.deinit();
    try std.testing.expectEqual(dom, Ref(u32, dom).io_domain);

    const prev = ref.modify(@as(u32, 3), struct {
        fn call(delta: u32, cur: u32) struct { result: bool, replacement: u32 } {
            return .{ .result = cur == 5, .replacement = cur + delta };
        }
    }.call);
    try std.testing.expect(prev);
    try std.testing.expectEqual(@as(u32, 8), ref.get());

    var sref = SynchronizedRef(u32, dom).init(io, 10);
    defer sref.deinit();
    const old = sref.modify({}, struct {
        fn call(cur: u32) struct { result: u32, next: u32 } {
            return .{ .result = cur, .next = cur * 2 };
        }
    }.call);
    try std.testing.expectEqual(@as(u32, 10), old);
    try std.testing.expectEqual(@as(u32, 20), sref.get());
}

test "SubscriptionRef publishes committed updates to fixed subscriber ring" {
    const dom = comptime io_types.IoDomainId.named("subref_test");
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const SRef = SubscriptionRef(u64, dom);
    var sref = try SRef.prepare(std.testing.allocator, io, 1, 4, 2, .drop_oldest);
    defer sref.deinit(std.testing.allocator);

    const sub = try sref.subscribe();
    defer sref.unsubscribe(sub);

    _ = try sref.set(2, null);
    const seen = try sref.modify(@as(u64, 5), struct {
        fn call(delta: u64, cur: u64) struct { result: u64, replacement: u64 } {
            return .{ .result = cur, .replacement = cur + delta };
        }
    }.call, null);
    try std.testing.expectEqual(@as(u64, 2), seen);
    try std.testing.expectEqual(@as(u64, 7), sref.get());

    try std.testing.expectEqual(@as(?u64, 2), try sref.tryReceive(sub));
    try std.testing.expectEqual(@as(?u64, 7), try sref.tryReceive(sub));
}
