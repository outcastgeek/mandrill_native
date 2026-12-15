"""Pure checked demand calculators for Rust and Mojo ASGI memory segments."""

from effect import (
    FailureReason,
    MemoryLayout,
    RawEffectOperation,
    RunDriver,
    RunObserver,
)
from effect.core.capture import UnsafeAuditedCapture
from effect.memory.ffi_bridge import (
    MojoWakeBox,
    RustWakeSlot,
    _FfiSegmentBridgeCtx,
    _PinnedBox,
)
from .capabilities import HasAsgiRequestBinding
from .config import AsgiHostCapacities, AsgiRustSegmentBudget, AsgiTokioConfig
from .driver import _MojoAppContext, _MojoInvocationDriver
from .errors import AsgiError
from .ffi import (
    ASGI_OK,
    CAsgiHostCapacities,
    CAsgiRustDemand,
    CAsgiTokioConfig,
    ffi_rust_demand,
)
from .host_ops import _LiveHostState
from .memory import _RUST_SEGMENT_SLABS

# Exact structural per-invocation driver slots reserved by `asgi/driver.mojo`:
# 1 `RunCancellation` + 1 `RustWakeSlot` + 1 `_PinnedBox[_MojoInvocationDriver]`
# + 1 `RunDriver` + 1 `RunObserver`.
comptime _ASGI_BRIDGE_DRIVER_SLOTS_PER_INVOCATION = 5
# Exact structural host-level slots reserved in `driver_memory`:
# `_FfiSegmentBridgeCtx` + `_TokioRuntimeOwner` + `R.SharedServices`
# + `_MojoAppContext` + `_LiveHostState` + `MojoWakeBox` + root `RunCancellation`
# + optional `_ExtensionListOwner`.
comptime _ASGI_HOST_FIXED_DRIVER_SLOTS = 8
# Exact structural host-level drain wake slot reserved in `cleanup_memory`:
# 1 `_PinnedBox[MojoWakeBox]` for `_HostDrainOp`.
comptime _ASGI_HOST_FIXED_CLEANUP_SLOTS = 1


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
        if (
            budget.alignment <= 0
            or budget.alignment < self.required_alignment
            or (budget.alignment & (budget.alignment - 1) != 0)
            or budget.optional_process_bytes < 0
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
    if not tokio_cfg.is_valid():
        raise AsgiError.config()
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
        R: HasAsgiRequestBinding & Deinitable,
    ](
        max_concurrent_requests: Int,
        max_ws_connections: Int,
        app_driver_slots_per_invocation: Int,
        app_cleanup_slots_per_invocation: Int,
        enable_lifespan: Bool,
    ) raises AsgiError -> Self:
        if (
            max_concurrent_requests <= 0
            or max_ws_connections < 0
            or app_driver_slots_per_invocation < 0
            or app_cleanup_slots_per_invocation < 0
        ):
            raise AsgiError.config()
        comptime Op = RawEffectOperation[NoneType, E, R]
        comptime Drv = RunDriver[Op]
        comptime Obs = RunObserver[NoneType, FailureReason[E]]
        comptime InvDrv = _PinnedBox[_MojoInvocationDriver[E, R]]
        comptime AppCtx = _PinnedBox[_MojoAppContext[E, R]]
        comptime HostState = _LiveHostState[E, R]
        comptime WakeBox = _PinnedBox[MojoWakeBox]
        comptime SegBridge = _PinnedBox[
            _FfiSegmentBridgeCtx[_RUST_SEGMENT_SLABS]
        ]
        var layout = (
            MemoryLayout.of[Op]()
            .maximum(MemoryLayout.of[Drv]())
            .maximum(MemoryLayout.of[Obs]())
            .maximum(MemoryLayout.of[InvDrv]())
            .maximum(MemoryLayout.of[AppCtx]())
            .maximum(MemoryLayout.of[HostState]())
            .maximum(MemoryLayout.of[R.SharedServices]())
            .maximum(MemoryLayout.of[WakeBox]())
            .maximum(MemoryLayout.of[RustWakeSlot]())
            .maximum(MemoryLayout.of[SegBridge]())
        )
        var active_invocations = (
            max_concurrent_requests + max_ws_connections + Int(enable_lifespan)
        )
        var driver_per_inv = (
            _ASGI_BRIDGE_DRIVER_SLOTS_PER_INVOCATION
            + app_driver_slots_per_invocation
        )
        var min_driver = (
            _ASGI_HOST_FIXED_DRIVER_SLOTS + active_invocations * driver_per_inv
        )
        var min_cleanup = (
            _ASGI_HOST_FIXED_CLEANUP_SLOTS
            + active_invocations * app_cleanup_slots_per_invocation
        )
        return Self(layout, min_driver, min_cleanup)
