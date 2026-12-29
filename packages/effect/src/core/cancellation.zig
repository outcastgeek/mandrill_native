//! Cooperative cancellation tokens and fixed-table `CancellationPool`.
//!
//! `Cancellation` maintains an intrusive doubly-linked list of `Registration`
//! callbacks guarded by an atomic spin gate. `CancellationPool` pre-allocates
//! fixed node and listener tables in a single contiguous slab behind a private
//! opaque handle so child cancellation trees never allocate at runtime.

const std = @import("std");
const mem_types = @import("../memory/types.zig");

const NONE_INDEX: usize = std.math.maxInt(usize);

/// Cooperative cancellation token with intrusive callback registration.
pub const Cancellation = struct {
    requested: std.atomic.Value(bool) = .init(false),
    gate: std.atomic.Value(bool) = .init(false),
    first: ?*Registration = null,

    /// Intrusive registration node linking a callback to a `Cancellation` token.
    pub const Registration = struct {
        data: *anyopaque,
        forward: *const fn (*anyopaque) void,
        previous: ?*Registration = null,
        next: ?*Registration = null,
        token: ?*Cancellation = null,

        /// Unlink this registration from its owning `Cancellation` token.
        /// Safe to call even if `request()` already fired or `unregister()` was
        /// called previously.
        pub fn unregister(self: *Registration) void {
            const tok = self.token orelse return;
            tok.lock();
            defer tok.unlock();

            if (self.token != tok) return;

            if (self.previous) |prev| {
                prev.next = self.next;
            } else if (tok.first == self) {
                tok.first = self.next;
            }
            if (self.next) |nxt| {
                nxt.previous = self.previous;
            }
            self.previous = null;
            self.next = null;
            self.token = null;
        }
    };

    pub fn init() Cancellation {
        return .{
            .requested = .init(false),
            .gate = .init(false),
            .first = null,
        };
    }

    fn lock(self: *Cancellation) void {
        while (self.gate.cmpxchgWeak(false, true, .acquire, .monotonic) != null) {
            std.atomic.spinLoopHint();
        }
    }

    fn unlock(self: *Cancellation) void {
        self.gate.store(false, .release);
    }

    /// Returns whether cancellation has been requested.
    pub fn isRequested(self: *const Cancellation) bool {
        return self.requested.load(.acquire);
    }

    /// Register `reg` to be invoked when cancellation is requested.
    /// If cancellation was already requested, `forward(data)` is invoked
    /// immediately outside the lock and `reg.token` remains `null`.
    pub fn register(
        self: *Cancellation,
        reg: *Registration,
        data: *anyopaque,
        forward: *const fn (*anyopaque) void,
    ) void {
        self.lock();
        if (self.requested.load(.acquire)) {
            reg.* = .{
                .data = data,
                .forward = forward,
                .previous = null,
                .next = null,
                .token = null,
            };
            self.unlock();
            forward(data);
            return;
        }

        const old_first = self.first;
        reg.* = .{
            .data = data,
            .forward = forward,
            .previous = null,
            .next = old_first,
            .token = self,
        };
        if (old_first) |head| {
            head.previous = reg;
        }
        self.first = reg;
        self.unlock();
    }

    /// Request cancellation and fire all registered callbacks outside the lock.
    pub fn request(self: *Cancellation) void {
        self.requested.store(true, .release);
        while (true) {
            self.lock();
            const head = self.first orelse {
                self.unlock();
                return;
            };
            self.first = head.next;
            if (head.next) |nxt| {
                nxt.previous = null;
            }
            head.previous = null;
            head.next = null;
            head.token = null;
            const data = head.data;
            const forward = head.forward;
            self.unlock();

            forward(data);
        }
    }
};

/// Utilization snapshot for `CancellationPool`.
pub const CancellationPoolUsage = struct {
    node_capacity: usize,
    nodes_active: usize,
    nodes_high_water: usize,
    listener_capacity: usize,
    listeners_active: usize,
    listeners_high_water: usize,
    closed: bool,
};

const NodeRecord = struct {
    token: Cancellation,
    generation: u64,
    listener_index: usize,
    next_free: usize,
    active_forwards: usize,
    in_use: bool,
    retired: bool,
};

