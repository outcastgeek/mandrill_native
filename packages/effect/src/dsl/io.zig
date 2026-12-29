//! Comptime DSL helpers for segmented `std.Io` (`IoTopology` & `IoBridge`).
//!
//! All domain capabilities (`cpu_parallel`, `blocking_safe`, `evented`, `control`)
//! and cross-domain bridges (`from != to`) are checked strictly at compile time.

const io_types = @import("../io/types.zig");
const io_bridge = @import("../io/bridge.zig");
const effects = @import("../core/effect.zig");

/// Validate and return a comptime `IoPlanSpec(M)`.
pub fn plan(comptime M: usize, comptime spec: @import("../io/configuration.zig").IoPlanSpec(M)) @import("../io/configuration.zig").IoPlanSpec(M) {
    return @import("../io/configuration.zig").comptimeIoPlan(M, spec);
}

/// Dispatch `callback` onto the declared `domain` of `R.io`'s `IoTopology`.
pub fn on(
    comptime domain: io_types.IoDomainId,
    comptime A: type,
    comptime E: type,
    comptime R: type,
    comptime callback: anytype,
) effects.Effect(A, E, R) {
    return effects.Effect(A, E, R).onDomain(domain, callback);
}

/// Dispatch CPU-parallel work onto `domain`, verified at comptime for `cpu_parallel`.
pub fn onCpu(
    comptime domain: io_types.IoDomainId,
    comptime A: type,
    comptime E: type,
    comptime R: type,
    comptime callback: anytype,
) effects.Effect(A, E, R) {
    return effects.Effect(A, E, R).onCpu(domain, callback);
}

/// Dispatch blocking-safe work onto `domain`, verified at comptime for `blocking_safe`.
pub fn onBlocking(
    comptime domain: io_types.IoDomainId,
    comptime A: type,
    comptime E: type,
    comptime R: type,
    comptime callback: anytype,
) effects.Effect(A, E, R) {
    return effects.Effect(A, E, R).onBlocking(domain, callback);
}

/// Dispatch evented work onto `domain`, verified at comptime for `evented`.
pub fn onEvented(
    comptime domain: io_types.IoDomainId,
    comptime A: type,
    comptime E: type,
    comptime R: type,
    comptime callback: anytype,
) effects.Effect(A, E, R) {
    return effects.Effect(A, E, R).onEvented(domain, callback);
}

/// Dispatch work onto `R.io`'s designated `control` domain.
pub fn onControl(
    comptime A: type,
    comptime E: type,
    comptime R: type,
    comptime callback: anytype,
) effects.Effect(A, E, R) {
    return effects.Effect(A, E, R).onControl(callback);
}

/// Construct a typed cross-domain handoff bridge type from `from` to `to`.
/// Rejects `from == to` at compile time.
pub fn bridge(
    comptime from: io_types.IoDomainId,
    comptime to: io_types.IoDomainId,
) type {
    return io_bridge.IoBridge(from, to);
}
