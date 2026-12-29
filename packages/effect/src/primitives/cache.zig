//! Domain-tagged, strictly budgeted `Cache` and `DependencyCache` backed by
//! fixed `SlotPool` slabs.
//!
//! Zero per-entry or per-dependency heap allocations occur after `prepare`.
//! Concurrent misses for the same key coalesce via `.shared_inflight`, and
//! loaders always run outside the internal mutex.

const std = @import("std");
const mem_types = @import("../memory/types.zig");
const mem_pool = @import("../memory/pool.zig");
const io_types = @import("../io/types.zig");
const outcome = @import("../core/outcome.zig");
const cancellation = @import("../core/cancellation.zig");

/// Observation describing how a `Cache.get` or `DependencyCache.get` call was satisfied.
pub const CacheObservation = enum(u8) {
    hit,
    shared_inflight,
    loaded,
};

/// Typed error set for cache configuration, lifecycle, saturation, and dependency bounds.
pub const CacheError = error{
    InvalidCapacity,
    Shutdown,
    Busy,
    Interrupted,
    TooManyDependencies,
};

/// Combined error set for cache reads and loads.
pub const GetError = CacheError || outcome.CloneError;

/// Configuration for `Cache` and `DependencyCache`.
pub fn CacheConfig(comptime K: type, comptime E: type) type {
    return struct {
        capacity: usize,
        ttl_ns: ?u64 = null,
        key_eql: *const fn (K, K) bool,
        key_retain: ?*const fn (K) mem_types.MemoryError!K = null,
        key_release: ?*const fn (*K) void = null,
        cache_failure: ?*const fn (E) bool = null,
        clock_ctx: ?*anyopaque = null,
        now_ns_fn: ?*const fn (?*anyopaque) u64 = null,
    };
}

fn readNowNs(io: std.Io, clock_ctx: ?*anyopaque, now_ns_fn: ?*const fn (?*anyopaque) u64) u64 {
    if (now_ns_fn) |f| return f(clock_ctx);
    const raw = std.Io.Clock.awake.now(io);
    const ts = switch (@typeInfo(@TypeOf(raw))) {
        .error_union => raw catch return 0,
        else => raw,
    };
    return if (ts.nanoseconds <= 0) 0 else @intCast(ts.nanoseconds);
}

const EntryState = enum(u8) {
    empty,
    loading,
    ready_value,
    ready_error,
    invalidated,
};

