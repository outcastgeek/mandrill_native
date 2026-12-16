"""Pure checked demand calculators for Rust and Mojo ASGI memory segments."""

from std.ffi import c_size_t
from effect import (
    CACHE_LINE_ALIGNMENT,
    Effect,
    FailureReason,
    MemoryLayout,
    RawEffectOperation,
    RunDriver,
    RunObserver,
    ensuring_execution_layout,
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
    ASGI_TEXT_UNIT_BYTES,
    CAsgiFormPolicy,
    CAsgiHostCapacities,
    CAsgiRustDemand,
    CAsgiTokioConfig,
    ffi_form_prepared_storage_bytes,
    ffi_rust_demand,
)
from .file_range import _FileRangeCapture, _SendFileRangeOp
from .host_ops import (
    _HostDrainCapture,
    _HostDrainOp,
    _HostStartCapture,
    _HostStartOp,
    _LiveHostLease,
    _LiveHostState,
    _UnitCap,
    _WaitForCancelOp,
)
from .memory import _RUST_SEGMENT_SLABS
from .operations import (
    _HttpCompleteCapture,
    _HttpStartCapture,
    _HttpTrailersCapture,
    _SendHttpCompleteOp,
    _SendHttpStartOp,
    _SendHttpTrailersOp,
)
from .typestate import (
    HTTP_DONE,
    HttpResponseHandle,
    _HandleOpCapture,
    _HandlePendingOp,
    _mint_http_handle,
)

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