const ListenerRecord = struct {
    registration: Cancellation.Registration,
    ctrl: *InnerLayout,
    target_node: usize,
    target_generation: u64,
    next_free: usize,
    in_use: bool,
};

const SlabLayout = struct {
    nodes_offset: usize,
    listeners_offset: usize,
    total_bytes: usize,
    slab_align: usize,
};

const InnerLayout = struct {
    gate: std.atomic.Value(bool),
    node_capacity: usize,
    nodes_active: usize,
    nodes_high_water: usize,
    node_free_head: usize,
    listener_capacity: usize,
    listeners_active: usize,
    listeners_high_water: usize,
    listener_free_head: usize,
    closed: bool,
    nodes_offset: usize,
    listeners_offset: usize,
    total_bytes: usize,
    slab_align: usize,

    fn lock(self: *InnerLayout) void {
        while (self.gate.cmpxchgWeak(false, true, .acquire, .monotonic) != null) {
            std.atomic.spinLoopHint();
        }
    }

    fn unlock(self: *InnerLayout) void {
        self.gate.store(false, .release);
    }

    fn basePtr(self: *InnerLayout) [*]u8 {
        return @ptrCast(self);
    }

    fn nodesSlice(self: *InnerLayout) []NodeRecord {
        if (self.node_capacity == 0) return &.{};
        const raw = self.basePtr() + self.nodes_offset;
        const ptr: [*]NodeRecord = @ptrCast(@alignCast(raw));
        return ptr[0..self.node_capacity];
    }

    fn listenersSlice(self: *InnerLayout) []ListenerRecord {
        if (self.listener_capacity == 0) return &.{};
        const raw = self.basePtr() + self.listeners_offset;
        const ptr: [*]ListenerRecord = @ptrCast(@alignCast(raw));
        return ptr[0..self.listener_capacity];
    }

    fn allocNodeLocked(self: *InnerLayout) mem_types.MemoryError!usize {
        if (self.closed) return error.Closed;
        const idx = self.node_free_head;
        if (idx == NONE_INDEX) return error.NoSlot;
        const node = &self.nodesSlice()[idx];
        self.node_free_head = node.next_free;
        node.next_free = NONE_INDEX;
        node.token = Cancellation.init();
        node.listener_index = NONE_INDEX;
        node.active_forwards = 0;
        node.in_use = true;
        self.nodes_active += 1;
        if (self.nodes_active > self.nodes_high_water) {
            self.nodes_high_water = self.nodes_active;
        }
        return idx;
    }

    fn allocListenerLocked(self: *InnerLayout) mem_types.MemoryError!usize {
        const idx = self.listener_free_head;
        if (idx == NONE_INDEX) return error.NoSlot;
        const listener = &self.listenersSlice()[idx];
        self.listener_free_head = listener.next_free;
        listener.next_free = NONE_INDEX;
        listener.in_use = true;
        self.listeners_active += 1;
        if (self.listeners_active > self.listeners_high_water) {
            self.listeners_high_water = self.listeners_active;
        }
        return idx;
    }

    fn freeNodeLocked(self: *InnerLayout, idx: usize) void {
        const node = &self.nodesSlice()[idx];
        std.debug.assert(node.in_use and node.active_forwards == 0);
        node.in_use = false;
        node.listener_index = NONE_INDEX;
        self.nodes_active -= 1;
        if (node.generation == std.math.maxInt(u64)) {
            node.retired = true;
            node.next_free = NONE_INDEX;
        } else {
            node.generation += 1;
            node.next_free = self.node_free_head;
            self.node_free_head = idx;
        }
    }

    fn freeListenerLocked(self: *InnerLayout, idx: usize) void {
        const listener = &self.listenersSlice()[idx];
        std.debug.assert(listener.in_use);
        listener.in_use = false;
        listener.target_node = NONE_INDEX;
        listener.target_generation = 0;
        listener.next_free = self.listener_free_head;
        self.listener_free_head = idx;
        self.listeners_active -= 1;
    }
};

fn checkedAlignForward(offset: usize, alignment: usize) mem_types.MemoryError!usize {
    if (alignment == 0 or !std.math.isPowerOfTwo(alignment)) return error.InvalidLayout;
    const mask = alignment - 1;
    const bumped = std.math.add(usize, offset, mask) catch return error.ArithmeticOverflow;
    return bumped & ~mask;
}