/// Domain-tagged bounded cache backed strictly by a fixed `SlotPool` slab.
pub fn Cache(
    comptime K: type,
    comptime V: type,
    comptime E: type,
    comptime domain: io_types.IoDomainId,
) type {
    const Config = CacheConfig(K, E);

    const Entry = struct {
        key: K,
        state: EntryState,
        detached: bool,
        value: V,
        err_val: E,
        expires_at_ns: ?u64,
        last_access_seq: u64,
        waiters: usize,
    };

    const EntryPool = mem_pool.SlotPool(Entry);

    return struct {
        const Self = @This();

        pub const io_domain: io_types.IoDomainId = domain;

        pub const GetResult = struct {
            observation: CacheObservation,
            result: outcome.Result(V, E),

            pub fn deinit(self: *GetResult) void {
                self.result.deinit();
            }
        };

        const Inner = opaque {};

        const InnerLayout = struct {
            io: std.Io,
            mutex: std.Io.Mutex,
            cond: std.Io.Condition,
            config: Config,
            closed: bool,
            access_seq: u64,
            slots: EntryPool,
            active: []?EntryPool.Lease,

            fn nowNs(self: *const InnerLayout) u64 {
                return readNowNs(self.io, self.config.clock_ctx, self.config.now_ns_fn);
            }

            fn isExpired(entry: *const Entry, now_ns: u64) bool {
                const exp = entry.expires_at_ns orelse return false;
                return now_ns >= exp;
            }

            fn releaseEntryPayloadLocked(self: *InnerLayout, entry: *Entry) void {
                switch (entry.state) {
                    .ready_value => outcome.discardPayload(&entry.value),
                    .ready_error => outcome.discardPayload(&entry.err_val),
                    else => {},
                }
                if (self.config.key_release) |rel| {
                    rel(&entry.key);
                } else {
                    outcome.discardPayload(&entry.key);
                }
                entry.state = .empty;
                entry.detached = true;
            }

            fn releaseSlotLocked(self: *InnerLayout, idx: usize) void {
                var lease = self.active[idx] orelse return;
                const entry = lease.valuePtr();
                std.debug.assert(entry.waiters == 0 and entry.state != .loading);
                self.releaseEntryPayloadLocked(entry);
                self.active[idx] = null;
                lease.release();
            }

            fn findMatchingLocked(self: *InnerLayout, key: K, now_ns: u64) ?usize {
                for (self.active, 0..) |maybe_lease, idx| {
                    const lease = maybe_lease orelse continue;
                    const entry = lease.valuePtr();
                    if (entry.detached) continue;
                    if (!self.config.key_eql(entry.key, key)) continue;

                    if (entry.state == .ready_value or entry.state == .ready_error) {
                        if (isExpired(entry, now_ns)) {
                            entry.detached = true;
                            entry.state = .invalidated;
                            if (entry.waiters == 0) {
                                self.releaseSlotLocked(idx);
                            }
                            continue;
                        }
                    }
                    return idx;
                }
                return null;
            }

            fn evictOneLocked(self: *InnerLayout, now_ns: u64) bool {
                // First prefer expired non-loading entries with zero waiters.
                var victim: ?usize = null;
                var oldest_seq: u64 = std.math.maxInt(u64);

                for (self.active, 0..) |maybe_lease, idx| {
                    const lease = maybe_lease orelse continue;
                    const entry = lease.valuePtr();
                    if (entry.state == .loading or entry.waiters > 0) continue;
                    if (entry.detached or isExpired(entry, now_ns)) {
                        self.releaseSlotLocked(idx);
                        return true;
                    }
                    if (entry.last_access_seq < oldest_seq) {
                        oldest_seq = entry.last_access_seq;
                        victim = idx;
                    }
                }
                if (victim) |idx| {
                    self.releaseSlotLocked(idx);
                    return true;
                }
                return false;
            }

            fn checkoutSlotLocked(self: *InnerLayout, now_ns: u64) CacheError!EntryPool.Lease {
                if (self.slots.tryCheckout()) |lease| {
                    return lease;
                } else |_| {
                    if (!self.evictOneLocked(now_ns)) return error.Busy;
                    return self.slots.tryCheckout() catch return error.Busy;
                }
            }
        };

        handle: *Inner,

        fn layoutPtr(handle: *Inner) *InnerLayout {
            return @ptrCast(@alignCast(handle));
        }

        fn onCancel(ptr: *anyopaque) void {
            const inner: *InnerLayout = @ptrCast(@alignCast(ptr));
            inner.mutex.lockUncancelable(inner.io);
            inner.cond.broadcast(inner.io);
            inner.mutex.unlock(inner.io);
        }

        /// Exact `SlotPool(Entry)` slab specification for `capacity` cached entries.
        pub fn storageSpec(comptime capacity: usize) mem_types.AllocationSpec {
            return EntryPool.storageSpec(capacity);
        }

        /// Complete allocation specifications covering `InnerLayout`, `EntryPool`,
        /// and the active lease pointer table for `capacity` cached entries.
        pub fn totalStorageSpec(comptime capacity: usize) [3]mem_types.AllocationSpec {
            return .{
                mem_types.AllocationSpec.of(InnerLayout, 1),
                EntryPool.storageSpec(capacity),
                mem_types.AllocationSpec.slice(?EntryPool.Lease, capacity, 1),
            };
        }

        /// Prepare a fixed-capacity cache backed by a `SlotPool(Entry)` slab.
        pub fn prepare(
            alloc: std.mem.Allocator,
            io: std.Io,
            config: Config,
        ) (mem_types.MemoryError || CacheError)!Self {
            if (config.capacity == 0) return error.InvalidCapacity;

            const inner = alloc.create(InnerLayout) catch return error.CollectionReservationFailed;
            errdefer alloc.destroy(inner);

            var slots = try EntryPool.prepareZeroed(alloc, config.capacity);
            errdefer slots.deinit(alloc, null);

            const active = alloc.alloc(?EntryPool.Lease, config.capacity) catch return error.CollectionReservationFailed;
            @memset(active, null);

            inner.* = .{
                .io = io,
                .mutex = .init,
                .cond = .init,
                .config = config,
                .closed = false,
                .access_seq = 0,
                .slots = slots,
                .active = active,
            };

            return .{ .handle = @ptrCast(inner) };
        }

        /// Non-blocking cache lookup. Returns `null` on miss or in-flight load.
        pub fn tryGet(self: Self, key: K) GetError!?GetResult {
            const inner = layoutPtr(self.handle);
            inner.mutex.lockUncancelable(inner.io);
            defer inner.mutex.unlock(inner.io);

            if (inner.closed) return error.Shutdown;
            const now_ns = inner.nowNs();
            const idx = inner.findMatchingLocked(key, now_ns) orelse return null;
            const entry = inner.active[idx].?.valuePtr();
            switch (entry.state) {
                .ready_value => {
                    inner.access_seq +%= 1;
                    entry.last_access_seq = inner.access_seq;
                    const cloned = try outcome.clonePayload(entry.value);
                    return .{ .observation = .hit, .result = .{ .ok = cloned } };
                },
                .ready_error => {
                    inner.access_seq +%= 1;
                    entry.last_access_seq = inner.access_seq;
                    const cloned = try outcome.clonePayload(entry.err_val);
                    return .{ .observation = .hit, .result = .{ .err = cloned } };
                },
                else => return null,
            }
        }

        /// Look up `key` or coalesce with an in-flight load, invoking `loader_fn`
        /// outside the internal mutex on miss.
        pub fn get(
            self: Self,
            key: K,
            loader_ctx: anytype,
            comptime loader_fn: fn (@TypeOf(loader_ctx), K) outcome.Result(V, E),
            cancel: ?*cancellation.Cancellation,
        ) GetError!GetResult {
            const inner = layoutPtr(self.handle);

            while (true) {
                inner.mutex.lockUncancelable(inner.io);
                if (inner.closed) {
                    inner.mutex.unlock(inner.io);
                    return error.Shutdown;
                }
                const now_ns = inner.nowNs();

                if (inner.findMatchingLocked(key, now_ns)) |idx| {
                    const entry = inner.active[idx].?.valuePtr();
                    switch (entry.state) {
                        .ready_value => {
                            inner.access_seq +%= 1;
                            entry.last_access_seq = inner.access_seq;
                            const cloned = outcome.clonePayload(entry.value) catch |err| {
                                inner.mutex.unlock(inner.io);
                                return err;
                            };
                            inner.mutex.unlock(inner.io);
                            return .{ .observation = .hit, .result = .{ .ok = cloned } };
                        },
                        .ready_error => {
                            inner.access_seq +%= 1;
                            entry.last_access_seq = inner.access_seq;
                            const cloned = outcome.clonePayload(entry.err_val) catch |err| {
                                inner.mutex.unlock(inner.io);
                                return err;
                            };
                            inner.mutex.unlock(inner.io);
                            return .{ .observation = .hit, .result = .{ .err = cloned } };
                        },
                        .loading => {
                            entry.waiters += 1;
                            inner.mutex.unlock(inner.io);

                            var reg: cancellation.Cancellation.Registration = undefined;
                            if (cancel) |tok| {
                                tok.register(&reg, @ptrCast(inner), onCancel);
                            }
                            defer if (cancel != null) reg.unregister();

                            inner.mutex.lockUncancelable(inner.io);
                            while (true) {
                                const e_ptr = inner.active[idx].?.valuePtr();
                                if (e_ptr.state != .loading) {
                                    const state = e_ptr.state;
                                    var res: ?outcome.Result(V, E) = null;
                                    var clone_err: ?outcome.CloneError = null;
                                    if (state == .ready_value) {
                                        if (outcome.clonePayload(e_ptr.value)) |v| {
                                            res = .{ .ok = v };
                                        } else |err| {
                                            clone_err = err;
                                        }
                                    } else if (state == .ready_error) {
                                        if (outcome.clonePayload(e_ptr.err_val)) |ev| {
                                            res = .{ .err = ev };
                                        } else |err| {
                                            clone_err = err;
                                        }
                                    }
                                    e_ptr.waiters -= 1;
                                    if (e_ptr.waiters == 0 and e_ptr.detached) {
                                        inner.releaseSlotLocked(idx);
                                    }
                                    const is_closed = inner.closed;
                                    inner.mutex.unlock(inner.io);

                                    if (clone_err) |err| return err;
                                    if (res) |r| {
                                        return .{ .observation = .shared_inflight, .result = r };
                                    }
                                    if (is_closed) return error.Shutdown;
                                    break; // Invalidated while loading; retry loop.
                                }
                                if (inner.closed) {
                                    e_ptr.waiters -= 1;
                                    if (e_ptr.waiters == 0 and e_ptr.detached) {
                                        inner.releaseSlotLocked(idx);
                                    }
                                    inner.mutex.unlock(inner.io);
                                    return error.Shutdown;
                                }
                                if (cancel) |tok| {
                                    if (tok.isRequested()) {
                                        e_ptr.waiters -= 1;
                                        if (e_ptr.waiters == 0 and e_ptr.detached) {
                                            inner.releaseSlotLocked(idx);
                                        }
                                        inner.mutex.unlock(inner.io);
                                        return error.Interrupted;
                                    }
                                }
                                inner.cond.waitUncancelable(inner.io, &inner.mutex);
                            }
                            continue;
                        },
                        else => {},
                    }
                }

                // Miss: reserve a fixed slot from SlotPool(Entry).
                if (cancel) |tok| {
                    if (tok.isRequested()) {
                        inner.mutex.unlock(inner.io);
                        return error.Interrupted;
                    }
                }

                var lease = inner.checkoutSlotLocked(now_ns) catch |err| {
                    inner.mutex.unlock(inner.io);
                    return err;
                };
                const retained_key = if (inner.config.key_retain) |ret|
                    ret(key) catch |err| {
                        lease.release();
                        inner.mutex.unlock(inner.io);
                        return err;
                    }
                else
                    key;

                const idx = lease.index;
                inner.access_seq +%= 1;
                lease.valuePtr().* = .{
                    .key = retained_key,
                    .state = .loading,
                    .detached = false,
                    .value = undefined,
                    .err_val = undefined,
                    .expires_at_ns = null,
                    .last_access_seq = inner.access_seq,
                    .waiters = 0,
                };
                inner.active[idx] = lease;
                inner.mutex.unlock(inner.io);

                // Execute loader outside the mutex.
                var loaded = loader_fn(loader_ctx, key);

                inner.mutex.lockUncancelable(inner.io);
                const finish_ns = inner.nowNs();
                const entry = inner.active[idx].?.valuePtr();
                const expires_at: ?u64 = if (inner.config.ttl_ns) |ttl|
                    finish_ns +| ttl
                else
                    null;

                if (inner.closed or entry.detached) {
                    entry.state = .invalidated;
                    entry.detached = true;
                    inner.cond.broadcast(inner.io);
                    if (entry.waiters == 0) {
                        inner.releaseSlotLocked(idx);
                    }
                    const is_closed = inner.closed;
                    inner.mutex.unlock(inner.io);
                    if (is_closed) {
                        loaded.deinit();
                        return error.Shutdown;
                    }
                    return .{ .observation = .loaded, .result = loaded };
                }

                switch (loaded) {
                    .ok => |val| {
                        const caller_copy = outcome.clonePayload(val) catch |err| {
                            var drop = val;
                            outcome.discardPayload(&drop);
                            entry.state = .invalidated;
                            entry.detached = true;
                            inner.cond.broadcast(inner.io);
                            if (entry.waiters == 0) inner.releaseSlotLocked(idx);
                            inner.mutex.unlock(inner.io);
                            return err;
                        };
                        entry.value = val;
                        entry.state = .ready_value;
                        entry.expires_at_ns = expires_at;
                        inner.cond.broadcast(inner.io);
                        inner.mutex.unlock(inner.io);
                        return .{ .observation = .loaded, .result = .{ .ok = caller_copy } };
                    },
                    .err => |err_val| {
                        const should_cache = if (inner.config.cache_failure) |pred| pred(err_val) else false;
                        if (should_cache) {
                            const caller_copy = outcome.clonePayload(err_val) catch |err| {
                                var drop = err_val;
                                outcome.discardPayload(&drop);
                                entry.state = .invalidated;
                                entry.detached = true;
                                inner.cond.broadcast(inner.io);
                                if (entry.waiters == 0) inner.releaseSlotLocked(idx);
                                inner.mutex.unlock(inner.io);
                                return err;
                            };
                            entry.err_val = err_val;
                            entry.state = .ready_error;
                            entry.expires_at_ns = expires_at;
                            inner.cond.broadcast(inner.io);
                            inner.mutex.unlock(inner.io);
                            return .{ .observation = .loaded, .result = .{ .err = caller_copy } };
                        } else {
                            entry.state = .invalidated;
                            entry.detached = true;
                            inner.cond.broadcast(inner.io);
                            if (entry.waiters == 0) inner.releaseSlotLocked(idx);
                            inner.mutex.unlock(inner.io);
                            return .{ .observation = .loaded, .result = .{ .err = err_val } };
                        }
                    },
                }
            }
        }

        /// Invalidate any entry matching `key`.
        pub fn invalidate(self: Self, key: K) void {
            const inner = layoutPtr(self.handle);
            inner.mutex.lockUncancelable(inner.io);
            defer inner.mutex.unlock(inner.io);

            for (inner.active, 0..) |maybe_lease, idx| {
                const lease = maybe_lease orelse continue;
                const entry = lease.valuePtr();
                if (entry.detached) continue;
                if (!inner.config.key_eql(entry.key, key)) continue;

                entry.detached = true;
                if (entry.state != .loading) {
                    if (entry.waiters == 0) {
                        inner.releaseSlotLocked(idx);
                    } else {
                        entry.state = .invalidated;
                    }
                }
                inner.cond.broadcast(inner.io);
            }
        }

        /// Invalidate all currently cached entries.
        pub fn invalidateAll(self: Self) void {
            const inner = layoutPtr(self.handle);
            inner.mutex.lockUncancelable(inner.io);
            defer inner.mutex.unlock(inner.io);

            for (inner.active, 0..) |maybe_lease, idx| {
                const lease = maybe_lease orelse continue;
                const entry = lease.valuePtr();
                entry.detached = true;
                if (entry.state != .loading) {
                    if (entry.waiters == 0) {
                        inner.releaseSlotLocked(idx);
                    } else {
                        entry.state = .invalidated;
                    }
                }
            }
            inner.cond.broadcast(inner.io);
        }

        /// Close the cache and wake any waiters with `error.Shutdown`.
        pub fn shutdown(self: Self) void {
            const inner = layoutPtr(self.handle);
            inner.mutex.lockUncancelable(inner.io);
            defer inner.mutex.unlock(inner.io);
            inner.closed = true;
            inner.cond.broadcast(inner.io);
        }

        /// Release all cached entries and free fixed slabs. All in-flight loads and
        /// waiters must have exited before `deinit`.
        pub fn deinit(self: *Self, alloc: std.mem.Allocator) void {
            const inner = layoutPtr(self.handle);
            self.shutdown();

            for (inner.active, 0..) |maybe_lease, idx| {
                if (maybe_lease != null) {
                    inner.releaseSlotLocked(idx);
                }
            }
            inner.slots.deinit(alloc, null);
            alloc.free(inner.active);
            alloc.destroy(inner);
            self.handle = undefined;
        }
    };
}

