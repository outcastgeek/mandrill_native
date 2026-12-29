//! Comptime-validated I/O topology plan specifications.

const std = @import("std");
const mem_types = @import("../memory/types.zig");
const io_types = @import("types.zig");

/// Fixed-size declarative specification of all I/O domains in a topology and
/// the designated control domain.
pub fn IoPlanSpec(comptime M: usize) type {
    return struct {
        domains: [M]io_types.IoDomainSpec,
        control: io_types.IoDomainId,
    };
}

/// Validates an `IoPlanSpec(M)` completely at compile time and returns it.
///
/// Rejects via `@compileError`:
/// - `M == 0`
/// - Duplicate `IoDomainId` entries
/// - Any domain with `maximum_owned == 0`
/// - Any `.evented` domain advertising `cpu_parallel` or `blocking_safe`
/// - Any domain with non-zero reserved capability bits
/// - Missing `control` domain
/// - `control` domain missing `capabilities.control = true`
/// - Any non-control domain setting `capabilities.control = true`
pub fn comptimeIoPlan(
    comptime M: usize,
    comptime spec: IoPlanSpec(M),
) IoPlanSpec(M) {
    comptime {
        if (M == 0) {
            @compileError("IoPlanSpec must declare at least one I/O domain (M > 0)");
        }

        var found_control = false;

        for (spec.domains, 0..) |domain, i| {
            if (domain.maximum_owned == 0) {
                @compileError("IoDomainSpec.maximum_owned must be greater than zero");
            }
            if (domain.capabilities._reserved != 0) {
                @compileError("IoDomainSpec.capabilities._reserved must be zero");
            }
            if (domain.kind == .evented) {
                if (domain.capabilities.cpu_parallel) {
                    @compileError("evented I/O domain must not advertise cpu_parallel capability");
                }
                if (domain.capabilities.blocking_safe) {
                    @compileError("evented I/O domain must not advertise blocking_safe capability");
                }
            }

            for (spec.domains[i + 1 ..]) |other| {
                if (domain.id == other.id) {
                    @compileError("IoPlanSpec contains duplicate IoDomainId");
                }
            }

            if (domain.id == spec.control) {
                found_control = true;
                if (!domain.capabilities.control) {
                    @compileError("control I/O domain must set capabilities.control = true");
                }
            } else {
                if (domain.capabilities.control) {
                    @compileError("non-control I/O domain must not set capabilities.control = true");
                }
            }
        }

        if (!found_control) {
            @compileError("IoPlanSpec.control does not match any declared domain");
        }

        return spec;
    }
}

/// Returns the comptime index of `id` within `plan`, or `null` if undeclared.
pub fn findDomainIndex(
    comptime M: usize,
    comptime plan: IoPlanSpec(M),
    comptime id: io_types.IoDomainId,
) ?usize {
    comptime {
        for (plan.domains, 0..) |domain, idx| {
            if (domain.id == id) return idx;
        }
        return null;
    }
}

/// Returns the comptime index of `id` within `plan`, emitting `@compileError`
/// if `id` is not declared in `plan`.
pub fn domainIndex(
    comptime M: usize,
    comptime plan: IoPlanSpec(M),
    comptime id: io_types.IoDomainId,
) usize {
    return comptime blk: {
        break :blk findDomainIndex(M, plan, id) orelse
            @compileError("undeclared IoDomainId referenced in IoTopology");
    };
}

/// Returns the `IoDomainSpec` for `id` in `plan`, emitting `@compileError`
/// if `id` is not declared.
pub fn domainSpec(
    comptime M: usize,
    comptime plan: IoPlanSpec(M),
    comptime id: io_types.IoDomainId,
) io_types.IoDomainSpec {
    return comptime plan.domains[domainIndex(M, plan, id)];
}

test "comptimeIoPlan accepts valid multi-domain plan and resolves indices" {
    const control_id = comptime io_types.IoDomainId.named("control");
    const evented_id = comptime io_types.IoDomainId.named("net");
    const cpu_id = comptime io_types.IoDomainId.named("cpu");
    const region_id = comptime mem_types.RegionId.named("io_region");

    const plan = comptime comptimeIoPlan(3, .{
        .domains = .{
            .{
                .id = control_id,
                .kind = .threaded,
                .capabilities = .{ .threaded = true, .control = true },
                .region = region_id,
                .maximum_owned = 16,
            },
            .{
                .id = evented_id,
                .kind = .evented,
                .capabilities = .{ .evented = true },
                .region = region_id,
                .maximum_owned = 64,
            },
            .{
                .id = cpu_id,
                .kind = .threaded,
                .capabilities = .{ .threaded = true, .cpu_parallel = true, .blocking_safe = true },
                .region = region_id,
                .maximum_owned = 32,
            },
        },
        .control = control_id,
    });

    try std.testing.expectEqual(@as(usize, 0), comptime domainIndex(3, plan, control_id));
    try std.testing.expectEqual(@as(usize, 1), comptime domainIndex(3, plan, evented_id));
    try std.testing.expectEqual(@as(usize, 2), comptime domainIndex(3, plan, cpu_id));
    try std.testing.expectEqual(@as(usize, 64), (comptime domainSpec(3, plan, evented_id)).maximum_owned);
    try std.testing.expectEqual(@as(?usize, null), comptime findDomainIndex(3, plan, io_types.IoDomainId.named("missing")));
}