fn computeSlabLayout(max_nodes: usize, max_listeners: usize) mem_types.MemoryError!SlabLayout {
    const slab_align = @max(@alignOf(InnerLayout), @max(@alignOf(NodeRecord), @alignOf(ListenerRecord)));

    const nodes_offset = try checkedAlignForward(@sizeOf(InnerLayout), @alignOf(NodeRecord));
    const nodes_bytes = std.math.mul(usize, max_nodes, @sizeOf(NodeRecord)) catch return error.ArithmeticOverflow;
    const after_nodes = std.math.add(usize, nodes_offset, nodes_bytes) catch return error.ArithmeticOverflow;

    const listeners_offset = try checkedAlignForward(after_nodes, @alignOf(ListenerRecord));
    const listeners_bytes = std.math.mul(usize, max_listeners, @sizeOf(ListenerRecord)) catch return error.ArithmeticOverflow;
    const total_bytes = std.math.add(usize, listeners_offset, listeners_bytes) catch return error.ArithmeticOverflow;

    return .{
        .nodes_offset = nodes_offset,
        .listeners_offset = listeners_offset,
        .total_bytes = total_bytes,
        .slab_align = slab_align,
    };
}

fn forwardToChild(ptr: *anyopaque) void {
    const listener: *ListenerRecord = @ptrCast(@alignCast(ptr));
    const ctrl = listener.ctrl;

    ctrl.lock();
    if (!listener.in_use or listener.target_node == NONE_INDEX) {
        ctrl.unlock();
        return;
    }
    const target_idx = listener.target_node;
    const node = &ctrl.nodesSlice()[target_idx];
    if (!node.in_use or node.generation != listener.target_generation) {
        ctrl.unlock();
        return;
    }
    node.active_forwards += 1;
    ctrl.unlock();

    node.token.request();

    ctrl.lock();
    node.active_forwards -= 1;
    ctrl.unlock();
}

