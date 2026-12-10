"""Pure checked demand calculators for Rust and Mojo ASGI memory segments."""

from std.sys import align_of, size_of
from effect import (
    Effect,
    FailureReason,
    HasMemory,
    MemoryLayout,
    RawEffectOperation,
    RunDriver,
    RunObserver,
)
from effect.core.capture import UnsafeAuditedCapture
from .config import AsgiHostCapacities, AsgiRustSegmentBudget, AsgiTokioConfig
from .errors import AsgiError
from .ffi import (
    ASGI_OK,
    CAsgiHostCapacities,
    CAsgiRustDemand,
    CAsgiTokioConfig,
    ffi_rust_demand,
)


@fieldwise_init
struct AsgiRustDemand(
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    """Exact minimum lower-bound byte floors queried from untouched effect_server/effect_tokio.
    """

    var min_total_bytes: Int
    var required_alignment: Int
    var min_host_meta_bytes: Int
    var min_tokio_bytes: Int
    var min_requests_bytes: Int
    var min_bodies_bytes: Int
    var min_websocket_bytes: Int
    var min_bridge_bytes: Int

    @staticmethod
    def audit_capture():
        pass

    def validate_budget(
        self, budget: AsgiRustSegmentBudget
    ) -> Optional[AsgiError]:
        if budget.alignment < self.required_alignment or (
            budget.alignment & (budget.alignment - 1) != 0
        ):
            return AsgiError.config()
        if (
            budget.total_segment_bytes < self.min_total_bytes
            or budget.host_meta_bytes < self.min_host_meta_bytes
            or budget.tokio_bytes < self.min_tokio_bytes
            or budget.requests_bytes < self.min_requests_bytes
            or budget.bodies_bytes < self.min_bodies_bytes
            or budget.websocket_bytes < self.min_websocket_bytes
            or budget.bridge_bytes < self.min_bridge_bytes
        ):
            return AsgiError.from_status(AsgiError.MemoryBudget)
        if budget.sub_partition_sum() > budget.total_segment_bytes:
            return AsgiError.from_status(AsgiError.MemoryBudget)
        return None


def query_rust_demand(
    tokio_cfg: AsgiTokioConfig, capacities: AsgiHostCapacities
) raises AsgiError -> AsgiRustDemand:
    """Query exact lower-bound Rust partition floors with zero allocations."""
    var raw = CAsgiRustDemand.zeroed()
    var status = ffi_rust_demand(
        CAsgiTokioConfig.from_config(tokio_cfg),
        CAsgiHostCapacities.from_config(capacities),
        raw,
    )
    if status != ASGI_OK:
        raise AsgiError.from_status(status)
    return AsgiRustDemand(
        Int(raw.min_total_bytes),
        Int(raw.required_alignment),
        Int(raw.min_host_meta_bytes),
        Int(raw.min_tokio_bytes),
        Int(raw.min_requests_bytes),
        Int(raw.min_bodies_bytes),
        Int(raw.min_websocket_bytes),
        Int(raw.min_bridge_bytes),
    )


@fieldwise_init
struct AsgiMojoDemand(
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    """Exact compile-time derived Mojo slot layout floors for a concrete [E, R] ASGI app.
    """

    var driver_slot_layout: MemoryLayout
    var min_driver_slots: Int
    var min_cleanup_slots: Int

    @staticmethod
    def audit_capture():
        pass

    @staticmethod
    def for_app[
        E: Movable & Deinitable,
        R: HasMemory & Deinitable,
    ](max_concurrent_requests: Int, max_ws_connections: Int) -> Self:
        comptime Op = RawEffectOperation[NoneType, E, R]
        comptime Drv = RunDriver[Op]
        comptime Obs = RunObserver[NoneType, FailureReason[E]]
        var layout = (
            MemoryLayout.of[Op]()
            .maximum(MemoryLayout.of[Drv]())
            .maximum(MemoryLayout.of[Obs]())
            .maximum(MemoryLayout(256, 64))
        )
        var total_active = max(
            1, max_concurrent_requests + max_ws_connections + 2
        )
        return Self(
            layout,
            total_active * 32,
            total_active * 16,
        )