/// Domain-tagged cache with fixed `capacity` and fixed `max_deps_per_entry`
/// dependency slabs, supporting O(capacity * max_deps_per_entry) invalidation
/// by dependency key with zero per-entry heap allocations.
pub fn DependencyCache(
    comptime K: type,
    comptime V: type,
    comptime Dep: type,
    comptime E: type,
    comptime domain: io_types.IoDomainId,
) type {
    const Config = CacheConfig(K, E);

    const DepEntry = struct {
        key: K,
        state: EntryState,
        detached: bool,
        value: V,
        err_val: E,
        expires_at_ns: ?u64,
        last_access_seq: u64,
        waiters: usize,
        dep_count: usize,
    };

    const EntryPool = mem_pool.SlotPool(DepEntry);

    return struct {
        const Self = @This();

        pub const io_domain: io_types.IoDomainId = domain;

        pub const LoadedValue = struct {
            value: V,
            deps: []const Dep,
        };

        pub const GetResult = struct {
            observation: CacheObservation,
            result: outcome.Result(V, E),

            pub fn deinit(self: *GetResult) void {
                self.result.deinit();
            }
        };

        const Inner = opaque {};

        const InnerLayout = struct {
            io: std.Io,
            mutex: std.Io.Mutex,
            cond: std.Io.Condition,
            config: Config,
            max_deps_per_entry: usize,
            dep_eql: *const fn (Dep, Dep) bool,
            closed: bool,
            access_seq: u64,
            slots: EntryPool,
            active: []?EntryPool.Lease,
            deps_slab: []Dep,

            fn nowNs(self: *const InnerLayout) u64 {
                return readNowNs(self.io, self.config.clock_ctx, self.config.now_ns_fn);
            }

            fn depsForSlot(self: *InnerLayout, idx: usize) []Dep {
                if (self.max_deps_per_entry == 0) return &.{};
                const start = idx * self.max_deps_per_entry;
                return self.deps_slab[start .. start + self.max_deps_per_entry];
            }

            fn isExpired(entry: *const DepEntry, now_ns: u64) bool {
                const exp = entry.expires_at_ns orelse return false;
                return now_ns >= exp;
            }

            fn releaseSlotLocked(self: *InnerLayout, idx: usize) void {
                var lease = self.active[idx] orelse return;
                const entry = lease.valuePtr();
                std.debug.assert(entry.waiters == 0 and entry.state != .loading);
                switch (entry.state) {
                    .ready_value => outcome.discardPayload(&entry.value),
                    .ready_error => outcome.discardPayload(&entry.err_val),
                    else => {},
                }
                if (self.config.key_release) |rel| {
                    rel(&entry.key);
                } else {
                    outcome.discardPayload(&entry.key);
                }
                const dep_slice = self.depsForSlot(idx)[0..entry.dep_count];
                for (dep_slice) |*d| {
                    outcome.discardPayload(d);
                }
                entry.dep_count = 0;
                entry.state = .empty;
                entry.detached = true;
                self.active[idx] = null;
                lease.release();
            }

            fn findMatchingLocked(self: *InnerLayout, key: K, now_ns: u64) ?usize {
                for (self.active, 0..) |maybe_lease, idx| {
                    const lease = maybe_lease orelse continue;
                    const entry = lease.valuePtr();
                    if (entry.detached) continue;
                    if (!self.config.key_eql(entry.key, key)) continue;
                    if (entry.state == .ready_value or entry.state == .ready_error) {
                        if (isExpired(entry, now_ns)) {
                            entry.detached = true;
                            entry.state = .invalidated;
                            if (entry.waiters == 0) self.releaseSlotLocked(idx);
                            continue;
                        }
                    }
                    return idx;
                }
                return null;
            }

            fn evictOneLocked(self: *InnerLayout, now_ns: u64) bool {
                var victim: ?usize = null;
                var oldest_seq: u64 = std.math.maxInt(u64);
                for (self.active, 0..) |maybe_lease, idx| {
                    const lease = maybe_lease orelse continue;
                    const entry = lease.valuePtr();
                    if (entry.state == .loading or entry.waiters > 0) continue;
                    if (entry.detached or isExpired(entry, now_ns)) {
                        self.releaseSlotLocked(idx);
                        return true;
                    }
                    if (entry.last_access_seq < oldest_seq) {
                        oldest_seq = entry.last_access_seq;
                        victim = idx;
                    }
                }
                if (victim) |idx| {
                    self.releaseSlotLocked(idx);
                    return true;
                }
                return false;
            }

            fn checkoutSlotLocked(self: *InnerLayout, now_ns: u64) CacheError!EntryPool.Lease {
                if (self.slots.tryCheckout()) |lease| {
                    return lease;
                } else |_| {
                    if (!self.evictOneLocked(now_ns)) return error.Busy;
                    return self.slots.tryCheckout() catch return error.Busy;
                }
            }
        };

        handle: *Inner,

        fn layoutPtr(handle: *Inner) *InnerLayout {
            return @ptrCast(@alignCast(handle));
        }

        fn onCancel(ptr: *anyopaque) void {
            const inner: *InnerLayout = @ptrCast(@alignCast(ptr));
            inner.mutex.lockUncancelable(inner.io);
            inner.cond.broadcast(inner.io);
            inner.mutex.unlock(inner.io);
        }

        /// Exact slab specs for `SlotPool(DepEntry)` and the fixed `Dep` array.
        pub fn storageSpecs(
            comptime capacity: usize,
            comptime max_deps_per_entry: usize,
        ) [2]mem_types.AllocationSpec {
            return .{
                EntryPool.storageSpec(capacity),
                mem_types.AllocationSpec.slice(Dep, capacity * max_deps_per_entry, 1),
            };
        }

        /// Prepare a dependency-tracking cache with fixed `capacity` and fixed
        /// `max_deps_per_entry` dependency storage per slot.
        pub fn prepare(
            alloc: std.mem.Allocator,
            io: std.Io,
            config: Config,
            max_deps_per_entry: usize,
            dep_eql: *const fn (Dep, Dep) bool,
        ) (mem_types.MemoryError || CacheError)!Self {
            if (config.capacity == 0) return error.InvalidCapacity;
            const total_deps = std.math.mul(usize, config.capacity, max_deps_per_entry) catch
                return error.ArithmeticOverflow;

            const inner = alloc.create(InnerLayout) catch return error.CollectionReservationFailed;
            errdefer alloc.destroy(inner);

            var slots = try EntryPool.prepareZeroed(alloc, config.capacity);
            errdefer slots.deinit(alloc, null);

            const active = alloc.alloc(?EntryPool.Lease, config.capacity) catch return error.CollectionReservationFailed;
            errdefer alloc.free(active);
            @memset(active, null);

            const deps_slab: []Dep = if (total_deps > 0)
                alloc.alloc(Dep, total_deps) catch return error.CollectionReservationFailed
            else
                &.{};

            inner.* = .{
                .io = io,
                .mutex = .init,
                .cond = .init,
                .config = config,
                .max_deps_per_entry = max_deps_per_entry,
                .dep_eql = dep_eql,
                .closed = false,
                .access_seq = 0,
                .slots = slots,
                .active = active,
                .deps_slab = deps_slab,
            };

            return .{ .handle = @ptrCast(inner) };
        }

        /// Non-blocking lookup.
        pub fn tryGet(self: Self, key: K) GetError!?GetResult {
            const inner = layoutPtr(self.handle);
            inner.mutex.lockUncancelable(inner.io);
            defer inner.mutex.unlock(inner.io);

            if (inner.closed) return error.Shutdown;
            const idx = inner.findMatchingLocked(key, inner.nowNs()) orelse return null;
            const entry = inner.active[idx].?.valuePtr();
            switch (entry.state) {
                .ready_value => {
                    inner.access_seq +%= 1;
                    entry.last_access_seq = inner.access_seq;
                    return .{ .observation = .hit, .result = .{ .ok = try outcome.clonePayload(entry.value) } };
                },
                .ready_error => {
                    inner.access_seq +%= 1;
                    entry.last_access_seq = inner.access_seq;
                    return .{ .observation = .hit, .result = .{ .err = try outcome.clonePayload(entry.err_val) } };
                },
                else => return null,
            }
        }

        /// Look up `key` or load via `loader_fn`, recording up to `max_deps_per_entry`
        /// dependencies into the fixed dependency slab.
        pub fn get(
            self: Self,
            key: K,
            loader_ctx: anytype,
            comptime loader_fn: fn (@TypeOf(loader_ctx), K) outcome.Result(LoadedValue, E),
            cancel: ?*cancellation.Cancellation,
        ) GetError!GetResult {
            const inner = layoutPtr(self.handle);

            while (true) {
                inner.mutex.lockUncancelable(inner.io);
                if (inner.closed) {
                    inner.mutex.unlock(inner.io);
                    return error.Shutdown;
                }
                const now_ns = inner.nowNs();

                if (inner.findMatchingLocked(key, now_ns)) |idx| {
                    const entry = inner.active[idx].?.valuePtr();
                    switch (entry.state) {
                        .ready_value => {
                            inner.access_seq +%= 1;
                            entry.last_access_seq = inner.access_seq;
                            const cloned = outcome.clonePayload(entry.value) catch |err| {
                                inner.mutex.unlock(inner.io);
                                return err;
                            };
                            inner.mutex.unlock(inner.io);
                            return .{ .observation = .hit, .result = .{ .ok = cloned } };
                        },
                        .ready_error => {
                            inner.access_seq +%= 1;
                            entry.last_access_seq = inner.access_seq;
                            const cloned = outcome.clonePayload(entry.err_val) catch |err| {
                                inner.mutex.unlock(inner.io);
                                return err;
                            };
                            inner.mutex.unlock(inner.io);
                            return .{ .observation = .hit, .result = .{ .err = cloned } };
                        },
                        .loading => {
                            entry.waiters += 1;
                            inner.mutex.unlock(inner.io);

                            var reg: cancellation.Cancellation.Registration = undefined;
                            if (cancel) |tok| {
                                tok.register(&reg, @ptrCast(inner), onCancel);
                            }
                            defer if (cancel != null) reg.unregister();

                            inner.mutex.lockUncancelable(inner.io);
                            while (true) {
                                const e_ptr = inner.active[idx].?.valuePtr();
                                if (e_ptr.state != .loading) {
                                    var res: ?outcome.Result(V, E) = null;
                                    var clone_err: ?outcome.CloneError = null;
                                    if (e_ptr.state == .ready_value) {
                                        if (outcome.clonePayload(e_ptr.value)) |v| {
                                            res = .{ .ok = v };
                                        } else |err| clone_err = err;
                                    } else if (e_ptr.state == .ready_error) {
                                        if (outcome.clonePayload(e_ptr.err_val)) |ev| {
                                            res = .{ .err = ev };
                                        } else |err| clone_err = err;
                                    }
                                    e_ptr.waiters -= 1;
                                    if (e_ptr.waiters == 0 and e_ptr.detached) {
                                        inner.releaseSlotLocked(idx);
                                    }
                                    const is_closed = inner.closed;
                                    inner.mutex.unlock(inner.io);
                                    if (clone_err) |err| return err;
                                    if (res) |r| return .{ .observation = .shared_inflight, .result = r };
                                    if (is_closed) return error.Shutdown;
                                    break;
                                }
                                if (inner.closed) {
                                    e_ptr.waiters -= 1;
                                    if (e_ptr.waiters == 0 and e_ptr.detached) inner.releaseSlotLocked(idx);
                                    inner.mutex.unlock(inner.io);
                                    return error.Shutdown;
                                }
                                if (cancel) |tok| {
                                    if (tok.isRequested()) {
                                        e_ptr.waiters -= 1;
                                        if (e_ptr.waiters == 0 and e_ptr.detached) inner.releaseSlotLocked(idx);
                                        inner.mutex.unlock(inner.io);
                                        return error.Interrupted;
                                    }
                                }
                                inner.cond.waitUncancelable(inner.io, &inner.mutex);
                            }
                            continue;
                        },
                        else => {},
                    }
                }

                if (cancel) |tok| {
                    if (tok.isRequested()) {
                        inner.mutex.unlock(inner.io);
                        return error.Interrupted;
                    }
                }

                var lease = inner.checkoutSlotLocked(now_ns) catch |err| {
                    inner.mutex.unlock(inner.io);
                    return err;
                };
                const retained_key = if (inner.config.key_retain) |ret|
                    ret(key) catch |err| {
                        lease.release();
                        inner.mutex.unlock(inner.io);
                        return err;
                    }
                else
                    key;

                const idx = lease.index;
                inner.access_seq +%= 1;
                lease.valuePtr().* = .{
                    .key = retained_key,
                    .state = .loading,
                    .detached = false,
                    .value = undefined,
                    .err_val = undefined,
                    .expires_at_ns = null,
                    .last_access_seq = inner.access_seq,
                    .waiters = 0,
                    .dep_count = 0,
                };
                inner.active[idx] = lease;
                inner.mutex.unlock(inner.io);

                const loaded = loader_fn(loader_ctx, key);

                inner.mutex.lockUncancelable(inner.io);
                const finish_ns = inner.nowNs();
                const entry = inner.active[idx].?.valuePtr();
                const expires_at: ?u64 = if (inner.config.ttl_ns) |ttl|
                    finish_ns +| ttl
                else
                    null;

                if (inner.closed or entry.detached) {
                    entry.state = .invalidated;
                    entry.detached = true;
                    inner.cond.broadcast(inner.io);
                    if (entry.waiters == 0) inner.releaseSlotLocked(idx);
                    const is_closed = inner.closed;
                    inner.mutex.unlock(inner.io);
                    switch (loaded) {
                        .ok => |lv| {
                            var drop = lv.value;
                            if (is_closed) {
                                outcome.discardPayload(&drop);
                                return error.Shutdown;
                            }
                            return .{ .observation = .loaded, .result = .{ .ok = drop } };
                        },
                        .err => |ev| {
                            var drop = ev;
                            if (is_closed) {
                                outcome.discardPayload(&drop);
                                return error.Shutdown;
                            }
                            return .{ .observation = .loaded, .result = .{ .err = drop } };
                        },
                    }
                }

                switch (loaded) {
                    .ok => |lv| {
                        if (lv.deps.len > inner.max_deps_per_entry) {
                            var drop = lv.value;
                            outcome.discardPayload(&drop);
                            entry.state = .invalidated;
                            entry.detached = true;
                            inner.cond.broadcast(inner.io);
                            if (entry.waiters == 0) inner.releaseSlotLocked(idx);
                            inner.mutex.unlock(inner.io);
                            return error.TooManyDependencies;
                        }
                        const dep_dst = inner.depsForSlot(idx);
                        var copied: usize = 0;
                        var dep_clone_err: ?outcome.CloneError = null;
                        for (lv.deps, 0..) |d, di| {
                            dep_dst[di] = outcome.clonePayload(d) catch |err| {
                                dep_clone_err = err;
                                break;
                            };
                            copied = di + 1;
                        }
                        if (dep_clone_err) |err| {
                            var j: usize = 0;
                            while (j < copied) : (j += 1) {
                                outcome.discardPayload(&dep_dst[j]);
                            }
                            var drop = lv.value;
                            outcome.discardPayload(&drop);
                            entry.state = .invalidated;
                            entry.detached = true;
                            inner.cond.broadcast(inner.io);
                            if (entry.waiters == 0) inner.releaseSlotLocked(idx);
                            inner.mutex.unlock(inner.io);
                            return err;
                        }
                        const caller_copy = outcome.clonePayload(lv.value) catch |err| {
                            var j: usize = 0;
                            while (j < copied) : (j += 1) {
                                outcome.discardPayload(&dep_dst[j]);
                            }
                            var drop = lv.value;
                            outcome.discardPayload(&drop);
                            entry.state = .invalidated;
                            entry.detached = true;
                            inner.cond.broadcast(inner.io);
                            if (entry.waiters == 0) inner.releaseSlotLocked(idx);
                            inner.mutex.unlock(inner.io);
                            return err;
                        };
                        entry.dep_count = copied;
                        entry.value = lv.value;
                        entry.state = .ready_value;
                        entry.expires_at_ns = expires_at;
                        inner.cond.broadcast(inner.io);
                        inner.mutex.unlock(inner.io);
                        return .{ .observation = .loaded, .result = .{ .ok = caller_copy } };
                    },
                    .err => |err_val| {
                        const should_cache = if (inner.config.cache_failure) |pred| pred(err_val) else false;
                        if (should_cache) {
                            const caller_copy = outcome.clonePayload(err_val) catch |err| {
                                var drop = err_val;
                                outcome.discardPayload(&drop);
                                entry.state = .invalidated;
                                entry.detached = true;
                                inner.cond.broadcast(inner.io);
                                if (entry.waiters == 0) inner.releaseSlotLocked(idx);
                                inner.mutex.unlock(inner.io);
                                return err;
                            };
                            entry.err_val = err_val;
                            entry.state = .ready_error;
                            entry.expires_at_ns = expires_at;
                            inner.cond.broadcast(inner.io);
                            inner.mutex.unlock(inner.io);
                            return .{ .observation = .loaded, .result = .{ .err = caller_copy } };
                        } else {
                            entry.state = .invalidated;
                            entry.detached = true;
                            inner.cond.broadcast(inner.io);
                            if (entry.waiters == 0) inner.releaseSlotLocked(idx);
                            inner.mutex.unlock(inner.io);
                            return .{ .observation = .loaded, .result = .{ .err = err_val } };
                        }
                    },
                }
            }
        }

        /// Invalidate any entry matching `key`.
        pub fn invalidate(self: Self, key: K) void {
            const inner = layoutPtr(self.handle);
            inner.mutex.lockUncancelable(inner.io);
            defer inner.mutex.unlock(inner.io);

            for (inner.active, 0..) |maybe_lease, idx| {
                const lease = maybe_lease orelse continue;
                const entry = lease.valuePtr();
                if (entry.detached) continue;
                if (!inner.config.key_eql(entry.key, key)) continue;
                entry.detached = true;
                if (entry.state != .loading) {
                    if (entry.waiters == 0) {
                        inner.releaseSlotLocked(idx);
                    } else {
                        entry.state = .invalidated;
                    }
                }
                inner.cond.broadcast(inner.io);
            }
        }

        /// Invalidate every cached entry that recorded `dep` as a dependency.
        pub fn invalidateDependency(self: Self, dep: Dep) void {
            const inner = layoutPtr(self.handle);
            inner.mutex.lockUncancelable(inner.io);
            defer inner.mutex.unlock(inner.io);

            for (inner.active, 0..) |maybe_lease, idx| {
                const lease = maybe_lease orelse continue;
                const entry = lease.valuePtr();
                if (entry.detached or entry.dep_count == 0) continue;

                const deps = inner.depsForSlot(idx)[0..entry.dep_count];
                var matched = false;
                for (deps) |stored_dep| {
                    if (inner.dep_eql(stored_dep, dep)) {
                        matched = true;
                        break;
                    }
                }
                if (!matched) continue;

                entry.detached = true;
                if (entry.state != .loading) {
                    if (entry.waiters == 0) {
                        inner.releaseSlotLocked(idx);
                    } else {
                        entry.state = .invalidated;
                    }
                }
                inner.cond.broadcast(inner.io);
            }
        }

        /// Close the cache and wake any waiters with `error.Shutdown`.
        pub fn shutdown(self: Self) void {
            const inner = layoutPtr(self.handle);
            inner.mutex.lockUncancelable(inner.io);
            defer inner.mutex.unlock(inner.io);
            inner.closed = true;
            inner.cond.broadcast(inner.io);
        }

        /// Release all cached entries and free fixed slabs.
        pub fn deinit(self: *Self, alloc: std.mem.Allocator) void {
            const inner = layoutPtr(self.handle);
            self.shutdown();

            for (inner.active, 0..) |maybe_lease, idx| {
                if (maybe_lease != null) {
                    inner.releaseSlotLocked(idx);
                }
            }
            inner.slots.deinit(alloc, null);
            if (inner.deps_slab.len > 0) {
                alloc.free(inner.deps_slab);
            }
            alloc.free(inner.active);
            alloc.destroy(inner);
            self.handle = undefined;
        }
    };
}