def _aligned_proportional_share(
    surplus: Int, weight: Int, total_weight: Int, alignment: Int
) -> Int:
    """Proportional surplus share `floor(surplus * weight / total_weight)` aligned down to `alignment`.
    """
    if surplus <= 0 or weight <= 0 or total_weight <= 0:
        return 0
    var raw = Int(
        UInt64(
            (UInt128(UInt64(surplus)) * UInt128(UInt64(weight)))
            // UInt128(UInt64(total_weight))
        )
    )
    return (raw // alignment) * alignment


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
    @inline(.always)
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

    def to_budget_for_segment(
        self,
        total_segment_bytes: Int,
        alignment: Int = CACHE_LINE_ALIGNMENT,
        optional_process_bytes: Int = 0,
    ) raises AsgiError -> AsgiRustSegmentBudget:
        """Build a validated `AsgiRustSegmentBudget` for a consumer-assigned segment cap.

        Distributes surplus above `min_total_bytes + optional_process_bytes` proportionally
        to each non-zero sub-partition floor aligned down to `alignment`, preserving
        `websocket_bytes == 0` when `min_websocket_bytes == 0` and rejecting bad alignment,
        negative arguments, or under-budget segments with zero silent clamps.
        """
        if (
            alignment <= 0
            or (alignment & (alignment - 1)) != 0
            or alignment < self.required_alignment
            or total_segment_bytes < 0
            or optional_process_bytes < 0
            or self.min_total_bytes < 0
            or self.min_host_meta_bytes < 0
            or self.min_tokio_bytes < 0
            or self.min_requests_bytes < 0
            or self.min_bodies_bytes < 0
            or self.min_websocket_bytes < 0
            or self.min_bridge_bytes < 0
        ):
            raise AsgiError.config()
        var floor_sum = (
            self.min_host_meta_bytes
            + self.min_tokio_bytes
            + self.min_requests_bytes
            + self.min_bodies_bytes
            + self.min_websocket_bytes
            + self.min_bridge_bytes
        )
        if floor_sum <= 0 or floor_sum > self.min_total_bytes:
            raise AsgiError.config()
        if (
            total_segment_bytes < optional_process_bytes
            or total_segment_bytes - optional_process_bytes
            < self.min_total_bytes
        ):
            raise AsgiError.from_status(AsgiError.MemoryBudget)

        var surplus = (
            total_segment_bytes - self.min_total_bytes - optional_process_bytes
        )
        var host_meta = self.min_host_meta_bytes + _aligned_proportional_share(
            surplus, self.min_host_meta_bytes, floor_sum, alignment
        )
        var tokio = self.min_tokio_bytes + _aligned_proportional_share(
            surplus, self.min_tokio_bytes, floor_sum, alignment
        )
        var requests = self.min_requests_bytes + _aligned_proportional_share(
            surplus, self.min_requests_bytes, floor_sum, alignment
        )
        var bodies = self.min_bodies_bytes + _aligned_proportional_share(
            surplus, self.min_bodies_bytes, floor_sum, alignment
        )
        var websocket = 0
        if self.min_websocket_bytes > 0:
            websocket = self.min_websocket_bytes + _aligned_proportional_share(
                surplus, self.min_websocket_bytes, floor_sum, alignment
            )
        var bridge = self.min_bridge_bytes + _aligned_proportional_share(
            surplus, self.min_bridge_bytes, floor_sum, alignment
        )
        var out = AsgiRustSegmentBudget(
            total_segment_bytes=total_segment_bytes,
            alignment=alignment,
            host_meta_bytes=host_meta,
            tokio_bytes=tokio,
            requests_bytes=requests,
            bodies_bytes=bodies,
            websocket_bytes=websocket,
            bridge_bytes=bridge,
            optional_process_bytes=optional_process_bytes,
        )
        if case .some(err) = self.validate_budget(out):
            raise err
        return out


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


def query_form_prepared_storage_bytes(
    max_body_bytes: Int,
    max_fields: Int,
    max_values_per_field: Int,
    max_value_len: Int,
    text_unit: UInt8 = ASGI_TEXT_UNIT_BYTES,
    reject_raw_semicolons: Bool = False,
) raises AsgiError -> Int:
    """Query exact worst-case prepared form regional storage bytes via `FormPolicy::prepared_storage_bytes`.
    """
    if (
        max_body_bytes <= 0
        or max_fields <= 0
        or max_values_per_field <= 0
        or max_value_len <= 0
    ):
        raise AsgiError.config()
    var raw_policy = CAsgiFormPolicy(
        c_size_t(max_body_bytes),
        c_size_t(max_fields),
        c_size_t(max_values_per_field),
        c_size_t(max_value_len),
        text_unit,
        UInt8(1) if reject_raw_semicolons else UInt8(0),
        UInt8(0),
        UInt8(0),
        UInt8(0),
        UInt8(0),
        UInt8(0),
        UInt8(0),
    )
    var out_bytes = c_size_t(0)
    var st = ffi_form_prepared_storage_bytes(raw_policy, out_bytes)
    if st != ASGI_OK:
        raise AsgiError.from_status(st)
    return Int(out_bytes)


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
    @inline(.always)
    def audit_capture():
        pass

    @staticmethod
    def driver_slot_layout_comptime[
        E: Movable & Deinitable,
        R: HasAsgiRequestBinding & Deinitable,
    ]() -> MemoryLayout:
        """Pure `comptime`-evaluable minimum slot layout for `driver_memory`."""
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
        comptime HostLease = _LiveHostLease[E, R]
        comptime StartCap = _HostStartCapture[E, R]
        comptime StartOp = _HostStartOp[E, R]
        comptime DrainCap = _HostDrainCapture[E, R]
        comptime DrainOp = _HostDrainOp[E, R]
        comptime CancelOp = _WaitForCancelOp[E]
        return (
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
            .maximum(Effect[NoneType, E, R].sync_execution_layout())
            .maximum(
                Effect[HostLease, E, R].pending_once_recipe_layout[
                    StartCap, StartOp
                ]()
            )
            .maximum(
                Effect[HostLease, E, R].pending_execution_layout[StartOp]()
            )
            .maximum(
                Effect[NoneType, E, R].pending_recipe_layout[
                    DrainCap, DrainOp
                ]()
            )
            .maximum(Effect[NoneType, E, R].pending_execution_layout[DrainOp]())
            .maximum(
                Effect[NoneType, E, R].pending_recipe_layout[
                    _UnitCap, CancelOp
                ]()
            )
            .maximum(
                Effect[NoneType, E, R].pending_execution_layout[CancelOp]()
            )
            .maximum(ensuring_execution_layout[NoneType, E, R]())
        )

    @staticmethod
    def http_response_slot_layout_comptime[
        E: Movable & Deinitable,
        R: HasAsgiRequestBinding & Deinitable,
        MaxHeaders: Int,
    ]() -> MemoryLayout:
        """Pure `comptime`-evaluable minimum `driver_memory` slot layout for `HeaderBuf[MaxHeaders]` HTTP response frames.
        """
        comptime assert MaxHeaders >= 1, "MaxHeaders must be >= 1"
        comptime DoneHandle = HttpResponseHandle[HTTP_DONE, False, True]
        comptime MintDone = _mint_http_handle[HTTP_DONE, False, True]
        comptime CompleteCap = _HttpCompleteCapture[E, MaxHeaders]
        comptime CompleteOp = _SendHttpCompleteOp[E, MaxHeaders]
        comptime StartCap = _HttpStartCapture[E, MaxHeaders]
        comptime StartOp = _SendHttpStartOp[E, MaxHeaders]
        comptime TrailersCap = _HttpTrailersCapture[E, MaxHeaders]
        comptime TrailersOp = _SendHttpTrailersOp[E, MaxHeaders]
        comptime FileCap = _FileRangeCapture[E, MaxHeaders]
        comptime FileOp = _SendFileRangeOp[E, MaxHeaders]
        comptime HandleCompleteCap = _HandleOpCapture[CompleteCap]
        comptime HandleCompleteOp = _HandlePendingOp[
            CompleteOp, DoneHandle, MintDone
        ]
        comptime HandleStartCap = _HandleOpCapture[StartCap]
        comptime HandleStartOp = _HandlePendingOp[StartOp, DoneHandle, MintDone]
        comptime HandleTrailersCap = _HandleOpCapture[TrailersCap]
        comptime HandleTrailersOp = _HandlePendingOp[
            TrailersOp, DoneHandle, MintDone
        ]
        comptime HandleFileCap = _HandleOpCapture[FileCap]
        comptime HandleFileOp = _HandlePendingOp[FileOp, DoneHandle, MintDone]
        return (
            Effect[NoneType, E, R]
            .pending_once_recipe_layout[CompleteCap, CompleteOp]()
            .maximum(
                Effect[NoneType, E, R].pending_execution_layout[CompleteOp]()
            )
            .maximum(
                Effect[NoneType, E, R].pending_recipe_layout[
                    StartCap, StartOp
                ]()
            )
            .maximum(Effect[NoneType, E, R].pending_execution_layout[StartOp]())
            .maximum(
                Effect[NoneType, E, R].pending_recipe_layout[
                    TrailersCap, TrailersOp
                ]()
            )
            .maximum(
                Effect[NoneType, E, R].pending_execution_layout[TrailersOp]()
            )
            .maximum(
                Effect[NoneType, E, R].pending_recipe_layout[FileCap, FileOp]()
            )
            .maximum(Effect[NoneType, E, R].pending_execution_layout[FileOp]())
            .maximum(
                Effect[DoneHandle, E, R].pending_once_recipe_layout[
                    HandleCompleteCap, HandleCompleteOp
                ]()
            )
            .maximum(
                Effect[DoneHandle, E, R].pending_execution_layout[
                    HandleCompleteOp
                ]()
            )
            .maximum(
                Effect[DoneHandle, E, R].pending_recipe_layout[
                    HandleStartCap, HandleStartOp
                ]()
            )
            .maximum(
                Effect[DoneHandle, E, R].pending_execution_layout[
                    HandleStartOp
                ]()
            )
            .maximum(
                Effect[DoneHandle, E, R].pending_recipe_layout[
                    HandleTrailersCap, HandleTrailersOp
                ]()
            )
            .maximum(
                Effect[DoneHandle, E, R].pending_execution_layout[
                    HandleTrailersOp
                ]()
            )
            .maximum(
                Effect[DoneHandle, E, R].pending_recipe_layout[
                    HandleFileCap, HandleFileOp
                ]()
            )
            .maximum(
                Effect[DoneHandle, E, R].pending_execution_layout[
                    HandleFileOp
                ]()
            )
        )

    @staticmethod
    def cleanup_slot_layout_comptime() -> MemoryLayout:
        """Pure `comptime`-evaluable minimum slot layout for ASGI's own `cleanup_memory` slot.

        Covers `_PinnedBox[MojoWakeBox]` pinned in `cleanup_memory` by `_HostDrainOp`.
        """
        return MemoryLayout.of[_PinnedBox[MojoWakeBox]]()

    @staticmethod
    def min_slots_comptime(
        max_concurrent_requests: Int,
        max_ws_connections: Int,
        app_driver_slots_per_invocation: Int,
        app_cleanup_slots_per_invocation: Int,
        enable_lifespan: Bool,
    ) -> Tuple[Int, Int]:
        """Pure `comptime`-evaluable `(min_driver_slots, min_cleanup_slots)` calculation.
        """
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
        return (min_driver, min_cleanup)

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
        var layout = Self.driver_slot_layout_comptime[E, R]()
        var (min_driver, min_cleanup) = Self.min_slots_comptime(
            max_concurrent_requests,
            max_ws_connections,
            app_driver_slots_per_invocation,
            app_cleanup_slots_per_invocation,
            enable_lifespan,
        )
        return Self(layout, min_driver, min_cleanup)