/// Fixed-capacity cancellation tree pool backed by a single contiguous slab
/// inside a consumer-declared `RegionId`.
pub const CancellationPool = struct {
    const Inner = opaque {};

    handle: *Inner,

    fn layoutPtr(handle: *Inner) *InnerLayout {
        return @ptrCast(@alignCast(handle));
    }

    fn toHandle(layout: *InnerLayout) *Inner {
        return @ptrCast(layout);
    }

    /// Generation-checked exclusive handle to a pooled `Cancellation` node.
    pub const Handle = struct {
        pub const effect_output_owner_witness = true;
        pub const effect_owned_payload = true;

        ctrl: ?*InnerLayout,
        index: usize,
        generation: u64,

        /// Borrow the underlying `Cancellation` token while this handle is live.
        pub fn token(self: Handle) *Cancellation {
            const ctrl = self.ctrl orelse @panic("CancellationPool.Handle used after release");
            const node = &ctrl.nodesSlice()[self.index];
            std.debug.assert(node.in_use and node.generation == self.generation);
            return &node.token;
        }

        /// Request cancellation on this node (and transitively its live children).
        pub fn request(self: Handle) void {
            self.token().request();
        }

        /// Report whether cancellation has been requested on this node.
        pub fn isRequested(self: Handle) bool {
            return self.token().isRequested();
        }

        /// Unregister any parent link and return this node (and listener) to the pool.
        /// Safe to call more than once.
        pub fn release(self: *Handle) void {
            const ctrl = self.ctrl orelse return;
            self.ctrl = null;

            ctrl.lock();
            const node = &ctrl.nodesSlice()[self.index];
            std.debug.assert(node.in_use and node.generation == self.generation);
            const listener_idx = node.listener_index;
            ctrl.unlock();

            if (listener_idx != NONE_INDEX) {
                const listener = &ctrl.listenersSlice()[listener_idx];
                listener.registration.unregister();
            }

            while (true) {
                ctrl.lock();
                if (node.active_forwards == 0) {
                    if (listener_idx != NONE_INDEX) {
                        ctrl.freeListenerLocked(listener_idx);
                    }
                    ctrl.freeNodeLocked(self.index);
                    ctrl.unlock();
                    return;
                }
                ctrl.unlock();
                std.atomic.spinLoopHint();
            }
        }

        /// Alias for `release` for uniform `outcome.discardPayload` integration.
        pub fn deinit(self: *Handle) void {
            self.release();
        }
    };

    /// Exact single-allocation specification for `max_nodes` cancellation tokens
    /// and `max_listeners` parent-child forwarding registrations.
    pub fn storageSpec(comptime max_nodes: usize, comptime max_listeners: usize) mem_types.AllocationSpec {
        return comptime blk: {
            const layout = computeSlabLayout(max_nodes, max_listeners) catch {
                @compileError("CancellationPool.storageSpec overflowed usize");
            };
            break :blk .{
                .size = layout.total_bytes,
                .alignment = layout.slab_align,
            };
        };
    }

    /// Prepare fixed node and listener tables in a single contiguous allocation.
    pub fn prepare(
        alloc: std.mem.Allocator,
        max_nodes: usize,
        max_listeners: usize,
    ) mem_types.MemoryError!CancellationPool {
        const layout = try computeSlabLayout(max_nodes, max_listeners);
        const alignment = std.mem.Alignment.fromByteUnits(layout.slab_align);
        const raw = alloc.rawAlloc(layout.total_bytes, alignment, @returnAddress()) orelse
            return error.CollectionReservationFailed;

        const ctrl: *InnerLayout = @ptrCast(@alignCast(raw));
        ctrl.* = .{
            .gate = .init(false),
            .node_capacity = max_nodes,
            .nodes_active = 0,
            .nodes_high_water = 0,
            .node_free_head = if (max_nodes > 0) 0 else NONE_INDEX,
            .listener_capacity = max_listeners,
            .listeners_active = 0,
            .listeners_high_water = 0,
            .listener_free_head = if (max_listeners > 0) 0 else NONE_INDEX,
            .closed = false,
            .nodes_offset = layout.nodes_offset,
            .listeners_offset = layout.listeners_offset,
            .total_bytes = layout.total_bytes,
            .slab_align = layout.slab_align,
        };

        for (ctrl.nodesSlice(), 0..) |*node, idx| {
            node.* = .{
                .token = Cancellation.init(),
                .generation = 1,
                .listener_index = NONE_INDEX,
                .next_free = if (idx + 1 < max_nodes) idx + 1 else NONE_INDEX,
                .active_forwards = 0,
                .in_use = false,
                .retired = false,
            };
        }

        for (ctrl.listenersSlice(), 0..) |*listener, idx| {
            listener.* = .{
                .registration = .{
                    .data = @ptrFromInt(1),
                    .forward = forwardToChild,
                    .previous = null,
                    .next = null,
                    .token = null,
                },
                .ctrl = ctrl,
                .target_node = NONE_INDEX,
                .target_generation = 0,
                .next_free = if (idx + 1 < max_listeners) idx + 1 else NONE_INDEX,
                .in_use = false,
            };
        }

        return .{ .handle = toHandle(ctrl) };
    }

    /// Acquire a cancellation node, optionally linked to `parent` so requesting
    /// cancellation on `parent` automatically cancels the returned child handle.
    pub fn acquireChild(self: CancellationPool, parent: ?Handle) mem_types.MemoryError!Handle {
        const ctrl = layoutPtr(self.handle);

        var parent_tok: ?*Cancellation = null;
        var parent_already_requested = false;
        if (parent) |p| {
            const tok = p.token();
            if (tok.isRequested()) {
                parent_already_requested = true;
            } else {
                parent_tok = tok;
            }
        }

        ctrl.lock();
        const node_idx = ctrl.allocNodeLocked() catch |err| {
            ctrl.unlock();
            return err;
        };
        const node = &ctrl.nodesSlice()[node_idx];
        const node_gen = node.generation;

        if (parent_already_requested) {
            node.token.requested.store(true, .release);
            ctrl.unlock();
            return .{
                .ctrl = ctrl,
                .index = node_idx,
                .generation = node_gen,
            };
        }

        var listener_ptr: ?*ListenerRecord = null;
        if (parent_tok != null) {
            const listener_idx = ctrl.allocListenerLocked() catch |err| {
                ctrl.freeNodeLocked(node_idx);
                ctrl.unlock();
                return err;
            };
            const listener = &ctrl.listenersSlice()[listener_idx];
            listener.target_node = node_idx;
            listener.target_generation = node_gen;
            node.listener_index = listener_idx;
            listener_ptr = listener;
        }
        ctrl.unlock();

        if (parent_tok) |ptok| {
            const listener = listener_ptr.?;
            ptok.register(&listener.registration, @ptrCast(listener), forwardToChild);
        }

        return .{
            .ctrl = ctrl,
            .index = node_idx,
            .generation = node_gen,
        };
    }

    /// Close the pool to new handle acquisitions while allowing active handles to release.
    pub fn close(self: CancellationPool) void {
        const ctrl = layoutPtr(self.handle);
        ctrl.lock();
        defer ctrl.unlock();
        ctrl.closed = true;
    }

    /// Snapshot current node and listener utilization.
    pub fn usage(self: CancellationPool) CancellationPoolUsage {
        const ctrl = layoutPtr(self.handle);
        ctrl.lock();
        defer ctrl.unlock();
        return .{
            .node_capacity = ctrl.node_capacity,
            .nodes_active = ctrl.nodes_active,
            .nodes_high_water = ctrl.nodes_high_water,
            .listener_capacity = ctrl.listener_capacity,
            .listeners_active = ctrl.listeners_active,
            .listeners_high_water = ctrl.listeners_high_water,
            .closed = ctrl.closed,
        };
    }

    /// Free the backing slab. All acquired handles must have been released first.
    pub fn deinit(self: *CancellationPool, alloc: std.mem.Allocator) void {
        const ctrl = layoutPtr(self.handle);
        std.debug.assert(ctrl.nodes_active == 0 and ctrl.listeners_active == 0);
        const total_bytes = ctrl.total_bytes;
        const alignment = std.mem.Alignment.fromByteUnits(ctrl.slab_align);
        const raw: [*]u8 = @ptrCast(ctrl);
        alloc.rawFree(raw[0..total_bytes], alignment, @returnAddress());
        self.handle = undefined;
    }
};

