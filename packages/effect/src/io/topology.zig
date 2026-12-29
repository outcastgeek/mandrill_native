//! Typestate I/O topology (`PreparingIo` -> `IoTopology`) backed strictly by
//! `PreparingMemory` regions and fixed-capacity `SlotPool(Task)` slabs.

const std = @import("std");
const mem_types = @import("../memory/types.zig");
const mem_pool = @import("../memory/pool.zig");
const memory = @import("../memory/memory.zig");
const io_types = @import("types.zig");
const configuration = @import("configuration.zig");

/// Binding pairing a `.custom` `IoDomainId` with its caller-supplied `std.Io`.
pub const CustomIoBinding = struct {
    id: io_types.IoDomainId,
    io: std.Io,
};

const Task = struct {
    job: io_types.TaskJob,
    future: std.Io.Future(void),
    task_io: std.Io,
    completed: std.atomic.Value(bool),
    canceled: std.atomic.Value(bool),
    joined: bool,
};

fn runTask(task: *Task) void {
    if (!task.canceled.load(.acquire)) {
        task.job.execute();
    }
    task.completed.store(true, .release);
}

/// Handle to a task submitted to an `IoTopology` domain.
///
/// Backed by a generation-checked `SlotPool(Task).Lease` allocated during
/// topology preparation (zero per-submit heap allocation). Calling `deinit`
/// awaits completion if not yet joined and returns the slot to its domain pool.
pub const TaskHandle = struct {
    lease: mem_pool.SlotPool(Task).Lease,

    /// Waits for the submitted task to complete. Idempotent.
    pub fn await(self: *TaskHandle) void {
        if (self.lease.inner == null) return;
        const task = self.lease.valuePtr();
        if (!task.joined) {
            task.future.await(task.task_io);
            task.joined = true;
        }
    }

    /// Requests cancellation of the submitted task and waits for it to finish.
    /// Idempotent.
    pub fn cancel(self: *TaskHandle) void {
        if (self.lease.inner == null) return;
        const task = self.lease.valuePtr();
        task.canceled.store(true, .release);
        if (!task.joined) {
            task.future.cancel(task.task_io);
            task.joined = true;
        }
    }

    /// Returns whether the task has completed execution.
    pub fn isComplete(self: TaskHandle) bool {
        if (self.lease.inner == null) return true;
        const task = self.lease.valueConstPtr();
        return task.joined or task.completed.load(.acquire);
    }

    /// Joins the task if still running and releases its slot back to the domain pool.
    /// Idempotent.
    pub fn deinit(self: *TaskHandle) void {
        if (self.lease.inner == null) return;
        self.await();
        self.lease.release();
    }
};

/// Whether Zig's stdlib `std.Io.Evented` compiles cleanly against this
/// toolchain's `std.Io.Operation` / `std.Io.VTable` definitions.
pub const has_stdlib_evented: bool = (std.Io.Evented != void) and
    (if (std.Io.Evented == std.Io.Kqueue)
        @hasField(std.Io.VTable, "fileWriteStreaming")
    else
        @hasField(std.Io.Operation, "net_accept"));

const EventedBackend = if (has_stdlib_evented) std.Io.Evented else std.Io;

const BackendStorage = union(io_types.IoBackendKind) {
    evented: EventedBackend,
    threaded: std.Io.Threaded,
    custom: std.Io,
};

const DomainSlot = struct {
    allocator: std.mem.Allocator,
    backend: BackendStorage,
    domain_io: std.Io,
    tasks: mem_pool.SlotPool(Task),

    fn deinit(self: *DomainSlot) void {
        self.tasks.close();
        switch (self.backend) {
            .evented => |*ev| {
                if (comptime has_stdlib_evented) {
                    ev.deinit();
                }
            },
            .threaded => |*th| {
                th.deinit();
            },
            .custom => {},
        }
        self.tasks.deinit(self.allocator, null);
    }
};

fn TopologyStorage(comptime M: usize) type {
    return struct {
        control_allocator: std.mem.Allocator,
        domains: [M]DomainSlot,

        fn deinitAll(self: *@This()) void {
            var i: usize = M;
            while (i > 0) {
                i -= 1;
                self.domains[i].deinit();
            }
            const alloc = self.control_allocator;
            alloc.destroy(self);
        }
    };
}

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