fn eqlU32(a: u32, b: u32) bool {
    return a == b;
}

test "Cache loads, hits, expires via TTL, and invalidates using fixed SlotPool" {
    const dom = comptime io_types.IoDomainId.named("cache_test");
    const Err = enum { not_found };
    const C = Cache(u32, u64, Err, dom);
    try std.testing.expectEqual(dom, C.io_domain);

    var now_ns: u64 = 1000;
    const nowFn = struct {
        fn call(ctx: ?*anyopaque) u64 {
            const ptr: *u64 = @ptrCast(@alignCast(ctx.?));
            return ptr.*;
        }
    }.call;

    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var cache = try C.prepare(std.testing.allocator, io, .{
        .capacity = 2,
        .ttl_ns = 500,
        .key_eql = eqlU32,
        .clock_ctx = @ptrCast(&now_ns),
        .now_ns_fn = nowFn,
    });
    defer cache.deinit(std.testing.allocator);

    const Loader = struct {
        calls: usize = 0,
        fn load(self: *@This(), k: u32) outcome.Result(u64, Err) {
            self.calls += 1;
            return .{ .ok = @as(u64, k) * 10 + self.calls };
        }
    };
    var loader: Loader = .{};

    const r1 = try cache.get(1, &loader, Loader.load, null);
    try std.testing.expectEqual(CacheObservation.loaded, r1.observation);
    try std.testing.expectEqual(@as(u64, 11), r1.result.ok);

    const r2 = try cache.get(1, &loader, Loader.load, null);
    try std.testing.expectEqual(CacheObservation.hit, r2.observation);
    try std.testing.expectEqual(@as(u64, 11), r2.result.ok);
    try std.testing.expectEqual(@as(usize, 1), loader.calls);

    now_ns = 1600; // Past TTL
    try std.testing.expectEqual(@as(?C.GetResult, null), try cache.tryGet(1));
}

test "DependencyCache invalidates entries by dependency without heap growth" {
    const dom = comptime io_types.IoDomainId.named("dep_cache_test");
    const Err = enum { failed };
    const DC = DependencyCache(u32, u64, u32, Err, dom);

    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var cache = try DC.prepare(std.testing.allocator, io, .{
        .capacity = 4,
        .key_eql = eqlU32,
    }, 2, eqlU32);
    defer cache.deinit(std.testing.allocator);

    const Loader = struct {
        deps_buf: [2]u32 = .{ 0, 0 },
        fn load(self: *@This(), k: u32) outcome.Result(DC.LoadedValue, Err) {
            self.deps_buf = .{ 100, k + 200 };
            return .{ .ok = .{ .value = k * 2, .deps = &self.deps_buf } };
        }
    };
    var loader: Loader = .{};

    const r1 = try cache.get(1, &loader, Loader.load, null);
    try std.testing.expectEqual(@as(u64, 2), r1.result.ok);
    try std.testing.expect((try cache.tryGet(1)) != null);

    cache.invalidateDependency(100);
    try std.testing.expect((try cache.tryGet(1)) == null);
}