test "Cancellation register, unregister, and immediate fire after request" {
    const Counter = struct {
        hits: usize = 0,
        fn onCancel(ptr: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.hits += 1;
        }
    };

    var token = Cancellation.init();
    var c1: Counter = .{};
    var c2: Counter = .{};
    var r1: Cancellation.Registration = undefined;
    var r2: Cancellation.Registration = undefined;

    token.register(&r1, @ptrCast(&c1), Counter.onCancel);
    token.register(&r2, @ptrCast(&c2), Counter.onCancel);
    r1.unregister();

    token.request();
    try std.testing.expect(token.isRequested());
    try std.testing.expectEqual(@as(usize, 0), c1.hits);
    try std.testing.expectEqual(@as(usize, 1), c2.hits);

    // Late registration fires immediately.
    var c3: Counter = .{};
    var r3: Cancellation.Registration = undefined;
    token.register(&r3, @ptrCast(&c3), Counter.onCancel);
    try std.testing.expectEqual(@as(usize, 1), c3.hits);
}

test "CancellationPool parent-to-child propagation, bounds, and release" {
    const spec = comptime CancellationPool.storageSpec(3, 2);
    var backing: [spec.size + spec.alignment]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&backing);

    var cp = try CancellationPool.prepare(fba.allocator(), 3, 2);
    defer cp.deinit(fba.allocator());

    var root = try cp.acquireChild(null);
    var child = try cp.acquireChild(root);
    var grandchild = try cp.acquireChild(child);

    try std.testing.expectError(error.NoSlot, cp.acquireChild(null));

    root.request();
    try std.testing.expect(root.isRequested());
    try std.testing.expect(child.isRequested());
    try std.testing.expect(grandchild.isRequested());

    grandchild.release();
    child.release();
    root.release();

    const u = cp.usage();
    try std.testing.expectEqual(@as(usize, 0), u.nodes_active);
    try std.testing.expectEqual(@as(usize, 0), u.listeners_active);

    cp.close();
    try std.testing.expectError(error.Closed, cp.acquireChild(null));
}