fn lookupCustomIo(custom_ios: anytype, target_id: io_types.IoDomainId) ?std.Io {
    const T = @TypeOf(custom_ios);
    switch (@typeInfo(T)) {
        .@"struct" => |info| {
            if (info.is_tuple) {
                inline for (custom_ios) |entry| {
                    if (entry.id == target_id) return entry.io;
                }
                return null;
            }
            if (@hasField(T, "id") and @hasField(T, "io")) {
                if (custom_ios.id == target_id) return custom_ios.io;
                return null;
            }
            @compileError("custom_ios struct must be a tuple of bindings or a CustomIoBinding");
        },
        .array => {
            for (custom_ios) |entry| {
                if (entry.id == target_id) return entry.io;
            }
            return null;
        },
        .pointer => |ptr| {
            if (ptr.size == .slice) {
                for (custom_ios) |entry| {
                    if (entry.id == target_id) return entry.io;
                }
                return null;
            }
            if (ptr.size == .one and @typeInfo(ptr.child) == .array) {
                for (custom_ios.*) |entry| {
                    if (entry.id == target_id) return entry.io;
                }
                return null;
            }
            @compileError("custom_ios pointer must be a slice or pointer to array of CustomIoBinding");
        },
        else => @compileError("custom_ios must be a tuple, array, slice, or CustomIoBinding"),
    }
}

fn initDomainSlot(
    slot: *DomainSlot,
    spec: io_types.IoDomainSpec,
    preparing: *const memory.PreparingMemory,
    custom_ios: anytype,
) (mem_types.MemoryError || io_types.IoError)!void {
    const prep_alloc = try regionAllocator(preparing, spec.region);
    const exec_alloc = try preparing.executionAllocator(spec.region);
    var pool = try mem_pool.SlotPool(Task).prepareZeroed(prep_alloc, spec.maximum_owned);
    errdefer pool.deinit(prep_alloc, null);

    slot.allocator = prep_alloc;
    slot.tasks = pool;

    switch (spec.kind) {
        .threaded => {
            slot.backend = .{ .threaded = std.Io.Threaded.init(exec_alloc, .{}) };
            slot.domain_io = slot.backend.threaded.io();
        },
        .evented => {
            if (comptime has_stdlib_evented) {
                slot.backend = .{ .evented = undefined };
                var opts: std.Io.Evented.InitOptions = .{};
                if (@hasField(std.Io.Evented.InitOptions, "backing_allocator_needs_mutex")) {
                    opts.backing_allocator_needs_mutex = true;
                }
                slot.backend.evented.init(exec_alloc, opts) catch return error.BackendInitFailed;
                slot.domain_io = slot.backend.evented.io();
            } else {
                // Rejected at compile time by `PreparingIo.prepare`'s `inline for`.
                unreachable;
            }
        },
        .custom => {
            const custom_io = lookupCustomIo(custom_ios, spec.id) orelse return error.InvalidConfiguration;
            slot.backend = .{ .custom = custom_io };
            slot.domain_io = custom_io;
        },
    }
}

