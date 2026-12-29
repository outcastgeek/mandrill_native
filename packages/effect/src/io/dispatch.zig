//! Comptime capability-checked task dispatch helpers over `IoTopology`.
//!
//! Dispatching CPU-parallel or blocking work onto an `.evented` domain (or any
//! domain lacking the required capability) is rejected at compile time.

const std = @import("std");
const io_types = @import("types.zig");
const topology_mod = @import("topology.zig");

fn TopologyTypeOf(comptime T: type) type {
    return switch (@typeInfo(T)) {
        .pointer => |ptr| if (ptr.size == .one) ptr.child else @compileError("expected IoTopology value or single-item pointer"),
        else => T,
    };
}

/// Dispatches `job` onto the declared domain `id` after verifying at compile
/// time that `id` exists in `topology`.
pub fn onDomain(
    comptime id: io_types.IoDomainId,
    topology: anytype,
    job: io_types.TaskJob,
) io_types.IoError!topology_mod.TaskHandle {
    const Topo = comptime TopologyTypeOf(@TypeOf(topology));
    _ = comptime Topo.domainSpec(id);
    return topology.submit(id, job);
}

/// Dispatches CPU-parallel work onto domain `id`.
/// Fails at compile time if `id` does not advertise `capabilities.cpu_parallel`.
pub fn onCpu(
    comptime id: io_types.IoDomainId,
    topology: anytype,
    job: io_types.TaskJob,
) io_types.IoError!topology_mod.TaskHandle {
    const Topo = comptime TopologyTypeOf(@TypeOf(topology));
    comptime Topo.requireCapability(id, .cpu_parallel);
    return topology.submit(id, job);
}

/// Dispatches blocking-safe work onto domain `id`.
/// Fails at compile time if `id` does not advertise `capabilities.blocking_safe`.
pub fn onBlocking(
    comptime id: io_types.IoDomainId,
    topology: anytype,
    job: io_types.TaskJob,
) io_types.IoError!topology_mod.TaskHandle {
    const Topo = comptime TopologyTypeOf(@TypeOf(topology));
    comptime Topo.requireCapability(id, .blocking_safe);
    return topology.submit(id, job);
}

/// Dispatches evented work onto domain `id`.
/// Fails at compile time if `id` does not advertise `capabilities.evented`.
pub fn onEvented(
    comptime id: io_types.IoDomainId,
    topology: anytype,
    job: io_types.TaskJob,
) io_types.IoError!topology_mod.TaskHandle {
    const Topo = comptime TopologyTypeOf(@TypeOf(topology));
    comptime Topo.requireCapability(id, .evented);
    return topology.submit(id, job);
}

/// Dispatches work onto `topology`'s designated control domain.
pub fn onControl(
    topology: anytype,
    job: io_types.TaskJob,
) io_types.IoError!topology_mod.TaskHandle {
    const Topo = comptime TopologyTypeOf(@TypeOf(topology));
    return topology.submit(Topo.control_domain, job);
}

test "dispatch helpers compile-check capability signatures" {
    const mem_types = @import("../memory/types.zig");
    const configuration = @import("configuration.zig");

    const control_id = comptime io_types.IoDomainId.named("control");
    const cpu_id = comptime io_types.IoDomainId.named("cpu");
    const blocking_id = comptime io_types.IoDomainId.named("blocking");
    const region_id = comptime mem_types.RegionId.named("dispatch_region");

    const plan = comptime configuration.comptimeIoPlan(3, .{
        .domains = .{
            .{
                .id = control_id,
                .kind = .threaded,
                .capabilities = .{ .threaded = true, .control = true },
                .region = region_id,
                .maximum_owned = 4,
            },
            .{
                .id = cpu_id,
                .kind = .threaded,
                .capabilities = .{ .threaded = true, .cpu_parallel = true },
                .region = region_id,
                .maximum_owned = 4,
            },
            .{
                .id = blocking_id,
                .kind = .threaded,
                .capabilities = .{ .threaded = true, .blocking_safe = true },
                .region = region_id,
                .maximum_owned = 4,
            },
        },
        .control = control_id,
    });

    const Topo = topology_mod.IoTopology(3, plan);
    try std.testing.expectEqual(Topo, TopologyTypeOf(Topo));
    try std.testing.expectEqual(Topo, TopologyTypeOf(*const Topo));
    try std.testing.expectEqual(Topo, TopologyTypeOf(*Topo));
}
