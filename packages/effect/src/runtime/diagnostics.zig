//! Named compile-time and runtime diagnostic messages for the Effect runtime.

const std = @import("std");

pub const allocator_removed: []const u8 =
    "environment field 'allocator' was removed; pass sealed 'memory: Memory' and explicit regions instead";

pub const memory_field: []const u8 =
    "environment field 'memory' must have type Memory";

pub const io_field: []const u8 =
    "environment field 'io' must have type std.Io or expose 'pub fn controlIo(@This()) std.Io'";

pub const cancellation_field: []const u8 =
    "environment field 'cancellation' must have type *Cancellation or *const Cancellation";

pub const expected_effect: []const u8 =
    "expected an Effect(A, E, R) value";

pub const error_type_mismatch: []const u8 =
    "effect error types do not match";

pub const environment_mismatch: []const u8 =
    "effect environment type must be void or a struct matching required services";

pub const reusable_owned_success: []const u8 =
    "reusable effect cannot return an owned success payload without explicit cloning or leasing";

pub const reusable_owned_failure: []const u8 =
    "reusable effect cannot fail with an owned error payload without explicit cloning or leasing";

pub const allocation_failed: []const u8 =
    "regional memory allocation failed within configured partition budget";

pub const cleanup_overflow: []const u8 =
    "cleanup frame pool exhausted; increase cleanup frame capacity in memory plan";

pub const provider_unavailable: []const u8 =
    "required runtime service or I/O provider is unavailable";

pub const invalid_configuration: []const u8 =
    "invalid runtime or memory configuration";

pub const concurrency_must_be_positive: []const u8 =
    "concurrency limit must be greater than zero";

pub const missing_runtime_storage: []const u8 =
    "missing required prepared runtime storage (work frames, cleanup frames, or run arenas)";

pub const unsupported_run_contract: []const u8 =
    "unsupported dynamic run contract for this executor";

pub const weakcache_requires_gc_ephemeron_semantics_which_this_zig_port_does_not_provide: []const u8 =
    "WeakCache requires GC ephemeron semantics which this Zig port does not provide";

test "diagnostics constants are non-empty" {
    const all = [_][]const u8{
        allocator_removed,
        memory_field,
        io_field,
        cancellation_field,
        expected_effect,
        error_type_mismatch,
        environment_mismatch,
        reusable_owned_success,
        reusable_owned_failure,
        allocation_failed,
        cleanup_overflow,
        provider_unavailable,
        invalid_configuration,
        concurrency_must_be_positive,
        missing_runtime_storage,
        unsupported_run_contract,
        weakcache_requires_gc_ephemeron_semantics_which_this_zig_port_does_not_provide,
    };
    for (all) |msg| {
        try std.testing.expect(msg.len > 0);
    }
}