/// Unsealed typestate of an I/O topology. Must be sealed via `seal()` before
/// execution or torn down via `deinitUnsealed()`.
pub fn PreparingIo(
    comptime M: usize,
    comptime plan: configuration.IoPlanSpec(M),
) type {
    const validated_plan = configuration.comptimeIoPlan(M, plan);
    const control_idx = configuration.domainIndex(M, validated_plan, validated_plan.control);
    const Layout = TopologyStorage(M);

    return struct {
        const Self = @This();
        const Storage = opaque {};

        handle: *Storage,

        pub const io_plan: configuration.IoPlanSpec(M) = validated_plan;

        /// Exact allocation spec for the topology header in the control domain's region.
        pub fn headerAllocationSpec() mem_types.AllocationSpec {
            return mem_types.AllocationSpec.of(Layout, 1);
        }

        /// Exact allocation spec for a domain's fixed `SlotPool(Task)` slab.
        pub fn taskPoolAllocationSpec(comptime id: io_types.IoDomainId) mem_types.AllocationSpec {
            const spec = comptime configuration.domainSpec(M, validated_plan, id);
            return mem_pool.SlotPool(Task).storageSpec(spec.maximum_owned);
        }

        /// Allocates and initializes every domain backend and its fixed-capacity
        /// `SlotPool(Task)` strictly from the consumer's `PreparingMemory`.
        pub fn prepare(
            preparing: *const memory.PreparingMemory,
            custom_ios: anytype,
        ) (mem_types.MemoryError || io_types.IoError)!Self {
            comptime {
                var custom_count: usize = 0;
                for (validated_plan.domains) |spec| {
                    if (spec.kind == .evented and !has_stdlib_evented) {
                        @compileError("IoDomainSpec.kind = .evented requires std.Io.Evented support, which is unavailable on this Zig stdlib target/version; declare .kind = .custom with an explicit consumer std.Io or .kind = .threaded");
                    }
                    if (spec.kind == .custom) custom_count += 1;
                }
                const CustomT = @TypeOf(custom_ios);
                const static_len: ?usize = switch (@typeInfo(CustomT)) {
                    .@"struct" => |info| if (info.is_tuple)
                        info.field_types.len
                    else if (@hasField(CustomT, "id") and @hasField(CustomT, "io"))
                        1
                    else
                        @compileError("custom_ios struct must be a tuple of bindings or a CustomIoBinding"),
                    .array => |info| info.len,
                    .pointer => |ptr| if (ptr.size == .one and @typeInfo(ptr.child) == .array)
                        @typeInfo(ptr.child).array.len
                    else
                        null,
                    else => @compileError("custom_ios must be a tuple, array, slice, or CustomIoBinding"),
                };
                if (static_len) |len| {
                    if (custom_count > 0 and len == 0) {
                        @compileError("PreparingIo.prepare requires explicit CustomIoBinding(s) for declared .custom domain(s)");
                    }
                    if (custom_count == 0 and len > 0) {
                        @compileError("PreparingIo.prepare received custom I/O binding(s) for an IoPlanSpec with no .custom domains");
                    }
                }
            }
            const control_region = validated_plan.domains[control_idx].region;
            const control_alloc = try regionAllocator(preparing, control_region);

            const layout = control_alloc.create(Layout) catch return error.BudgetExceeded;
            errdefer control_alloc.destroy(layout);
            layout.control_allocator = control_alloc;

            var initialized_count: usize = 0;
            errdefer {
                var j = initialized_count;
                while (j > 0) {
                    j -= 1;
                    layout.domains[j].deinit();
                }
            }

            inline for (validated_plan.domains, 0..) |spec, idx| {
                try initDomainSlot(&layout.domains[idx], spec, preparing, custom_ios);
                initialized_count = idx + 1;
            }

            return .{ .handle = @ptrCast(layout) };
        }

        /// Seals this topology for execution and invalidates the unsealed handle.
        pub fn seal(self: *Self) IoTopology(M, plan) {
            const sealed: IoTopology(M, plan) = .{ .handle = @ptrCast(self.handle) };
            self.* = undefined;
            return sealed;
        }

        /// Tears down all initialized backends and frees storage without sealing.
        pub fn deinitUnsealed(self: *Self) void {
            const layout: *Layout = @ptrCast(@alignCast(self.handle));
            layout.deinitAll();
            self.* = undefined;
        }
    };
}

/// Sealed, immutable-layout I/O topology owning all configured `std.Io`
/// domains and their fixed-capacity task pools.
pub fn IoTopology(
    comptime M: usize,
    comptime plan: configuration.IoPlanSpec(M),
) type {
    const validated_plan = configuration.comptimeIoPlan(M, plan);
    const control_idx = configuration.domainIndex(M, validated_plan, validated_plan.control);
    const Layout = TopologyStorage(M);

    return struct {
        const Self = @This();
        const Storage = opaque {};

        handle: *Storage,

        pub const io_plan: configuration.IoPlanSpec(M) = validated_plan;
        pub const control_domain: io_types.IoDomainId = validated_plan.control;

        fn layoutPtr(self: Self) *Layout {
            return @ptrCast(@alignCast(self.handle));
        }

        /// Returns the `IoDomainSpec` for `id`, or emits `@compileError` if undeclared.
        pub fn domainSpec(comptime id: io_types.IoDomainId) io_types.IoDomainSpec {
            return configuration.domainSpec(M, validated_plan, id);
        }

        /// Asserts at compile time that domain `id` is declared and advertises `cap`.
        pub fn requireCapability(
            comptime id: io_types.IoDomainId,
            comptime cap: std.meta.FieldEnum(io_types.IoCapabilities),
        ) void {
            comptime {
                const spec = domainSpec(id);
                if (!spec.capabilities.supports(cap)) {
                    @compileError("I/O domain does not support required capability '" ++ @tagName(cap) ++ "'");
                }
            }
        }

        /// Returns the `std.Io` handle for the declared domain `id`.
        pub fn io(self: Self, comptime id: io_types.IoDomainId) std.Io {
            const idx = comptime configuration.domainIndex(M, validated_plan, id);
            return self.layoutPtr().domains[idx].domain_io;
        }

        /// Returns the `std.Io` handle for the designated control domain.
        pub fn controlIo(self: Self) std.Io {
            return self.layoutPtr().domains[control_idx].domain_io;
        }

        /// Returns a snapshot of task pool utilization for the declared domain `id`.
        pub fn taskPoolUsage(self: Self, comptime id: io_types.IoDomainId) mem_pool.SlotPoolUsage {
            const idx = comptime configuration.domainIndex(M, validated_plan, id);
            return self.layoutPtr().domains[idx].tasks.usage();
        }

        /// Submits `job` to domain `id` using its pre-allocated `SlotPool(Task)` slab.
        /// Performs zero per-submit heap allocation.
        pub fn submit(
            self: Self,
            comptime id: io_types.IoDomainId,
            job: io_types.TaskJob,
        ) io_types.IoError!TaskHandle {
            const idx = comptime configuration.domainIndex(M, validated_plan, id);
            const domain = &self.layoutPtr().domains[idx];

            var lease = domain.tasks.tryCheckout() catch |err| switch (err) {
                error.NoSlot => return error.CapacityExhausted,
                error.Closed => return error.Closed,
                else => return error.CapacityExhausted,
            };

            const task = lease.valuePtr();
            task.* = .{
                .job = job,
                .future = undefined,
                .task_io = domain.domain_io,
                .completed = .init(false),
                .canceled = .init(false),
                .joined = false,
            };
            task.future = domain.domain_io.async(runTask, .{task});
            return .{ .lease = lease };
        }

        /// Joins and deinits all concrete `std.Io` backends, releases task pools,
        /// frees topology storage, and invalidates `self`.
        pub fn deinit(self: *Self) void {
            self.layoutPtr().deinitAll();
            self.* = undefined;
        }
    };
}

test "IoTopology comptime domainSpec and requireCapability checks" {
    const control_id = comptime io_types.IoDomainId.named("control");
    const cpu_id = comptime io_types.IoDomainId.named("cpu");
    const net_id = comptime io_types.IoDomainId.named("net");
    const region_id = comptime mem_types.RegionId.named("io_test");

    const plan = comptime configuration.comptimeIoPlan(3, .{
        .domains = .{
            .{
                .id = control_id,
                .kind = .threaded,
                .capabilities = .{ .threaded = true, .control = true },
                .region = region_id,
                .maximum_owned = 8,
            },
            .{
                .id = cpu_id,
                .kind = .threaded,
                .capabilities = .{ .threaded = true, .cpu_parallel = true, .blocking_safe = true },
                .region = region_id,
                .maximum_owned = 16,
            },
            .{
                .id = net_id,
                .kind = .evented,
                .capabilities = .{ .evented = true },
                .region = region_id,
                .maximum_owned = 32,
            },
        },
        .control = control_id,
    });

    const Topo = IoTopology(3, plan);
    const Prep = PreparingIo(3, plan);

    comptime {
        Topo.requireCapability(control_id, .control);
        Topo.requireCapability(cpu_id, .cpu_parallel);
        Topo.requireCapability(cpu_id, .blocking_safe);
        Topo.requireCapability(net_id, .evented);
    }

    try std.testing.expectEqual(control_id, Topo.control_domain);
    try std.testing.expectEqual(@as(usize, 16), (comptime Topo.domainSpec(cpu_id)).maximum_owned);
    try std.testing.expect(Prep.headerAllocationSpec().size > 0);
    try std.testing.expect(Prep.taskPoolAllocationSpec(cpu_id).size > 0);
}
